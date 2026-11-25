# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require_relative "../lib/workspace_runner/workspace"

class WorkspaceChangesTest < Minitest::Test
  AccessDenied = WorkspaceRunner::Workspace::AccessDenied

  def setup
    @temporary = Dir.mktmpdir
    @root = File.join(@temporary, "workspace")
    @state = File.join(@root, "private-history")
    @project = File.join(@temporary, "project")
    FileUtils.mkdir_p([@state, @project])
    File.symlink(@project, File.join(@root, "project"))
    @workspace = WorkspaceRunner::Workspace.new(@root, state_directory: @state)
  end

  def teardown
    @workspace&.close
    FileUtils.remove_entry(@temporary)
  end

  def test_changes_files_and_directories_through_a_registered_project
    assert_equal({ path: "project/new" }, @workspace.create_directory("project/new"))
    path = "project/new/notes.txt"
    assert_equal({ path: path }, @workspace.create_file(path, "Before 🦊\nAfter\n"))
    file = File.join(@project, "new/notes.txt")
    File.chmod(0o750, file)
    assert_equal({ path: path }, @workspace.edit_file(path, "🦊\nAfter", "Zoe"))
    assert_equal "Before Zoe\n", File.read(file)
    assert_equal 0o750, File.stat(file).mode & 0o777

    destination = "project/notes.txt"
    assert_equal({ source: path, destination: destination }, @workspace.move_file(path, destination))
    refute File.exist?(file)
    assert_equal "Before Zoe\n", File.read(File.join(@project, "notes.txt"))
    assert_equal({ path: destination }, @workspace.delete_file(destination))
    assert_equal ["new"], Dir.children(@project)
  end

  def test_exclusive_creates_and_moves_do_not_overwrite_existing_entries
    @workspace.create_file("source", "source")
    @workspace.create_file("destination", "destination")
    File.symlink("missing", File.join(@root, "dangling"))

    %w[destination dangling project].each do |path|
      assert_raises(AccessDenied) { @workspace.create_file(path, "new") }
      assert_raises(AccessDenied) { @workspace.move_file("source", path) }
      assert_raises(AccessDenied) { @workspace.create_directory(path) }
    end
    assert_equal "source", File.read(File.join(@root, "source"))
    assert_equal "destination", File.read(File.join(@root, "destination"))
    assert_equal %w[dangling destination private-history project source], Dir.children(@root).sort
  end

  def test_edit_rejects_missing_and_overlapping_matches_and_invalid_content
    @workspace.create_file("notes", "aaa")
    ["", "aa", "missing"].each do |old_text|
      assert_raises(AccessDenied) { @workspace.edit_file("notes", old_text, "new") }
    end
    assert_raises(AccessDenied) { @workspace.edit_file("notes", "aaa", "\xFF".b) }
    assert_raises(AccessDenied) { @workspace.create_file("binary", "\0") }
    assert_equal "aaa", File.read(File.join(@root, "notes"))
  end

  def test_changes_reject_protected_non_regular_and_unregistered_paths
    outside = File.join(@temporary, "outside")
    File.write(outside, "outside")
    File.symlink(outside, File.join(@root, "symlink"))
    File.link(outside, File.join(@root, "hardlink"))
    File.symlink(@temporary, File.join(@project, "link"))
    File.write(File.join(@root, ".env"), "private")

    %w[symlink hardlink private-history private-history/child project/link/outside .env ../outside project].each do |path|
      assert_raises(AccessDenied) { @workspace.create_file(path, "new") }
      assert_raises(AccessDenied) { @workspace.edit_file(path, "outside", "new") }
      assert_raises(AccessDenied) { @workspace.move_file(path, "moved") }
      assert_raises(AccessDenied) { @workspace.delete_file(path) }
    end
    %w[project/link/new private-history/child project/.git . ../new].each do |path|
      assert_raises(AccessDenied) { @workspace.create_directory(path) }
    end
    assert_equal "outside", File.read(outside)
    assert_equal "private", File.read(File.join(@root, ".env"))
  end

  def test_file_changes_are_serialized_within_the_workspace
    @workspace.create_file("notes", "original")
    results = %w[first second].map do |replacement|
      Thread.new do
        @workspace.edit_file("notes", "original", replacement)
        replacement
      rescue AccessDenied
        nil
      end
    end.map(&:value).compact

    assert_equal 1, results.size
    assert_equal results.first, File.read(File.join(@root, "notes"))
  end

  def test_replacing_a_parent_with_a_symlink_cannot_redirect_a_write
    original = File.join(@root, "folder")
    moved = File.join(@root, "moved-folder")
    outside = File.join(@temporary, "outside")
    FileUtils.mkdir_p([original, outside])
    open_entry = @workspace.method(:open_entry)
    @workspace.define_singleton_method(:open_entry) do |directory, name|
      open_entry.call(directory, name).tap do |entry|
        if name == "folder" && entry
          File.rename(original, moved)
          File.symlink(outside, original)
        end
      end
    end

    @workspace.create_file("folder/notes", "workspace content")
    assert_equal "workspace content", File.read(File.join(moved, "notes"))
    assert_empty Dir.children(outside)
    assert_raises(AccessDenied) { @workspace.create_file("folder/new", "new content") }
  end
end
