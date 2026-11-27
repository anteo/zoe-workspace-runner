# frozen_string_literal: true

require "fiddle"
require_relative "git_history"
require_relative "project_snapshot"
require "securerandom"

module WorkspaceRunner
  class Workspace
    include ProjectSnapshot

    class AccessDenied < StandardError; end

    BLOCKED_NAMES = %w[credentials.yml credentials.yml.enc id_dsa id_ecdsa id_ed25519 id_rsa key.pem secrets.yml].freeze
    BLOCKED_EXTENSIONS = %w[.key .keystore .p12 .pem .pfx].freeze
    MAX_LIST_ENTRIES = 150
    MAX_DIRECTORY_ENTRIES = 2_000
    MAX_PATH_DEPTH = 32
    MAX_READ_BYTES = 256 * 1024
    MAX_LINE_CHARS = 600
    MAX_SEARCH_ENTRIES = 800
    MAX_SEARCH_FILES = 120
    MAX_MATCHES = 30
    MAX_LINK_BYTES = 4_096
    OPEN_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
    OPEN_AT = Fiddle::Function.new(
      Fiddle::Handle::DEFAULT["openat"],
      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT],
      Fiddle::TYPE_INT
    )

    READ_LINK_AT = Fiddle::Function.new(
      Fiddle::Handle::DEFAULT["readlinkat"],
      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T],
      Fiddle::TYPE_SSIZE_T
    )

    CREATE_AT = Fiddle::Function.new(
      Fiddle::Handle::DEFAULT["openat"],
      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT, Fiddle::TYPE_VARIADIC],
      Fiddle::TYPE_INT
    )
    MKDIR_AT = Fiddle::Function.new(
      Fiddle::Handle::DEFAULT["mkdirat"],
      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT],
      Fiddle::TYPE_INT
    )
    UNLINK_AT = Fiddle::Function.new(
      Fiddle::Handle::DEFAULT["unlinkat"],
      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT],
      Fiddle::TYPE_INT
    )
    RENAME_ARGUMENTS = [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP].freeze
    RENAME_AT = Fiddle::Function.new(Fiddle::Handle::DEFAULT["renameat"], RENAME_ARGUMENTS, Fiddle::TYPE_INT)
    RENAME_EXCLUSIVE = if RUBY_PLATFORM.include?("darwin")
      ["renameatx_np", 0x4] # RENAME_EXCL
    elsif RUBY_PLATFORM.include?("linux")
      ["renameat2", 1] # RENAME_NOREPLACE
    end
    if RENAME_EXCLUSIVE
      RENAME_EXCLUSIVE_AT = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT[RENAME_EXCLUSIVE.first], RENAME_ARGUMENTS + [Fiddle::TYPE_INT], Fiddle::TYPE_INT
      )
    end

    def initialize(root, state_directory:)
      root_path = @root_path = File.realpath(root)
      state_path = File.realpath(state_directory)
      if root_path == state_path || root_path.start_with?(File.join(state_path, ""))
        raise ArgumentError, "Run history directory must not contain the workspace root"
      end

      state = File.stat(state_path)
      @state_identity = [state.dev, state.ino]
      @root = File.open(root_path, OPEN_FLAGS)
      unless @root.stat.directory?
        @root.close
        raise ArgumentError, "Workspace root must be a directory"
      end
      @workspace_ancestors = ancestor_identities(@root)
      @mutations = Mutex.new
      @projects = {}
      names, = directory_names(@root, MAX_DIRECTORY_ENTRIES)
      names.each do |name|
        link = link_target(@root, name)
        next unless link

        project = open_project(root_path, link)
        @projects[name] = [link, project] if project
      end
    end

    def close
      @projects.each_value { |_, directory| directory.close }
      @root.close
    end

    def git_history(project, limit: 15, offset: 0)
      with_project(project) do |directory|
        with_entry(directory, ".git") do |metadata|
          unless metadata.stat.directory?
            raise AccessDenied, "Git history requires a .git directory in the workstation project"
          end

          GitHistory.read(metadata, limit: limit, offset: offset).merge(project: project)
        end || raise(AccessDenied, "Git history requires a .git directory in the workstation project")
      end
    end

    def direct_project_path(project, identity:, state_directory:)
      with_project(project, identity) do
        path = File.realpath(File.join(@root_path, project))
        stat = File.stat(path)
        unless stat.directory? && [stat.dev, stat.ino] == identity
          raise AccessDenied, "Project directory changed before the terminal could open it"
        end

        state_path = File.realpath(state_directory)
        if path == state_path || state_path.start_with?(File.join(path, "")) || path.start_with?(File.join(state_path, ""))
          raise AccessDenied, "Direct terminal access cannot overlap the runner's state directory"
        end

        path
      end
    rescue SystemCallError
      raise AccessDenied, "Project directory is unavailable for direct terminal access"
    end

    def list(path)
      entries, truncated = open_path(path) do |directory|
        names, scan_limited = directory_names(directory, MAX_DIRECTORY_ENTRIES)
        entries = names.filter_map do |name|
          if directory.equal?(@root) && active_project(name)
            "#{name}/"
          else
            with_entry(directory, name) { |entry| entry.stat.directory? ? "#{name}/" : name }
          end
        end
        [entries.first(MAX_LIST_ENTRIES), scan_limited || entries.size > MAX_LIST_ENTRIES]
      end
      { path: path, entries: entries, truncated: truncated }
    end

    def read(path, start_line: 1, lines: 80)
      unless start_line.is_a?(Integer) && start_line.positive? && lines.is_a?(Integer) && (1..120).cover?(lines)
        raise AccessDenied, "Use a positive start_line and a line count from 1 to 120"
      end

      content = open_path(path) { |entry| read_text(entry) }.lines
      selected = start_line <= content.size ? content.slice(start_line - 1, lines) : []
      {
        path: path,
        lines: selected.map.with_index(start_line) { |line, number| numbered_line(line, number) },
        more: content.size >= start_line + lines
      }
    end

    def search(path, query)
      unless query.is_a?(String) && (1..200).cover?(query.length) && !query.include?("\n")
        raise AccessDenied, "Search needs a literal query from 1 to 200 characters on a single line"
      end

      open_path(path) {} # A missing search target should fail explicitly.
      matches = []
      files = 0
      remaining = MAX_SEARCH_ENTRIES
      candidates = [components(path).join("/")]
      truncated = false

      until candidates.empty?
        candidate = candidates.pop
        begin
          open_path(candidate.empty? ? "." : candidate) do |entry|
            if entry.stat.directory?
              names, limited, scanned = directory_names(entry, remaining)
              truncated ||= limited
              remaining -= scanned
              candidates.concat(names.reverse.map { |name| candidate.empty? ? name : "#{candidate}/#{name}" })
            else
              files += 1
              read_text(entry).each_line.with_index(1) do |line, number|
                next unless line.include?(query)

                matches << numbered_line(line, number).merge(path: candidate)
                break if matches.size == MAX_MATCHES
              end
            end
          end
        rescue AccessDenied
          # Entries may change during a search. Skip unreadable or non-text entries.
        end
        if files == MAX_SEARCH_FILES || matches.size == MAX_MATCHES
          truncated ||= !candidates.empty? || matches.size == MAX_MATCHES
          break
        end
      end

      { matches: matches, truncated: truncated }
    end

    def create_file(path, content)
      content = mutation_text(content)
      mutate do
        open_parent(path) do |parent, name|
          with_temporary_file(parent, content, mode: 0o666) do |temporary|
            rename_exclusive(parent, temporary, parent, name)
          end
        end
      end
      { path: path }
    end

    def edit_file(path, old_text, new_text)
      old_text = mutation_text(old_text)
      new_text = mutation_text(new_text)
      raise AccessDenied, "Text to replace must be non-empty" if old_text.empty?

      mutate do
        open_parent(path) do |parent, name|
          with_mutable_file(parent, name) do |entry, stat|
            content = read_text(entry)
            position = content.index(old_text)
            if !position || content.index(old_text, position + 1)
              raise AccessDenied, "Text to replace must occur exactly once"
            end

            content[position, old_text.length] = new_text
            content = mutation_text(content)
            ensure_writable(parent, name, stat)
            with_temporary_file(parent, content, mode: 0o600, preserve_mode: stat.mode & 0o777) do |temporary|
              ensure_same_file(parent, name, stat)
              filesystem_call(RENAME_AT, parent.fileno, temporary, parent.fileno, name)
            end
          end
        end
      end
      { path: path }
    end

    def create_directory(path)
      mutate do
        open_parent(path) do |parent, name|
          filesystem_call(MKDIR_AT, parent.fileno, name, 0o777)
        end
      end
      { path: path }
    end

    def move_file(source, destination)
      mutate do
        open_parent(source) do |source_parent, source_name|
          open_parent(destination) do |destination_parent, destination_name|
            with_mutable_file(source_parent, source_name) do |_entry, stat|
              ensure_same_file(source_parent, source_name, stat)
              rename_exclusive(source_parent, source_name, destination_parent, destination_name)
            end
          end
        end
      end
      { source: source, destination: destination }
    end

    def delete_file(path)
      mutate do
        open_parent(path) do |parent, name|
          with_mutable_file(parent, name) do |_entry, stat|
            ensure_same_file(parent, name, stat)
            filesystem_call(UNLINK_AT, parent.fileno, name, 0)
          end
        end
      end
      { path: path }
    end

    private

    def mutate(&block)
      @mutations.synchronize(&block)
    rescue Errno::EEXIST
      raise AccessDenied, "Destination already exists"
    rescue Errno::EXDEV
      raise AccessDenied, "Files cannot be moved across filesystems"
    rescue SystemCallError
      raise AccessDenied, "Filesystem change could not be completed"
    end

    def mutation_text(value)
      if value.is_a?(String) && value.bytesize <= MAX_READ_BYTES
        text = value.dup.force_encoding(Encoding::UTF_8)
        return text if text.valid_encoding? && !text.include?("\0")
      end

      raise AccessDenied, "Use UTF-8 text up to #{MAX_READ_BYTES} bytes"
    end

    def open_parent(path)
      parts = components(path)
      name = parts.pop
      raise AccessDenied, "Use a path below the workspace root" unless name

      open_path(parts.empty? ? "." : parts.join("/")) do |parent|
        raise AccessDenied, "Path parent is not a directory" unless parent.stat.directory?

        yield parent, name
      end
    end

    def with_mutable_file(parent, name)
      entry = open_entry(parent, name)
      stat = entry&.stat
      unless stat&.file? && stat.nlink == 1
        raise AccessDenied, "Path must refer to an accessible regular file"
      end

      yield entry, stat
    ensure
      entry&.close
    end

    def ensure_same_file(parent, name, expected)
      with_mutable_file(parent, name) { |_entry, stat| compare_file_stats(expected, stat) }
    end

    def ensure_writable(parent, name, expected)
      descriptor = filesystem_call(OPEN_AT, parent.fileno, name, File::WRONLY | File::NOFOLLOW | File::NONBLOCK)
      entry = IO.for_fd(descriptor, "wb")
      entry.close_on_exec = true
      compare_file_stats(expected, entry.stat)
    ensure
      entry&.close
    end

    def compare_file_stats(expected, actual)
      if [expected.dev, expected.ino, expected.ctime, expected.mtime, expected.size, expected.nlink] !=
          [actual.dev, actual.ino, actual.ctime, actual.mtime, actual.size, actual.nlink]
        raise AccessDenied, "File changed during the operation"
      end
    end

    def with_temporary_file(parent, content, mode:, preserve_mode: nil)
      name = ".workspace-write-#{SecureRandom.hex(16)}"
      flags = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW
      descriptor = filesystem_call(CREATE_AT, parent.fileno, name, flags, Fiddle::TYPE_INT, mode)
      file = File.for_fd(descriptor, "wb")
      file.close_on_exec = true
      file.write(content)
      file.chmod(preserve_mode) if preserve_mode
      file.flush
      file.fsync
      file.close
      yield name
      name = nil
    ensure
      file&.close unless file&.closed?
      UNLINK_AT.call(parent.fileno, name, 0) if descriptor && name
    end

    def rename_exclusive(source_parent, source, destination_parent, destination)
      raise AccessDenied, "Exclusive rename is unavailable on this platform" unless RENAME_EXCLUSIVE

      filesystem_call(RENAME_EXCLUSIVE_AT, source_parent.fileno, source, destination_parent.fileno,
        destination, RENAME_EXCLUSIVE.last)
    end

    def filesystem_call(function, *arguments)
      result = function.call(*arguments)
      raise SystemCallError.new(Fiddle.last_error) if result.negative?

      result
    end

    def components(path)
      unless path.is_a?(String) && !path.empty? && !path.start_with?("/") && !path.include?("\0")
        raise AccessDenied, "Use a relative path within the configured workspace"
      end

      parts = path.split("/").reject { |component| component.empty? || component == "." }
      if parts.size > MAX_PATH_DEPTH || parts.any? { |name| !visible_name?(name) }
        raise AccessDenied, "Path is unavailable in the workspace"
      end

      parts
    end

    def open_path(path, root: @root)
      current = root
      components(path).each do |name|
        next_handle = current.equal?(@root) ? active_project(name)&.dup : nil
        next_handle ||= open_entry(current, name)
        raise AccessDenied, "Path is unavailable in the workspace" unless next_handle

        current.close unless current.equal?(root)
        current = next_handle
      end
      yield current
    ensure
      current.close unless current.equal?(root)
    end

    def active_project(name)
      link, directory = @projects[name]
      directory if link && link_target(@root, name) == link
    end

    def link_target(directory, name)
      buffer = Fiddle::Pointer.malloc(MAX_LINK_BYTES, Fiddle::RUBY_FREE)
      length = READ_LINK_AT.call(directory.fileno, name, buffer, MAX_LINK_BYTES)
      buffer.to_s(length) if length >= 0
    end

    def open_project(root_path, link)
      return if link.bytesize == MAX_LINK_BYTES

      target = link.dup.force_encoding(Encoding.find("filesystem"))
      return unless target.valid_encoding?

      names = target.split("/").reject { |name| name.empty? || name == "." || name == ".." }
      return unless names.all? { |name| visible_name?(name) }

      canonical = File.realpath(target, root_path)
      parts = canonical.split("/").reject(&:empty?)
      return unless parts.all? { |name| visible_name?(name) }

      # Pin the resolved directory and open every component without following
      # symlinks so a replacement during startup cannot redirect the grant.
      directory = File.open("/", OPEN_FLAGS)
      parts.each do |name|
        entry = open_entry(directory, name)
        directory.close
        return unless entry

        directory = entry
      end
      stat = directory.stat
      return directory if stat.directory? && !@workspace_ancestors.include?([stat.dev, stat.ino])

      directory.close
      nil
    rescue SystemCallError
      directory&.close unless directory&.closed?
      nil
    end

    def ancestor_identities(handle)
      directory = handle.dup
      identities = []
      while directory
        stat = directory.stat
        identity = [stat.dev, stat.ino]
        break if identities.include?(identity)

        identities << identity
        entry = open_entry(directory, "..")
        directory.close
        directory = entry
      end
      identities
    ensure
      directory&.close unless directory&.closed?
    end

    def with_entry(directory, name)
      entry = open_entry(directory, name)
      yield entry if entry
    ensure
      entry&.close
    end

    # Resolve each single name relative to an already-open directory. NOFOLLOW
    # prevents a concurrent symlink replacement from redirecting the open.
    def open_entry(directory, name)
      return unless directory.stat.directory?

      descriptor = OPEN_AT.call(directory.fileno, name, OPEN_FLAGS)
      return if descriptor.negative?

      entry = IO.for_fd(descriptor, "rb")
      stat = entry.stat
      if (stat.directory? || (stat.file? && stat.nlink == 1)) && [stat.dev, stat.ino] != @state_identity
        entry.close_on_exec = true
        return entry
      end
      entry.close
      nil
    end

    def directory_names(handle, limit)
      raise AccessDenied, "Path is not a directory" unless handle.stat.directory?

      with_entry(handle, ".") do |cursor|
        cursor.autoclose = false
        stream = Dir.for_fd(cursor.fileno)
        begin
          names = stream.each_child.take(limit + 1)
          visible = names.first(limit).select { |name| visible_name?(name) }.sort
          [visible, names.size > limit, [names.size, limit].min]
        ensure
          stream.close
        end
      end
    end

    def visible_name?(name)
      return false unless name.valid_encoding? && !name.start_with?(".")

      lowercase = name.downcase
      !BLOCKED_NAMES.include?(lowercase) && !BLOCKED_EXTENSIONS.include?(File.extname(lowercase))
    end

    def read_text(file)
      stat = file.stat
      unless stat.file? && stat.nlink == 1 && stat.size <= MAX_READ_BYTES
        raise AccessDenied, "Only regular text files up to #{MAX_READ_BYTES} bytes can be read"
      end

      content = (file.read(MAX_READ_BYTES + 1) || +"").force_encoding(Encoding::UTF_8)
      unless content.bytesize <= MAX_READ_BYTES && content.valid_encoding? && !content.include?("\0")
        raise AccessDenied, "File is not bounded UTF-8 text"
      end

      content
    end

    def numbered_line(line, number)
      { number: number, text: line.chomp.slice(0, MAX_LINE_CHARS) }
    end
  end
end
