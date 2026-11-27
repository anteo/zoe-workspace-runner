# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "tmpdir"
require "securerandom"

module WorkspaceRunner
  class ProjectTerminal
    class Unavailable < StandardError; end

    DEFAULT_IMAGE = "ruby:4.0.4-bookworm"
    MAX_COMMAND_BYTES = 256 * 1024
    MAX_OUTPUT_BYTES = 128 * 1024
    COMMAND_SECONDS = 100
    TRANSPORT_SECONDS = 115
    CLEANUP_SECONDS = 5
    UNPRIVILEGED_ID = 65534
    DOCKER_PATH = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
    UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
    GIT_CONTEXT = "Git starts from a filtered project snapshot. Files, changes, and Git history persist for this conversation and project. The terminal worktree and host workspace files are independent."
    DIRECT_CONTEXT = "This terminal uses the original workstation project and its Git repository. File and Git changes take effect on the workstation."
    READ_ONLY_CONTEXT = "This terminal mounts the original workstation project read-only. Use /tmp for temporary files."

    BOOTSTRAP = <<~SH.freeze
      set -eu
      git init --quiet --template= .
      git config user.name Workspace
      git config user.email workspace@localhost
      git -c core.hooksPath=/dev/null add --force -- .
      git -c core.hooksPath=/dev/null commit --quiet --allow-empty --message="Project snapshot"
    SH

    def initialize(workspace, state_directory:, conversation_id:, image: ENV.fetch("WORKSPACE_RUNNER_TERMINAL_IMAGE", DEFAULT_IMAGE),
                   direct_projects: ENV.fetch("WORKSPACE_RUNNER_DIRECT_PROJECTS", "").split(",").map(&:strip),
                   read_only_projects: ENV.fetch("WORKSPACE_RUNNER_READ_ONLY_PROJECTS", "").split(",").map(&:strip))
      @workspace = workspace
      unless conversation_id.is_a?(String) && conversation_id.ascii_only? && UUID.match?(conversation_id)
        raise ArgumentError, "Invalid workspace conversation ID"
      end

      @conversation_id = conversation_id.dup.freeze
      @state_directory = state_directory
      @image = image
      @direct_projects = direct_projects
      @read_only_projects = read_only_projects
      unless image.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.:\/@-]{0,254}\z/)
        raise ArgumentError, "Invalid project terminal image reference"
      end
    end

    def run(project, command, host_files: [])
      unless command.is_a?(String) && (1..MAX_COMMAND_BYTES).cover?(command.bytesize) && !command.include?("\0")
        raise ArgumentError, "Specify a shell command of up to #{MAX_COMMAND_BYTES} bytes"
      end
      raise ArgumentError, "Host files must be an array of project-relative paths" unless host_files.is_a?(Array)

      identity = @workspace.project_identity(project)
      read_only = @read_only_projects.include?(project)
      direct = read_only || @direct_projects.include?(project)
      session_owner = direct ? "direct" : @conversation_id
      session_key = Digest::SHA256.hexdigest([session_owner, project, *identity].join("\0"))
      root = private_directory(File.join(File.realpath(@state_directory), "terminals"))
      session = private_directory(File.join(root, session_key))
      container_name = "zoe-terminal-#{Digest::SHA256.hexdigest(session)}"
      lock_path = File.join(session, "lock")
      File.open(lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        ensure_project_identity(project, identity)
        endpoint = docker_endpoint
        Dir.mktmpdir("docker-", session) do |config|
          docker = ["docker", "--config", config, "--host", endpoint]
          worktree, mounts = prepare_project(docker, session, config, project, identity, direct:)
          unless host_files.empty?
            host_export = export_host_files(config, project, identity, host_files)
            mounts << bind_mount(host_export, "/host-files", readonly: true)
          end
          command_file = File.join(config, "command.sh")
          File.binwrite(command_file, command)
          File.chmod(0o444, command_file)
          mounts << bind_mount(command_file, "/workspace-command.sh", readonly: true)
          ensure_project_identity(project, identity)
          result = run_container(docker, container_name, worktree,
            ["timeout", "--kill-after=2", COMMAND_SECONDS.to_s, "/bin/sh", "/workspace-command.sh"], mounts:, direct:, read_only:)
          git_context = if read_only
            READ_ONLY_CONTEXT
          elsif direct
            DIRECT_CONTEXT
          else
            GIT_CONTEXT
          end
          result.merge(git_context:)
        end
      end
    end

    private

    def private_directory(path)
      begin
        Dir.mkdir(path, 0o700)
      rescue Errno::EEXIST
        # The directory is shared by runner instances using the same state.
      end
      stat = File.lstat(path)
      unless stat.directory? && stat.uid == Process.euid && (stat.mode & 0o077).zero?
        raise Unavailable, "Project terminal state directory must be private to the runner"
      end

      path
    end

    def ensure_project_identity(project, identity)
      unless @workspace.project_identity(project) == identity
        raise Workspace::AccessDenied, "Workspace project changed during terminal setup"
      end
    end

    def prepare_project(docker, session, config, project, identity, direct:)
      if direct
        path = @workspace.direct_project_path(project, identity:, state_directory: @state_directory)
        return [path, protected_mounts(path, config)]
      end

      path = File.join(session, "project")
      initialize_worktree(docker, session, path, project, identity) unless File.directory?(path)
      [path, []]
    end

    def protected_mounts(project, config)
      # Protect common local credentials while preserving normal Git metadata and project dotfiles.
      paths = Dir.children(project).select { |name| name == ".env" || name.start_with?(".env.") }
      paths -= [".env.example", ".env.sample", ".env.template"]
      paths += [".kamal", "config/master.key", "config/credentials"]
      paths << "storage" if File.file?(File.join(project, "bin/rails"))
      empty_file = File.join(config, "empty-file")
      File.write(empty_file, "")
      File.chmod(0o444, empty_file)
      empty_directory = File.join(config, "empty-directory")
      Dir.mkdir(empty_directory, 0o755)
      paths.filter_map do |relative|
        target = File.join(project, relative)
        stat = File.lstat(target)
        unless !File.symlink?(File.dirname(target)) && (stat.file? || stat.directory?)
          raise Workspace::AccessDenied, "Cannot protect #{relative} inside the direct project mount"
        end

        empty = stat.directory? ? empty_directory : empty_file
        bind_mount(empty, "/project/#{relative}", readonly: true)
      rescue Errno::ENOENT
        nil
      end
    end

    def initialize_worktree(docker, session, worktree, project, identity)
      Dir.mktmpdir("initialize-", session) do |temporary|
        staged = File.join(temporary, "project")
        Dir.mkdir(staged, 0o700)
        @workspace.export_project(project, staged, identity: identity)
        FileUtils.chown_R(UNPRIVILEGED_ID, UNPRIVILEGED_ID, staged) if Process.euid.zero?
        ensure_project_identity(project, identity)
        result = run_container(docker, "zoe-terminal-init-#{SecureRandom.hex(12)}", staged, ["/bin/sh", "-c", BOOTSTRAP])
        unless result[:exit_status] == 0 && !result[:timed_out]
          raise Unavailable, "Could not initialize project terminal Git baseline: #{result[:stderr]}".strip
        end

        ensure_project_identity(project, identity)
        File.rename(staged, worktree)
      end
    end

    def export_host_files(temporary, project, identity, paths)
      destination = File.join(temporary, "host-files")
      Dir.mkdir(destination, 0o755)
      @workspace.export_project_files(project, identity, paths, destination)
      destination
    end

    def run_container(docker, name, worktree, arguments, mounts: [], direct: false, read_only: false)
      result = execute(docker + docker_arguments(name, worktree, arguments, mounts:, direct:, read_only:), TRANSPORT_SECONDS)
      result
    ensure
      execute(docker + ["rm", "--force", name], CLEANUP_SECONDS) if result.nil? || result[:timed_out]
    end

    def docker_endpoint
      sockets = ["/var/run/docker.sock", File.join(Dir.home, ".docker", "run", "docker.sock")]
      socket = sockets.find { |path| File.socket?(path) }
      raise Unavailable, "Project terminal requires a running local Docker daemon" unless socket

      "unix://#{socket}"
    end

    def docker_arguments(name, worktree, arguments, mounts:, direct:, read_only:)
      project_mount = bind_mount(worktree, "/project", readonly: read_only, non_recursive: direct)
      uid, gid = Process.euid.zero? ? [UNPRIVILEGED_ID, UNPRIVILEGED_ID] : [Process.euid, Process.egid]
      [
        "run", "--name", name, "--rm", "--pull=never", "--init", "--log-driver=none",
        "--network=none", "--ipc=private", "--read-only", "--cap-drop=ALL",
        "--security-opt=no-new-privileges", "--pids-limit=256", "--memory=1g", "--cpus=2",
        "--ulimit=fsize=536870912:536870912", "--user=#{uid}:#{gid}",
        "--env=HOME=/tmp", "--env=GIT_CONFIG_NOSYSTEM=1",
        "--tmpfs=/tmp:rw,nosuid,nodev,size=256m,mode=1777",
        *[project_mount, *mounts].flat_map { |mount| ["--mount", mount] },
        "--workdir=/project", "--entrypoint=/usr/bin/env", @image, *arguments
      ]
    end

    def bind_mount(source, target, readonly: false, non_recursive: false)
      options = ["type=bind", "source=#{source}", "target=#{target}"]
      options << "readonly" if readonly
      options << "bind-recursive=disabled" if non_recursive
      options.map do |option|
        # Docker parses mount options as CSV.
        option.match?(/[",\r\n]/) ? %Q("#{option.gsub('"', '""')}") : option
      end.join(",")
    end

    def execute(arguments, seconds)
      result = { stdout: +"".b, stderr: +"".b, exit_status: nil, timed_out: false, truncated: false }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds

      Open3.popen3({ "PATH" => DOCKER_PATH }, *arguments, unsetenv_others: true) do |stdin, stdout, stderr, process|
        stdin.close
        streams = { stdout => result[:stdout], stderr => result[:stderr] }
        until streams.empty? && !process.alive?
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            result[:timed_out] = true
            Process.kill("KILL", process.pid) if process.alive?
            break
          end

          readable = IO.select(streams.keys, nil, nil, streams.empty? ? [remaining, 0.05].min : remaining)
          readable&.first&.each do |stream|
            chunk = stream.read_nonblock(4096, exception: false)
            if chunk.nil?
              streams.delete(stream)
            elsif chunk != :wait_readable
              buffer = streams.fetch(stream)
              available = MAX_OUTPUT_BYTES - buffer.bytesize
              result[:truncated] = true if chunk.bytesize > available
              buffer << chunk.byteslice(0, available)
            end
          end
        end

        result[:exit_status] = process.value.exitstatus
        result[:timed_out] ||= result[:exit_status] == 124
      end
      result[:stdout] = result[:stdout].force_encoding(Encoding::UTF_8).scrub
      result[:stderr] = result[:stderr].force_encoding(Encoding::UTF_8).scrub
      result
    rescue Errno::ENOENT
      raise Unavailable, "Project terminal requires a local Docker installation"
    end
  end
end
