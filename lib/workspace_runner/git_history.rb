# frozen_string_literal: true

require "io/wait"
require "open3"
require "rbconfig"

module WorkspaceRunner
  class GitHistory
    READ_SECONDS = 5
    MAX_OUTPUT_BYTES = 128 * 1024
    GIT_ENV = {
      "PATH" => "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin",
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_NO_REPLACE_OBJECTS" => "1",
      "GIT_NO_LAZY_FETCH" => "1",
      "GIT_TERMINAL_PROMPT" => "0"
    }.freeze
    # Set the child's working directory from the descriptor the workspace verified.
    ENTER_REPOSITORY = "Dir.fchdir(3); IO.for_fd(3).close; exec(*ARGV)".freeze

    def self.read(metadata, limit:, offset:)
      unless limit.is_a?(Integer) && (1..30).cover?(limit) &&
             offset.is_a?(Integer) && (0..100_000).cover?(offset)
        raise Workspace::AccessDenied, "Use a commit limit of 1 to 30 and an offset of 0 to 100000"
      end

      args = [
        RbConfig.ruby, "--disable=gems", "-e", ENTER_REPOSITORY, "--",
        "git", "--no-pager", "--no-optional-locks", "--git-dir=.",
        "-c", "protocol.allow=never", "-c", "log.follow=false",
        "log", "-z", "--no-patch", "--no-notes", "--no-show-signature", "--encoding=UTF-8",
        "--format=%H%x00%aI%x00%s", "--max-count=#{limit + 1}", "--skip=#{offset}", "HEAD", "--"
      ]
      fields = capture(metadata, args).split("\0", -1)
      fields.pop
      commits = fields.each_slice(3).map do |hash, date, subject|
        { hash: hash, date: date, subject: subject.to_s.slice(0, 500) }
      end
      next_offset = offset + limit if commits.size > limit && offset + limit <= 100_000
      { source: "host_repository", commits: commits.first(limit), next_offset: next_offset }
    end

    def self.capture(metadata, args)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + READ_SECONDS
      Open3.popen2(GIT_ENV, *args, 3 => metadata, err: File::NULL, unsetenv_others: true) do |input, output, worker|
        input.close
        data = +"".b
        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          unless remaining.positive? && output.wait_readable(remaining)
            raise Workspace::AccessDenied, "Reading the workstation's Git history timed out"
          end

          chunk = output.read_nonblock(4096, exception: false)
          break if chunk.nil?
          next if chunk == :wait_readable

          data << chunk
          if data.bytesize > MAX_OUTPUT_BYTES
            raise Workspace::AccessDenied, "Git history exceeds the output limit; request fewer commits"
          end
        end
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        unless remaining.positive? && worker.join(remaining)
          raise Workspace::AccessDenied, "Reading the workstation's Git history timed out"
        end
        unless worker.value.success?
          raise Workspace::AccessDenied, "Could not read the workstation repository's HEAD history"
        end

        data.force_encoding(Encoding::UTF_8).scrub
      ensure
        if worker.alive?
          begin
            Process.kill("KILL", worker.pid)
          rescue Errno::ESRCH
            # The process finished before it could be signaled.
          end
        end
      end
    end
    private_class_method :capture
  end
end
