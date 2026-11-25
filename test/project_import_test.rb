# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/workspace_runner/workspace"

class ProjectImportTest < Minitest::Test
  def setup
    @temp = Dir.mktmpdir
    root = File.join(@temp, "workspace")
    @project = File.join(root, "app")
    @destination = File.join(@temp, "import")
    [File.join(@project, "lib"), @destination].each { |dir| FileUtils.mkdir_p(dir) }
    File.write(File.join(@project, "lib", "example.rb"), "puts 42")
    File.write(File.join(@project, ".env"), "private")
    File.symlink(@temp, File.join(@project, "link"))
    state = File.join(@temp, "state")
    Dir.mkdir(state)
    @workspace = WorkspaceRunner::Workspace.new(root, state_directory: state)
    @identity = @workspace.project_identity("app")
  end

  def teardown
    @workspace.close
    FileUtils.remove_entry(@temp)
  end

  def test_exports_only_requested_files_from_the_pinned_project
    @workspace.export_project_files("app", @identity, ["lib/example.rb"], @destination)
    assert_equal ["lib", "lib/example.rb"], Dir.glob("**/*", base: @destination)
    assert_equal "puts 42", File.read(File.join(@destination, "lib", "example.rb"))
  end

  def test_rejects_hidden_paths_links_traversal_and_directories
    [".env", "link/workspace/app/.env", "../app/lib/example.rb", "lib", "/etc/hosts"].each do |path|
      assert_raises(WorkspaceRunner::Workspace::AccessDenied) do
        @workspace.export_project_files("app", @identity, [path], @destination)
      end
    end
  end

  def test_replaced_project_cannot_supply_files_to_the_original_dialog_checkout
    File.rename(@project, "#{@project}-original")
    Dir.mkdir(@project)
    refute_equal @identity, @workspace.project_identity("app")
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) do
      @workspace.export_project("app", @destination, identity: @identity)
    end
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) do
      @workspace.export_project_files("app", @identity, ["lib/example.rb"], @destination)
    end
  end
end
