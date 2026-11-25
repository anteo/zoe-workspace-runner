# frozen_string_literal: true

require "timeout"

module WorkspaceRunner
  class TaskService
    class RunFailed < StandardError; end

    def initialize(store:, agent:, timeout:)
      @store = store
      @agent = agent
      @timeout = timeout
      @queue = Queue.new
      @store.queued_ids.each { |run_id| @queue << run_id }
      @worker = Thread.new do
        while (run_id = @queue.pop)
          process(run_id)
        end
      end
    end

    def start(task:, request_id: nil, conversation_id: nil)
      snapshot, created = @store.start(task: task, request_id: request_id, conversation_id: conversation_id)
      @queue << snapshot.fetch("run_id") if created
      snapshot
    end

    def get(run_id:, after: 0)
      @store.get(run_id: run_id, after: after)
    end

    def close
      @queue.close
      @worker.join
      @store.close
    end

    private

    def process(run_id)
      run = @store.mark_running(run_id)
      record = lambda do |**entry|
        @store.record(run_id, **entry)
      end
      result = Timeout.timeout(@timeout) do
        @agent.call(
          run.fetch(:task), history: run.fetch(:history), conversation_id: run.fetch(:conversation_id),
          state_directory: @store.directory, record: record
        )
      end
      @store.finish(run_id, result: result)
    rescue Timeout::Error
      @store.finish(run_id, error: "The workspace task timed out")
    rescue RunFailed => error
      @store.finish(run_id, error: error.message, diagnostics: error.cause&.class&.name)
    rescue StandardError => error
      @store.finish(run_id, error: "The workspace runner encountered an error", diagnostics: error.class.name)
    end
  end
end
