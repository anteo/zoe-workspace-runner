# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../lib/workspace_runner/workspace"

class GitHistoryTest < Minitest::Test
  def setup
    @temporary = Dir.mktmpdir
    root = File.join(@temporary, "workspace")
    @project = File.join(@temporary, "repository")
    state = File.join(@temporary, "state")
    [root, @project, state].each { |path| Dir.mkdir(path) }
    File.symlink(@project, File.join(root, "project"))
    @workspace = WorkspaceRunner::Workspace.new(root, state_directory: state)
  end

  def teardown
    @workspace&.close
    FileUtils.remove_entry(@temporary)
  end

  def test_reads_original_head_with_pagination
    git("init", "--quiet")
    git("commit", "--quiet", "--allow-empty", "-m", "First commit")
    first_hash = git("rev-parse", "HEAD").strip
    git("commit", "--quiet", "--allow-empty", "-m", "Второй коммит")
    second_hash = git("rev-parse", "HEAD").strip

    first_page = @workspace.git_history("project", limit: 1)
    assert_equal "host_repository", first_page.fetch(:source)
    assert_equal 1, first_page.fetch(:next_offset)
    assert_equal 1, first_page.fetch(:commits).size
    assert_equal second_hash, first_page.fetch(:commits).first.fetch(:hash)
    assert_equal "Второй коммит", first_page.fetch(:commits).first.fetch(:subject)

    second_page = @workspace.git_history("project", limit: 1, offset: first_page.fetch(:next_offset))
    assert_equal [first_hash], second_page.fetch(:commits).map { |commit| commit.fetch(:hash) }
    assert_nil second_page.fetch(:next_offset)
  end

  def test_rejects_git_directory_links_and_paths_outside_the_shared_project
    external = File.join(@temporary, "external")
    Dir.mkdir(external)
    File.symlink(external, File.join(@project, ".git"))

    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.git_history("project") }
    assert_raises(WorkspaceRunner::Workspace::AccessDenied) { @workspace.git_history("../repository") }
  end

  private

  def git(*arguments)
    output, error, status = Open3.capture3("git", "-c", "user.name=Tester", "-c", "user.email=tester@example.com",
      "-c", "commit.gpgSign=false", *arguments, chdir: @project)
    assert status.success?, error
    output
  end
end
