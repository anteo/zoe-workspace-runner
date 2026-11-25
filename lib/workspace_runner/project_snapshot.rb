# frozen_string_literal: true

require "fileutils"

module WorkspaceRunner
  module ProjectSnapshot
    SNAPSHOT_CACHE_DIRECTORIES = %w[node_modules].freeze
    ROOT_CACHE_DIRECTORIES = %w[log tmp].freeze
    MAX_SNAPSHOT_ENTRIES = 20_000
    MAX_SNAPSHOT_BYTES = 128 * 1024 * 1024

    def project_identity(project)
      with_project(project) { |_dir, identity| identity }
    end

    def export_project(project, destination, identity: nil)
      with_project(project, identity) do |directory|
        remaining = [MAX_SNAPSHOT_ENTRIES, MAX_SNAPSHOT_BYTES]
        excluded = ROOT_CACHE_DIRECTORIES.dup
        with_entry(directory, "bin") do |bin|
          with_entry(bin, "rails") { |launcher| excluded << "storage" if launcher.stat.file? }
        end
        copy_project_directory(directory, destination, remaining, 1, excluded: excluded)
      end
    end

    def export_project_files(project, identity, paths, destination)
      unless paths.is_a?(Array) && (1..32).cover?(paths.size)
        raise Workspace::AccessDenied, "Select between one and 32 project files"
      end

      with_project(project, identity) do |directory|
        remaining = [paths.size, MAX_SNAPSHOT_BYTES]
        paths.uniq.each do |path|
          parts = components(path)
          unless parts.any? && parts.join("/") == path && parts.size < Workspace::MAX_PATH_DEPTH
            raise Workspace::AccessDenied, "Use file paths relative to the selected project"
          end

          open_path(path, root: directory) do |entry|
            stat = entry.stat
            raise Workspace::AccessDenied, "Select regular project files" unless stat.file?

            target = File.join(destination, path)
            FileUtils.mkdir_p(File.dirname(target), mode: 0o755)
            copy_project_file(entry, target, stat, remaining)
          end
        end
      end
    end

    private

    def with_project(project, expected_identity = nil)
      parts = components(project)
      unless parts.size == 1 && parts.first == project
        raise Workspace::AccessDenied, "Select an immediate project directory by its workspace name"
      end

      open_path(project) do |directory|
        stat = directory.stat
        raise Workspace::AccessDenied, "Select a project directory" unless stat.directory?

        identity = [stat.dev, stat.ino]
        if expected_identity && identity != expected_identity
          raise Workspace::AccessDenied, "Project directory changed during the operation"
        end
        yield directory, identity
      end
    end

    def copy_project_directory(directory, destination, remaining, depth, excluded: [])
      if depth > Workspace::MAX_PATH_DEPTH
        raise Workspace::AccessDenied, "Project snapshot exceeds the workspace depth limit"
      end

      names, truncated, scanned = directory_names(directory, remaining[0])
      raise Workspace::AccessDenied, "Project snapshot exceeds the entry limit" if truncated

      remaining[0] -= scanned
      names.each do |name|
        with_entry(directory, name) do |entry|
          path = File.join(destination, name)
          stat = entry.stat
          if stat.directory?
            next if SNAPSHOT_CACHE_DIRECTORIES.include?(name)
            next if excluded.include?(name)

            Dir.mkdir(path, 0o755)
            File.chmod(0o755, path)
            copy_project_directory(entry, path, remaining, depth + 1)
          else
            copy_project_file(entry, path, stat, remaining)
          end
        end
      end
    end

    def copy_project_file(entry, path, stat, remaining)
      if stat.size > remaining[1]
        raise Workspace::AccessDenied, "Project snapshot exceeds the byte limit"
      end

      mode = stat.executable? ? 0o755 : 0o644
      copied = File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
        file.chmod(mode)
        IO.copy_stream(entry, file, remaining[1] + 1)
      end

      if copied > remaining[1] || entry.stat.nlink != 1
        raise Workspace::AccessDenied, "Project file changed or exceeded the snapshot limit"
      end

      remaining[1] -= copied
    end
  end
end
