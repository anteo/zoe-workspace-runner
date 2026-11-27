# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require_relative "../lib/workspace_runner/workspace"
require_relative "../lib/workspace_runner/project_terminal"

class ProjectTerminalTest < Minitest::Test
  class RecordingTerminal < WorkspaceRunner::ProjectTerminal
    attr_reader :arguments, :snapshot_entries, :snapshot_contents, :worktrees, :command_contents
    attr_accessor :fail_initialization

    private

    def docker_endpoint
      "unix:///local-test.sock"
    end

    def execute(arguments, _seconds)
      return unless arguments.include?("run")

      first_mount = arguments.index("--mount")
      source = arguments.fetch(first_mount + 1).split(",").fetch(1).delete_prefix("source=")
      (@worktrees ||= []) << source
      if arguments.last == BOOTSTRAP
        return { stderr: "baseline error", exit_status: 1 } if fail_initialization

        @snapshot_entries = Dir.glob("**/*", File::FNM_DOTMATCH, base: source)
        @snapshot_contents = File.binread(File.join(source, "script"))
      end
      @arguments = arguments
      command_mount = arguments.each_cons(2).find { |flag, value| flag == "--mount" && value.include?("target=/workspace-command.sh") }
      @command_contents = File.binread(command_mount.last.split(",").fetch(1).delete_prefix("source=")) if command_mount
      { stdout: "success", stderr: "", exit_status: 0, timed_out: false, truncated: false }
    end
  end

  def setup
    @temporary = Dir.mktmpdir
    @root = File.join(@temporary, "workspace")
    @project = File.join(@root, "app")
    @state = File.join(@project, "runner-state")
    @conversation_id = SecureRandom.uuid
    FileUtils.mkdir_p([@project, @state])
    File.binwrite(File.join(@project, "script"), "#!/bin/sh\nprintf 'hello'\n")
    @workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
  end

  def teardown
    @workspace.close
    FileUtils.remove_entry(@temporary)
  end

  def test_mounts_a_filtered_snapshot_and_reads_the_command_from_a_file
    %w[.git .env credentials.yml ignored.pem].each do |name|
      File.write(File.join(@project, name), "private")
    end
    FileUtils.mkdir_p(File.join(@project, "node_modules"))
    File.symlink("/etc/passwd", File.join(@project, "symlink"))
    File.link(File.join(@project, "script"), File.join(@project, "hardlink"))
    File.unlink(File.join(@project, "script"))
    File.write(File.join(@project, "script"), "new contents")
    terminal = new_terminal
    command = "#{'#' * 160_000}\nprintf '%s' \"$(pwd)\""
    result = terminal.run("app", command)

    assert_equal 0, result[:exit_status]
    assert_match(/persist for this conversation and project/, result[:git_context])
    assert_equal [".", "hardlink", "script"], terminal.snapshot_entries
    assert_equal "new contents", terminal.snapshot_contents
    assert_equal command, terminal.command_contents
    assert_equal "/workspace-command.sh", terminal.arguments.last
    assert_includes terminal.arguments, "--network=none"
    assert_includes terminal.arguments, "--pull=never"
    mount = terminal.arguments.fetch(terminal.arguments.index("--mount") + 1).split(",")
    assert_equal ["type=bind", "source=#{terminal.worktrees.last}", "target=/project"], mount
    assert terminal.worktrees.last.start_with?(File.join(File.realpath(@state), "terminals", ""))
  end

  def test_excludes_both_names_of_a_hardlinked_file
    File.link(File.join(@project, "script"), File.join(@project, "hardlink"))
    destination = Dir.mktmpdir
    @workspace.export_project("app", destination)
    assert_empty Dir.children(destination)
  ensure
    FileUtils.remove_entry(destination) if destination
  end

  def test_exports_a_project_registered_as_a_workspace_symlink
    external = File.join(@temporary, "external")
    FileUtils.mkdir_p(external)
    File.write(File.join(external, "script"), "linked project")
    File.symlink(external, File.join(@root, "linked"))
    linked_workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
    terminal = new_terminal(workspace: linked_workspace)

    terminal.run("linked", "pwd")
    assert_equal "linked project", terminal.snapshot_contents
  ensure
    linked_workspace&.close
  end

  def test_excludes_rails_uploads_from_the_terminal_but_keeps_storage_in_other_projects
    FileUtils.mkdir_p(File.join(@project, "storage"))
    File.write(File.join(@project, "storage", "example"), "sample")
    terminal = new_terminal
    terminal.run("app", "pwd")
    assert_includes terminal.snapshot_entries, "storage/example"

    FileUtils.mkdir_p(File.join(@project, "bin"))
    File.write(File.join(@project, "bin", "rails"), "launcher")
    rails_terminal = new_terminal(conversation_id: SecureRandom.uuid)
    rails_terminal.run("app", "pwd")
    refute_includes rails_terminal.snapshot_entries, "storage"
    assert_includes rails_terminal.snapshot_entries, "bin/rails"
  end

  def test_rejects_root_nested_selections_hidden_projects_and_files
    File.write(File.join(@root, "document"), "regular file")
    terminal = new_terminal
    [".", "/", "app/.", "app/nested", ".git", "document"].each do |path|
      assert_raises(WorkspaceRunner::Workspace::AccessDenied) { terminal.run(path, "pwd") }
    end
  end

  def test_caps_each_output_stream_and_keeps_the_exit_status
    terminal = new_terminal(implementation: WorkspaceRunner::ProjectTerminal)
    ruby = RbConfig.ruby
    result = terminal.send(:execute, [ruby, "-e", "STDOUT.write('a'*150_000); STDERR.write('b'*150_000); exit 7"], 5)

    assert_equal 7, result[:exit_status]
    assert_equal "a" * WorkspaceRunner::ProjectTerminal::MAX_OUTPUT_BYTES, result[:stdout]
    assert_equal "b" * WorkspaceRunner::ProjectTerminal::MAX_OUTPUT_BYTES, result[:stderr]
    assert result[:truncated]
    refute result[:timed_out]
  end

  def test_kills_transport_process_after_timeout
    terminal = new_terminal(implementation: WorkspaceRunner::ProjectTerminal)
    result = terminal.send(:execute, [RbConfig.ruby, "-e", "sleep 10"], 0.1)

    assert result[:timed_out]
    assert_nil result[:exit_status]
  end

  def test_reuses_the_worktree_and_refreshes_only_explicit_host_files
    terminal = new_terminal
    terminal.run("app", "pwd")
    snapshot, worktree = terminal.worktrees
    File.write(File.join(@project, "script"), "new host contents")
    terminal.run("app", "cat /host-files/script", host_files: ["script"])

    assert_equal [snapshot, worktree, worktree], terminal.worktrees
    assert_equal "#!/bin/sh\nprintf 'hello'\n", File.read(File.join(worktree, "script"))
    mounts = terminal.arguments.each_cons(2).filter_map { |flag, value| value.split(",") if flag == "--mount" }
    assert mounts.any? { |mount| mount.last(2) == ["target=/host-files", "readonly"] }
  end

  def test_failed_initialization_can_be_retried
    terminal = new_terminal
    terminal.fail_initialization = true
    assert_raises(WorkspaceRunner::ProjectTerminal::Unavailable) { terminal.run("app", "pwd") }
    terminal.fail_initialization = false
    terminal.run("app", "pwd")

    failed, retried, worktree = terminal.worktrees
    refute_equal failed, retried
    assert File.directory?(worktree)
    refute File.exist?(failed)
  end

  def test_rejects_removed_projects_and_uses_fresh_worktrees_for_replacements
    first = File.join(@root, "other")
    FileUtils.mkdir_p(first)
    File.write(File.join(first, "script"), "first project")
    terminal = new_terminal
    terminal.run("other", "pwd")
    old_worktree = terminal.worktrees.last
    File.write(File.join(old_worktree, "old_change"), "local work")

    File.rename(first, File.join(@root, "old"))
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { terminal.run("other", "pwd") }
    FileUtils.mkdir_p(first)
    File.write(File.join(first, "script"), "replacement project")

    terminal.run("other", "pwd")
    assert_equal "replacement project", terminal.snapshot_contents
    refute_equal old_worktree, terminal.worktrees.last
    refute File.exist?(File.join(terminal.worktrees.last, "old_change"))
  end

  def test_rejects_invalid_conversation_ids
    [nil, "../other", "x" * 36, "\u{2603}" * 36].each do |id|
      assert_raises(ArgumentError) { new_terminal(conversation_id: id) }
    end
  end

  def test_direct_access_rejects_a_project_containing_runner_state
    terminal = new_terminal(direct_projects: ["app"])
    error = assert_raises(WorkspaceRunner::Workspace::AccessDenied) { terminal.run("app", "pwd") }
    assert_match(/overlap the runner's state directory/, error.message)
  end

  def test_read_only_access_mounts_the_original_without_building_a_snapshot
    state = File.join(@temporary, "read-only-state")
    Dir.mkdir(state)
    workspace = WorkspaceRunner::Workspace.new(@root, state_directory: state)
    terminal = RecordingTerminal.new(workspace, state_directory: state, conversation_id: @conversation_id,
      direct_projects: ["app"], read_only_projects: ["app"])

    result = terminal.run("app", "pwd")

    assert_equal [File.realpath(@project)], terminal.worktrees
    assert_includes terminal.arguments, "type=bind,source=#{File.realpath(@project)},target=/project,readonly,bind-recursive=disabled"
    assert_equal WorkspaceRunner::ProjectTerminal::READ_ONLY_CONTEXT, result.fetch(:git_context)
  ensure
    workspace&.close
  end

  def test_direct_access_writes_to_the_original_project_and_masks_local_credentials
    terminal_class = WorkspaceRunner::ProjectTerminal
    state = File.join(@temporary, "direct-state")
    Dir.mkdir(state)
    workspace = WorkspaceRunner::Workspace.new(@root, state_directory: state)
    terminal = terminal_class.new(workspace, state_directory: state, conversation_id: @conversation_id, direct_projects: ["app"])
    begin
      terminal.send(:docker_endpoint)
    rescue WorkspaceRunner::ProjectTerminal::Unavailable => error
      skip error.message
    end
    unless system("docker", "image", "inspect", ENV.fetch("WORKSPACE_RUNNER_TERMINAL_IMAGE", terminal_class::DEFAULT_IMAGE), out: File::NULL, err: File::NULL)
      skip "Project terminal Docker image is unavailable"
    end

    File.write(File.join(@project, ".env"), "private")
    command = "test ! -s .env && test ! -w .env && cat > live.md <<'EOF'\n#{'тест' * 3_000}\nEOF"
    result = terminal.run("app", command)
    assert_equal 0, result[:exit_status], result[:stderr]
    assert_equal "#{'тест' * 3_000}\n", File.read(File.join(@project, "live.md"))
    assert_equal "private", File.read(File.join(@project, ".env"))
    assert_match(/original workstation project/, result[:git_context])
  ensure
    workspace&.close
  end

  def test_persists_git_across_containers_and_runner_restarts_with_dialog_isolation
    terminal = new_terminal(implementation: WorkspaceRunner::ProjectTerminal)
    begin
      terminal.send(:docker_endpoint)
    rescue WorkspaceRunner::ProjectTerminal::Unavailable => error
      skip error.message
    end
    unless system("docker", "image", "inspect", ENV.fetch("WORKSPACE_RUNNER_TERMINAL_IMAGE", WorkspaceRunner::ProjectTerminal::DEFAULT_IMAGE), out: File::NULL, err: File::NULL)
      skip "Project terminal Docker image is unavailable"
    end

    result = terminal.run("app", "printf terminal > new; git add new && git commit -qm persistent")
    assert_equal 0, result[:exit_status], result[:stderr]
    assert_equal "persistent\nterminal", terminal.run("app", "git log -1 --format=%s && cat new")[:stdout]
    File.write(File.join(@project, "script"), "host change")
    @workspace.close
    @workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
    restarted = new_terminal(implementation: WorkspaceRunner::ProjectTerminal)
    result = restarted.run("app", "git log -1 --format=%s && cat new && cat /host-files/script && test ! -w /host-files/script", host_files: ["script"])
    assert_equal 0, result[:exit_status], result[:stderr]
    assert_equal "persistent\nterminalhost change", result[:stdout]

    isolated = new_terminal(implementation: WorkspaceRunner::ProjectTerminal, conversation_id: SecureRandom.uuid)
    result = isolated.run("app", "test ! -e new && git log -1 --format=%s && cat script")
    assert_equal 0, result[:exit_status], result[:stderr]
    assert_equal "Project snapshot\nhost change", result[:stdout]
  end

  private

  def new_terminal(implementation: RecordingTerminal, workspace: @workspace, conversation_id: @conversation_id, direct_projects: [])
    implementation.new(workspace, state_directory: @state, conversation_id: conversation_id, direct_projects: direct_projects)
  end
end
