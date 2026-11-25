# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require "tempfile"
require "thread"
require "time"

module WorkspaceRunner
  class TaskStore
    class InvalidTask < StandardError; end

    MAX_TASK_BYTES = 128 * 1024
    MAX_PENDING = 20
    MAX_HISTORY_RUNS = 8
    MAX_HISTORY_BYTES = 512 * 1024
    MAX_HISTORY_EXCERPT_BYTES = 128 * 1024
    UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
    PENDING = %w[queued running].freeze

    attr_reader :directory

    def initialize(directory, workspace_root:)
      FileUtils.mkdir_p(directory, mode: 0o700)
      @directory = File.realpath(directory)
      stat = File.stat(@directory)
      unless stat.uid == Process.euid && (stat.mode & 0o077).zero?
        raise ArgumentError, "Run history directory must be private to the runner user"
      end

      @lock = File.open(File.join(@directory, ".lock"), File::RDWR | File::CREAT, 0o600)
      unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
        raise ArgumentError, "Run history is already in use"
      end

      @runner_id = load_runner_id(workspace_root)
      @conversations_directory = File.join(@directory, "conversations")
      FileUtils.mkdir_p(@conversations_directory, mode: 0o700)
      @mutex = Mutex.new
      @conversations = {}
      @runs = {}
      @requests = {}
      Dir.glob(File.join(@conversations_directory, "*.json")).each do |path|
        id = File.basename(path, ".json")
        @conversations[id] = new_conversation_index if UUID.match?(id)
      end
      Dir.glob(File.join(@directory, "*.json")).each { |path| recover(path) }
    rescue StandardError
      @lock&.close
      raise
    end

    def start(task:, request_id: nil, conversation_id: nil)
      validate_start(task, request_id, conversation_id)
      @mutex.synchronize do
        if request_id && (run_id = @requests[request_id])
          run = read(run_id)
          original_conversation = run["conversation_id"] unless run.fetch("starts_conversation")
          unless run.fetch("task") == task && original_conversation == conversation_id
            raise InvalidTask, "request_id is already assigned to a different task or conversation"
          end

          return [snapshot(run), false]
        end

        if conversation_id
          conversation = @conversations[conversation_id]
          raise InvalidTask, "Unknown workspace conversation" unless conversation
          raise InvalidTask, "This workspace conversation already has a pending task" if conversation[:pending_id]
        end
        if @runs.count { |_, status| PENDING.include?(status) } >= MAX_PENDING
          raise InvalidTask, "Workspace task queue is full"
        end

        previous_completed = conversation&.fetch(:latest_completed)
        history_ids, history_truncated, shortened_history_id = select_history(previous_completed)
        started_at = Time.now.utc.iso8601(3)
        run_id = SecureRandom.uuid
        starts_conversation = conversation_id.nil?
        if starts_conversation
          conversation_id = SecureRandom.uuid
          conversation = create_conversation(conversation_id, started_at)
        end
        run = {
          "run_id" => run_id,
          "request_id" => request_id,
          "conversation_id" => conversation_id,
          "conversation_turn" => conversation.fetch(:last_turn) + 1,
          "starts_conversation" => starts_conversation,
          "previous_completed_run_id" => previous_completed,
          "history_run_ids" => history_ids,
          "shortened_history_run_id" => shortened_history_id,
          "history_truncated" => history_truncated,
          "task" => task,
          "status" => "queued",
          "created_at" => started_at,
          "events" => [],
          "messages" => []
        }
        message = history_truncated ? "Workspace task queued with shortened conversation history" : "Workspace task queued"
        append(run, "status", message, "status" => "queued")
        write(run)
        @requests[request_id] = run_id if request_id
        [snapshot(run), true]
      end
    end

    def get(run_id:, after: 0)
      raise InvalidTask, "Unknown workspace task" unless uuid?(run_id)
      raise InvalidTask, "after must be a nonnegative integer" unless after.is_a?(Integer) && after >= 0

      @mutex.synchronize do
        raise InvalidTask, "Unknown workspace task" unless @runs.key?(run_id)

        snapshot(read(run_id), after: after)
      end
    end

    def queued_ids
      @mutex.synchronize { @runs.filter_map { |id, status| id if status == "queued" } }
    end

    def mark_running(run_id)
      update(run_id) do |run|
        history = run.fetch("history_run_ids").flat_map do |id|
          previous_run = read(id)
          id == run["shortened_history_run_id"] ? shortened_turn_messages(previous_run) : turn_messages(previous_run)
        end
        run["status"] = "running"
        append(run, "status", "Running the workspace task", "status" => "running")
        { task: run.fetch("task"), history: history, conversation_id: run.fetch("conversation_id") }
      end
    end

    def record(run_id, type: nil, message: nil, details: nil, internal_message: nil)
      update(run_id) do |run|
        append(run, type, message, details) if type
        run.fetch("messages") << internal_message if internal_message
      end
    end

    def finish(run_id, result: nil, error: nil, diagnostics: nil)
      update(run_id) do |run|
        if error
          fail_run(run, error)
          run["diagnostics"] = diagnostics if diagnostics
        else
          run["status"] = "completed"
          run["result"] = result
          append(run, "result", "Workspace task completed")
        end
      end
    end

    def close
      @lock.close
    end

    private

    def load_runner_id(workspace_root)
      path = File.join(@directory, ".workspace.json")
      root = File.realpath(workspace_root)
      root_stat = File.stat(root)
      workspace = { "root" => root, "device" => root_stat.dev, "inode" => root_stat.ino }
      if File.exist?(path)
        metadata = JSON.parse(File.read(path))
        unless metadata.fetch("workspace") == workspace
          raise ArgumentError, "Run history belongs to a different workspace. Choose another state directory."
        end
        return metadata.fetch("runner_id")
      end

      runner_id = SecureRandom.uuid
      write_json(path, "runner_id" => runner_id, "workspace" => workspace)
      runner_id
    end

    def new_conversation_index
      { last_turn: 0, latest_completed: nil, latest_completed_turn: 0, pending_id: nil }
    end

    def create_conversation(id, created_at)
      path = File.join(@conversations_directory, "#{id}.json")
      write_json(path, "conversation_id" => id, "created_at" => created_at)
      @conversations[id] = new_conversation_index
    end

    def validate_start(task, request_id, conversation_id)
      unless task.is_a?(String) && !task.strip.empty? && task.bytesize <= MAX_TASK_BYTES
        raise InvalidTask, "task must contain between 1 and #{MAX_TASK_BYTES} bytes of text"
      end
      unless request_id.nil? || (request_id.is_a?(String) && /\A[\w.:-]{1,128}\z/.match?(request_id))
        raise InvalidTask, "Invalid request_id"
      end
      raise InvalidTask, "Unknown workspace conversation" unless conversation_id.nil? || uuid?(conversation_id)
    end

    def uuid?(value)
      value.is_a?(String) && UUID.match?(value)
    end

    def select_history(run_id)
      ids = []
      remaining = MAX_HISTORY_BYTES
      shortened_id = nil
      while run_id && ids.size < MAX_HISTORY_RUNS
        run = read(run_id)
        size = JSON.generate(turn_messages(run)).bytesize
        if size > remaining
          break unless ids.empty?

          shortened_id = run_id
          size = JSON.generate(shortened_turn_messages(run)).bytesize
        end

        remaining -= size
        ids << run_id
        run_id = run["previous_completed_run_id"]
      end
      [ids.reverse, !run_id.nil? || !shortened_id.nil?, shortened_id]
    end

    def turn_messages(run)
      run.fetch("messages").reject { |message| message.fetch("role") == "system" }
    end

    def shortened_turn_messages(run)
      task = history_excerpt(run.fetch("task"), "[Earlier request shortened.]")
      answer = history_excerpt(run.fetch("result"), "[Earlier answer shortened.]")
      note = "[Workspace runner: tool calls and observations from this earlier turn were omitted because the turn exceeded the replay limit.]"
      [
        { "role" => "user", "content" => task },
        { "role" => "assistant", "content" => "#{answer}\n\n#{note}" }
      ]
    end

    def history_excerpt(text, notice)
      return text if text.bytesize <= MAX_HISTORY_EXCERPT_BYTES

      "#{text.byteslice(0, MAX_HISTORY_EXCERPT_BYTES).scrub('')}\n\n#{notice}"
    end

    def recover(path)
      run_id = File.basename(path, ".json")
      return unless uuid?(run_id)

      run = read(run_id)
      adopted = !run.key?("conversation_id")
      adopt_conversation(run) if adopted
      interrupted = run.fetch("status") == "running"
      fail_run(run, "The runner restarted during this task") if interrupted
      if adopted || interrupted
        write(run)
      else
        index_run(run)
      end
      @requests[run["request_id"]] = run_id if run["request_id"]
    end

    def adopt_conversation(run)
      # The same legacy run reuses its dialog if a restart interrupts migration.
      digest = Digest::SHA256.hexdigest("#{@runner_id}:#{run.fetch('run_id')}")
      id = [digest[0, 8], digest[8, 4], digest[12, 4], digest[16, 4], digest[20, 12]].join("-")
      create_conversation(id, run.fetch("created_at")) unless @conversations.key?(id)
      run.merge!(
        "conversation_id" => id,
        "conversation_turn" => 1,
        "starts_conversation" => true,
        "history_run_ids" => [],
        "history_truncated" => false
      )
    end

    def fail_run(run, error)
      run["status"] = "failed"
      run["error"] = error
      append(run, "error", error)
    end

    def update(run_id)
      @mutex.synchronize do
        run = read(run_id)
        result = yield run
        write(run)
        result
      end
    end

    def append(run, type, message, details = nil)
      events = run.fetch("events")
      event = {
        "sequence" => events.size + 1,
        "type" => type,
        "message" => message,
        "at" => Time.now.utc.iso8601(3)
      }
      event["details"] = details if details
      events << event
    end

    def snapshot(run, after: 0)
      events = run.fetch("events")
      run.slice("run_id", "conversation_id", "status", "result", "error", "history_truncated").merge(
        "runner_id" => @runner_id,
        "events" => events.drop([after, events.size].min),
        "last_sequence" => events.size
      )
    end

    def read(run_id)
      JSON.parse(File.read(File.join(@directory, "#{run_id}.json")))
    end

    def write(run)
      run_id = run.fetch("run_id")
      write_json(File.join(@directory, "#{run_id}.json"), run)
      index_run(run)
    end

    def index_run(run)
      run_id = run.fetch("run_id")
      status = run.fetch("status")
      turn = run.fetch("conversation_turn")
      conversation = @conversations.fetch(run.fetch("conversation_id"))
      @runs[run_id] = status
      conversation[:last_turn] = [conversation[:last_turn], turn].max
      if PENDING.include?(status)
        conversation[:pending_id] = run_id
      elsif conversation[:pending_id] == run_id
        conversation[:pending_id] = nil
      end
      if status == "completed" && turn > conversation[:latest_completed_turn]
        conversation[:latest_completed] = run_id
        conversation[:latest_completed_turn] = turn
      end
    end

    def write_json(path, data)
      Tempfile.create(".runner-", File.dirname(path)) do |file|
        file.write(JSON.generate(data))
        file.flush
        file.fsync
        File.rename(file.path, path)
      end
    end
  end
end
