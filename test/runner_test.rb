# frozen_string_literal: true

require "minitest/autorun"
require "socket"
require "tmpdir"
require "timeout"
require_relative "../lib/workspace_runner"

class RunnerTest < Minitest::Test
  TOKEN = "workspace-test-token"

  def setup
    @temporary = Dir.mktmpdir
    @root = File.join(@temporary, "workspace")
    @state = File.join(@root, "private-history")
    FileUtils.mkdir_p(@root)
    File.write(File.join(@root, "README.md"), "Project notes\nThe fixture code is PINE-748.\n")
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
    @workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
  end

  def teardown
    @service ? @service.close : @store.close
    @workspace.close
    @provider&.close
    @provider_thread&.join
    FileUtils.remove_entry(@temporary)
  end

  def test_only_reads_visible_regular_files_within_workspace
    external = File.join(@temporary, "outside.txt")
    File.write(external, "Outside text")
    File.write(File.join(@root, ".env"), "Private setting")
    File.write(File.join(@root, "personal.pem"), "Private key")
    File.write(File.join(@root, "binary.bin"), "\0")
    File.symlink(external, File.join(@root, "external-link"))
    File.link(external, File.join(@root, "external-hardlink"))
    File.symlink(@temporary, File.join(@root, "external-dir"))
    File.symlink("missing", File.join(@root, "dangling-link"))
    File.symlink("README.md", File.join(@root, "internal-link"))
    File.symlink(external, File.join(@root, ".hidden-link"))
    File.symlink(external, File.join(@root, "private-link.pem"))
    FileUtils.mkdir_p(File.join(@root, "folder"))

    assert_equal %w[README.md binary.bin folder/],
      @workspace.list(".").fetch(:entries)
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.list("external-dir") }
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.search("external-dir", "Outside") }
    File.write(File.join(@root, "empty.txt"), "")
    assert_empty @workspace.read("empty.txt").fetch(:lines)
    assert_empty @workspace.search(".", "Outside").fetch(:matches)
    assert_equal [{ number: 2, text: "The fixture code is PINE-748." }],
      @workspace.read("README.md", start_line: 2, lines: 1).fetch(:lines)
    assert_equal "README.md", @workspace.search(".", "PINE").fetch(:matches).first.fetch(:path)

    [external, "../outside.txt", "external-link", "external-hardlink", "external-dir/outside.txt",
      "internal-link", "dangling-link", ".env", "personal.pem", "private-history/.lock", "binary.bin"].each do |path|
      assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.read(path) }
    end
  end

  def test_replacing_a_parent_with_a_symlink_cannot_redirect_an_open
    parent = File.join(@root, "subdir")
    moved_parent = File.join(@root, "moved")
    external = File.join(@temporary, "outside")
    FileUtils.mkdir_p(parent)
    FileUtils.mkdir_p(external)
    File.write(File.join(parent, "notes.txt"), "Workspace content")
    File.write(File.join(external, "notes.txt"), "Outside content")
    original_open = @workspace.method(:open_entry)
    @workspace.define_singleton_method(:open_entry) do |directory, name|
      original_open.call(directory, name).tap do |handle|
        if name == "subdir" && handle
          File.rename(parent, moved_parent)
          File.symlink(external, parent)
        end
      end
    end

    assert_equal "Workspace content", @workspace.read("subdir/notes.txt").fetch(:lines).first.fetch(:text)
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.read("subdir/notes.txt") }
  end

  def test_lists_reads_and_searches_registered_project_links
    project = FileUtils.mkdir_p(File.join(@temporary, "project")).first
    nested = FileUtils.mkdir_p(File.join(project, "nested")).first
    File.write(File.join(nested, "notes.txt"), "Project fixture")
    File.write(File.join(project, ".env"), "Private setting")
    File.write(File.join(project, "secrets.yml"), "Private setting")
    File.write(File.join(@temporary, "outside.txt"), "Outside text")
    File.link(File.join(@temporary, "outside.txt"), File.join(project, "hardlink"))
    File.symlink(@temporary, File.join(project, "nested-link"))
    File.symlink("../project", File.join(@root, "project"))
    restart_workspace

    assert_equal %w[README.md project/], @workspace.list(".").fetch(:entries)
    assert_equal %w[nested/], @workspace.list("project").fetch(:entries)
    assert_equal "Project fixture", @workspace.read("project/nested/notes.txt").fetch(:lines).first.fetch(:text)
    [".", "project"].each do |path|
      matches = @workspace.search(path, "fixture").fetch(:matches)
      assert_includes matches.map { |match| match.fetch(:path) }, "project/nested/notes.txt"
    end
    %w[nested-link/outside.txt hardlink .env secrets.yml].each do |path|
      assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.read("project/#{path}") }
    end
  end

  def test_rejects_unsafe_project_link_targets
    hidden = FileUtils.mkdir_p(File.join(@temporary, ".hidden", "project")).first
    sensitive = FileUtils.mkdir_p(File.join(@temporary, "private.pem", "project")).first
    state_child = FileUtils.mkdir_p(File.join(@state, "child")).first
    {
      "ancestor" => @temporary,
      "hidden" => hidden,
      "sensitive" => sensitive,
      "workspace" => @root,
      "state" => @state,
      "state-child" => state_child,
      "cycle" => "cycle"
    }.each { |name, target| File.symlink(target, File.join(@root, name)) }
    File.symlink("state", File.join(@root, "state-alias"))
    restart_workspace

    names = %w[ancestor cycle hidden sensitive state state-alias state-child workspace]
    assert_equal ["README.md"], @workspace.list(".").fetch(:entries)
    names.each do |name|
      assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.list(name) }
    end
  end

  def test_removal_revokes_a_project_link_and_retargeting_requires_restart
    first = FileUtils.mkdir_p(File.join(@temporary, "first")).first
    second = FileUtils.mkdir_p(File.join(@temporary, "second")).first
    File.write(File.join(first, "notes.txt"), "First project")
    File.write(File.join(second, "notes.txt"), "Second project")
    link = File.join(@root, "project")
    File.symlink(first, link)
    restart_workspace
    assert_equal "First project", @workspace.read("project/notes.txt").fetch(:lines).first.fetch(:text)

    File.unlink(link)
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.list("project") }
    File.symlink(second, link)
    assert_equal ["README.md"], @workspace.list(".").fetch(:entries)
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.list("project") }

    restart_workspace
    assert_equal "Second project", @workspace.read("project/notes.txt").fetch(:lines).first.fetch(:text)
  end

  def restart_workspace
    @workspace.close
    @workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
  end

  def test_task_idempotency_and_recovery
    first, created = @store.start(task: "Inspect code", request_id: "message-1")
    run_id = first.fetch("run_id")
    assert created
    assert_equal [first, false], @store.start(task: "Inspect code", request_id: "message-1")
    assert_raises(WorkspaceRunner::TaskStore::InvalidTask) do
      @store.start(task: "Different task", request_id: "message-1")
    end

    second, = @store.start(task: "Wait")
    @store.mark_running(run_id)
    @store.record(run_id, internal_message: { role: "user", content: "Inspect code" })
    @store.close
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)

    interrupted = @store.get(run_id: run_id, after: 2)
    assert_equal "failed", interrupted.fetch("status")
    assert_equal [3], interrupted.fetch("events").map { |event| event.fetch("sequence") }
    assert_equal [second.fetch("run_id")], @store.queued_ids
    assert_equal "user", recorded_run(run_id).fetch("messages").first.fetch("role")
    assert_equal first.fetch("conversation_id"), interrupted.fetch("conversation_id")
    assert_equal first.fetch("runner_id"), interrupted.fetch("runner_id")
  end

  def test_a_conversation_serializes_tasks_and_keeps_completed_turns_after_a_failure
    first, = @store.start(task: "First", request_id: "first")
    id = first.fetch("conversation_id")
    run_id = first.fetch("run_id")
    refute_equal run_id, id
    assert_raises(WorkspaceRunner::TaskStore::InvalidTask) do
      @store.start(task: "Concurrent work", conversation_id: id)
    end
    assert_raises(WorkspaceRunner::TaskStore::InvalidTask) do
      @store.start(task: "First", request_id: "first", conversation_id: id)
    end

    complete_turn(run_id, "First")
    second, = @store.start(task: "Second", request_id: "second", conversation_id: id)
    refute_equal run_id, second.fetch("run_id")
    assert_equal id, second.fetch("conversation_id")
    assert_equal [second, false], @store.start(task: "Second", request_id: "second", conversation_id: id)
    second_id = second.fetch("run_id")
    assert_equal ["First", "Answer to First"], @store.mark_running(second_id).fetch(:history).map { |message| message.fetch("content") }
    @store.record(second_id, internal_message: { role: "user", content: "Second" })
    @store.finish(second_id, error: "Synthetic error")

    third, = @store.start(task: "Third", conversation_id: id)
    assert_equal ["First", "Answer to First"],
      @store.mark_running(third.fetch("run_id")).fetch(:history).map { |message| message.fetch("content") }
    assert_raises(WorkspaceRunner::TaskStore::InvalidTask) do
      @store.start(task: "Foreign dialog", conversation_id: SecureRandom.uuid)
    end
  end

  def test_legacy_run_is_adopted_into_its_own_durable_conversation
    @store.close
    File.unlink(File.join(@state, ".workspace.json"))
    run_id = "b6302182-3c70-4527-bbd1-72df6e83c09b"
    File.write(File.join(@state, "#{run_id}.json"), JSON.generate(
      run_id: run_id,
      request_id: "legacy-request",
      task: "Original task",
      status: "completed",
      created_at: "2026-11-25T02:10:00Z",
      events: [],
      messages: [
        { role: "system", content: "Previous system prompt" },
        { role: "user", content: "Original task" },
        { role: "assistant", content: "Original answer" }
      ],
      result: "Original answer"
    ))
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
    adopted = @store.get(run_id: run_id)
    id = adopted.fetch("conversation_id")
    refute_equal run_id, id
    assert File.file?(File.join(@state, "conversations", "#{id}.json"))
    assert_equal [adopted, false], @store.start(task: "Original task", request_id: "legacy-request")

    @store.close
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
    assert_equal adopted, @store.get(run_id: run_id)
    followup, = @store.start(task: "Remember?", conversation_id: id)
    assert_equal ["Original task", "Original answer"],
      @store.mark_running(followup.fetch("run_id")).fetch(:history).map { |message| message.fetch("content") }

    other_root = FileUtils.mkdir_p(File.join(@temporary, "other-workspace")).first
    @store.close
    error = assert_raises(ArgumentError) { WorkspaceRunner::TaskStore.new(@state, workspace_root: other_root) }
    assert_match(/different workspace/, error.message)
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
  end

  def test_replay_keeps_whole_recent_turns_and_signals_the_history_limit
    limit = WorkspaceRunner::TaskStore::MAX_HISTORY_RUNS
    conversation_id = nil
    (limit + 1).times do |index|
      run, = @store.start(task: "Turn #{index}", conversation_id: conversation_id)
      conversation_id ||= run.fetch("conversation_id")
      complete_turn(run.fetch("run_id"), "Turn #{index}")
    end

    followup, = @store.start(task: "Follow-up", conversation_id: conversation_id)
    assert followup.fetch("history_truncated")
    history = @store.mark_running(followup.fetch("run_id")).fetch(:history)
    assert_equal limit * 2, history.size
    assert_equal "Turn 1", history.first.fetch("content")
    assert_equal "Answer to Turn #{limit}", history.last.fetch("content")
  end

  def test_replay_shortens_the_latest_turn_without_losing_the_dialog_or_its_saved_transcript
    first, = @store.start(task: "First question")
    complete_turn(first.fetch("run_id"), "First question")
    conversation_id = first.fetch("conversation_id")
    run, = @store.start(task: "Large exchange", conversation_id: conversation_id)
    run_id = run.fetch("run_id")
    @store.mark_running(run_id)
    @store.record(run_id, internal_message: { role: "user", content: "Large exchange" })
    @store.record(run_id, internal_message: {
      role: "assistant", content: nil, tool_calls: [{ id: "big-tool", name: "read_file", arguments: { path: "test.txt" } }]
    })
    observation = "x" * WorkspaceRunner::TaskStore::MAX_HISTORY_BYTES
    @store.record(run_id, internal_message: { role: "tool", tool_call_id: "big-tool", content: observation })
    @store.record(run_id, internal_message: { role: "assistant", content: "Completed" })
    @store.finish(run_id, result: "Completed")

    followup, = @store.start(task: "Recall it", conversation_id: conversation_id)
    assert followup.fetch("history_truncated")
    @store.close
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
    running = @store.mark_running(followup.fetch("run_id"))
    assert_equal "Recall it", running.fetch(:task)
    assert_equal conversation_id, running.fetch(:conversation_id)
    history = running.fetch(:history)
    assert_equal %w[user assistant user assistant], history.map { |message| message.fetch("role") }
    assert_equal ["First question", "Answer to First question", "Large exchange"],
      history.first(3).map { |message| message.fetch("content") }
    assert_match(/\ACompleted\n\n.*tool calls and observations.*omitted/, history.last.fetch("content"))
    assert_operator JSON.generate(history).bytesize, :<, WorkspaceRunner::TaskStore::MAX_HISTORY_BYTES
    assert_equal observation, recorded_run(run_id).fetch("messages")[2].fetch("content")
  end

  def test_mcp_calls_real_active_harness_tools_and_separates_local_history
    model_url = start_provider([
      {
        role: "assistant",
        content: nil,
        tool_calls: [{ id: "call-1", type: "function", function: {
          name: "workspace__read_file", arguments: JSON.generate(path: "README.md")
        } }]
      },
      { role: "assistant", content: "The fixture code is PINE-748 (README.md:2)." },
      { role: "assistant", content: "PINE-748." },
      { role: "assistant", content: "This dialog is new." }
    ])
    agent = WorkspaceRunner::Agent.new(workspace: @workspace, api_key: "provider-test", api_url: model_url)
    @service = WorkspaceRunner::TaskService.new(store: @store, agent: agent, timeout: 6)
    @app = Rack::MockRequest.new(WorkspaceRunner::MCPApp.new(service: @service, token: TOKEN))

    assert_equal 401, rpc("tools/list", token: nil).status
    assert_equal 401, rpc("tools/list", token: "incorrect").status
    assert_equal 403, rpc("tools/list", host: "unexpected.example").status
    info = {
      protocolVersion: "2025-03-26",
      capabilities: {},
      clientInfo: { name: "test-client", version: "1.0.0" }
    }
    assert_equal "zoe-workspace-runner", parsed_result(rpc("initialize", info)).dig("serverInfo", "name")
    assert_equal %w[start_task get_task], parsed_result(rpc("tools/list")).fetch("tools").map { |tool| tool.fetch("name") }

    started = call_tool("start_task", { task: "Read README.md for the fixture code", request_id: "message-2" })
    run_id = started.fetch("run_id")
    assert_equal "queued", started.fetch("status")
    progress = wait_for_task(started)

    assert_equal "completed", progress.fetch("status"), recorded_run(run_id).inspect
    assert_equal %w[status tool_call tool_result result], progress.fetch("events").map { |event| event.fetch("type") }
    assert_equal "read_file", progress.fetch("events")[1].dig("details", "tool")
    assert_equal({ "path" => "README.md" }, progress.fetch("events")[1].dig("details", "arguments"))
    assert_equal "call-1", progress.fetch("events")[1].dig("details", "tool_call_id")
    assert_equal "call-1", progress.fetch("events")[2].dig("details", "tool_call_id")
    refute_includes JSON.generate(progress.fetch("events")), "PINE-748"
    assert_equal "The fixture code is PINE-748 (README.md:2).", progress.fetch("result")
    assert_equal [], call_tool("get_task", { run_id: run_id, after: progress.fetch("last_sequence") }).fetch("events")
    assert_equal run_id, call_tool("start_task", { task: "Read README.md for the fixture code", request_id: "message-2" }).fetch("run_id")

    messages = recorded_run(run_id).fetch("messages")
    assert_equal %w[system user assistant tool assistant], messages.map { |message| message.fetch("role") }
    assert_equal "README.md", messages[2].dig("tool_calls", 0, "arguments", "path")
    assert_includes messages[3].fetch("content"), "The fixture code is PINE-748."

    first_request = @model_requests.pop(true)
    assert_equal "deepseek-v4-flash", first_request.fetch("model")
    assert_equal({ "type" => "disabled" }, first_request.fetch("thinking"))
    assert_includes first_request.fetch("tools").map { |tool| tool.dig("function", "name") }, "workspace__read_file"
    first_tool_exchange = @model_requests.pop(true).fetch("messages")
    assert_equal "tool", first_tool_exchange.last.fetch("role")

    @service.close
    @store = WorkspaceRunner::TaskStore.new(@state, workspace_root: @root)
    @service = WorkspaceRunner::TaskService.new(store: @store, agent: agent, timeout: 6)
    @active_token = "rotated-workspace-test-token"
    @app = Rack::MockRequest.new(WorkspaceRunner::MCPApp.new(service: @service, token: @active_token))
    assert_equal 401, rpc("tools/list", token: TOKEN).status
    saved = call_tool("get_task", { run_id: run_id })
    assert_equal started.fetch("runner_id"), saved.fetch("runner_id")
    conversation_id = saved.fetch("conversation_id")
    assert_equal started.fetch("conversation_id"), conversation_id

    followup = call_tool("start_task", { task: "Remind me of that code", conversation_id: conversation_id })
    assert_equal conversation_id, followup.fetch("conversation_id")
    refute_equal run_id, followup.fetch("run_id")
    assert_equal "PINE-748.", wait_for_task(followup).fetch("result")
    messages = @model_requests.pop(true).fetch("messages")
    assert_equal %w[system user assistant tool assistant user], messages.map { |message| message.fetch("role") }
    assert_equal first_tool_exchange, messages.first(4)
    assert_equal "The fixture code is PINE-748 (README.md:2).", messages[4].fetch("content")
    assert_equal "Remind me of that code", messages[5].fetch("content")
    assert_equal %w[system user assistant], recorded_run(followup.fetch("run_id")).fetch("messages").map { |message| message.fetch("role") }

    unrelated = call_tool("start_task", { task: "Start fresh" })
    refute_equal conversation_id, unrelated.fetch("conversation_id")
    assert_equal "This dialog is new.", wait_for_task(unrelated).fetch("result")
    assert_equal %w[system user], @model_requests.pop(true).fetch("messages").map { |message| message.fetch("role") }
  end

  def test_shell_tools_receive_the_local_conversation_identity_across_runs
    calls = Queue.new
    terminal = Class.new do
      define_method(:initialize) do |workspace, state_directory:, conversation_id:|
        @context = [workspace, state_directory, conversation_id]
      end

      define_method(:run) do |project, command, host_files:|
        calls << [*@context, project, command, host_files]
        { stdout: "", stderr: "", exit_status: 0, timed_out: false, truncated: false }
      end
    end

    with_project_terminal(terminal) do
      replies = [
        ["Create", "printf example > notes.txt", []],
        ["Read", "cat notes.txt", ["README.md"]],
        ["New", "ls", []]
      ].flat_map.with_index do |(answer, command, host_files), index|
        arguments = { project: "app", command: command }
        arguments[:host_files] = host_files unless host_files.empty?
        [
          {
            role: "assistant", content: nil,
            tool_calls: [{ id: "shell-#{index}", type: "function", function: {
              name: "workspace__run_command", arguments: JSON.generate(arguments)
            } }]
          },
          { role: "assistant", content: answer }
        ]
      end
      model_url = start_provider(replies)
      agent = WorkspaceRunner::Agent.new(workspace: @workspace, api_key: "provider-test", api_url: model_url)
      @service = WorkspaceRunner::TaskService.new(store: @store, agent: agent, timeout: 6)
      @app = Rack::MockRequest.new(WorkspaceRunner::MCPApp.new(service: @service, token: TOKEN))

      first = call_tool("start_task", { task: "Create notes.txt" })
      assert_equal "Create", wait_for_task(first).fetch("result")
      conversation_id = first.fetch("conversation_id")
      followup = call_tool("start_task", { task: "Read notes.txt with README.md staged", conversation_id: conversation_id })
      progress = wait_for_task(followup)
      assert_equal "Read", progress.fetch("result")
      shell_call = progress.fetch("events").find { |event| event.fetch("type") == "tool_call" }
      assert_equal({ "project" => "app", "command" => "cat notes.txt", "host_files" => ["README.md"] },
        shell_call.dig("details", "arguments"))
      unrelated = call_tool("start_task", { task: "List the files" })
      assert_equal "New", wait_for_task(unrelated).fetch("result")

      assert_equal [@workspace, @store.directory, conversation_id, "app", "printf example > notes.txt", []], calls.pop(true)
      assert_equal [@workspace, @store.directory, conversation_id, "app", "cat notes.txt", ["README.md"]], calls.pop(true)
      assert_equal [@workspace, @store.directory, unrelated.fetch("conversation_id"), "app", "ls", []], calls.pop(true)
      assert calls.empty?

      request = @model_requests.pop(true)
      schema = request.fetch("tools").find { |tool| tool.dig("function", "name") == "workspace__run_command" }
      params = schema.dig("function", "parameters")
      assert_equal %w[project command], params.fetch("required")
      assert_equal "array", params.dig("properties", "host_files", "type")
      assert_equal "string", params.dig("properties", "host_files", "items", "type")
      refute_includes JSON.generate(request), @store.directory
      refute_includes JSON.generate(request), conversation_id
    end
  end

  def test_mcp_calls_real_active_harness_file_mutation_tools
    operations = [
      ["create_directory", { path: "notes" }],
      ["create_file", { path: "notes/draft.txt", content: "Draft text\n" }],
      ["edit_file", { path: "notes/draft.txt", old_text: "Draft text", new_text: "Final text" }],
      ["move_file", { source: "notes/draft.txt", destination: "notes/final.txt" }],
      ["read_file", { path: "notes/final.txt" }],
      ["delete_file", { path: "notes/final.txt" }]
    ]
    replies = operations.each_with_index.map do |(name, arguments), index|
      {
        role: "assistant",
        content: nil,
        tool_calls: [{ id: "file-call-#{index}", type: "function", function: {
          name: "workspace__#{name}", arguments: JSON.generate(arguments)
        } }]
      }
    end
    replies << { role: "assistant", content: "Created, edited, moved, read, and deleted the file." }
    model_url = start_provider(replies)
    agent = WorkspaceRunner::Agent.new(workspace: @workspace, api_key: "provider-test", api_url: model_url)
    @service = WorkspaceRunner::TaskService.new(store: @store, agent: agent, timeout: 6)
    @app = Rack::MockRequest.new(WorkspaceRunner::MCPApp.new(service: @service, token: TOKEN))

    start_tool = parsed_result(rpc("tools/list")).fetch("tools").find { |tool| tool.fetch("name") == "start_task" }
    assert_equal true, start_tool.dig("annotations", "destructiveHint")
    assert_equal false, start_tool.dig("annotations", "readOnlyHint")

    started = call_tool("start_task", { task: "Create notes/draft.txt, edit it, move it to notes/final.txt, read it, then delete it." })
    progress = wait_for_task(started)
    run = recorded_run(started.fetch("run_id"))
    assert_equal "completed", progress.fetch("status"), run.inspect
    assert_equal replies.last.fetch(:content), progress.fetch("result")

    results = progress.fetch("events").select { |event| event.fetch("type") == "tool_result" }
    assert_equal operations.map(&:first), results.map { |event| event.dig("details", "tool") }
    assert results.all? { |event| event.dig("details", "success") }, run.inspect
    assert_equal [], Dir.children(File.join(@root, "notes"))

    first_request = @model_requests.pop(true)
    tool_names = first_request.fetch("tools").map { |tool| tool.dig("function", "name") }
    operations.each { |name, _| assert_includes tool_names, "workspace__#{name}" }
    assert_includes tool_names, "workspace__run_command"
    observations = run.fetch("messages").select { |message| message.fetch("role") == "tool" }
    assert_includes observations.fetch(4).fetch("content"), "Final text"
  end

  private

  def with_project_terminal(terminal)
    original = WorkspaceRunner.send(:remove_const, :ProjectTerminal)
    WorkspaceRunner.const_set(:ProjectTerminal, terminal)
    yield
  ensure
    WorkspaceRunner.send(:remove_const, :ProjectTerminal)
    WorkspaceRunner.const_set(:ProjectTerminal, original)
  end

  def complete_turn(run_id, task)
    @store.mark_running(run_id)
    @store.record(run_id, internal_message: { role: "user", content: task })
    @store.record(run_id, internal_message: { role: "assistant", content: "Answer to #{task}" })
    @store.finish(run_id, result: "Answer to #{task}")
  end

  def wait_for_task(started)
    Timeout.timeout(5) do
      loop do
        snapshot = call_tool("get_task", { run_id: started.fetch("run_id"), after: started.fetch("last_sequence") })
        break snapshot if %w[failed completed].include?(snapshot.fetch("status"))

        sleep 0.01
      end
    end
  end

  def recorded_run(run_id)
    JSON.parse(File.read(File.join(@state, "#{run_id}.json")))
  end

  def rpc(method, params = nil, token: @active_token || TOKEN, host: "127.0.0.1")
    @app.post("/mcp", {
      input: JSON.generate({ jsonrpc: "2.0", id: 1, method: method, params: params }.compact),
      "CONTENT_TYPE" => "application/json",
      "HTTP_ACCEPT" => "application/json, text/event-stream",
      "HTTP_MCP_PROTOCOL_VERSION" => "2025-03-26",
      "HTTP_HOST" => host,
      "HTTP_AUTHORIZATION" => token && "Bearer #{token}"
    })
  end

  def parsed_result(response)
    assert_equal 200, response.status, response.body
    body = JSON.parse(response.body)
    refute body.key?("error"), response.body
    body.fetch("result")
  end

  def call_tool(name, arguments)
    result = parsed_result(rpc("tools/call", { name: name, arguments: arguments }))
    refute result["isError"], result.inspect
    result.fetch("structuredContent")
  end

  def start_provider(replies)
    @model_requests = Queue.new
    @provider = TCPServer.new("127.0.0.1", 0)
    @provider_thread = Thread.new do
      replies.each do |message|
        socket = @provider.accept
        begin
          socket.gets
          length = nil
          while (line = socket.gets) && line != "\r\n"
            length = Integer(line.split(":", 2).last) if line.downcase.start_with?("content-length:")
          end
          @model_requests << JSON.parse(socket.read(length))
          body = JSON.generate(model: "deepseek-v4-flash", choices: [{ message: message }])
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        ensure
          socket.close
        end
      end
    rescue IOError, Errno::EBADF
      nil
    end
    "http://127.0.0.1:#{@provider.addr[1]}/chat/completions"
  end
end
