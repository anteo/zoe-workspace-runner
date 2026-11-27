# Zoe Workspace Runner

Run this Ruby service on the machine that holds the files you want Zoe to work with. The runner accepts tasks over MCP, uses ActiveHarness and a DeepSeek model to inspect and modify the workspace, and returns an answer with workspace-relative references. Zoe can poll for progress while the model works.

## Run locally

Requires Ruby 4.0.4, Bundler 4, and macOS or Linux. The filesystem tools use POSIX file descriptors.

```sh
bundle install
cp .env.example .env
openssl rand -hex 32
```

In `.env`, set `WORKSPACE_RUNNER_ROOT` to the directory the assistant may access, `WORKSPACE_RUNNER_TOKEN` to the generated value, and `DEEPSEEK_API_KEY` to the local provider credential. Environment variables also work.

```sh
bin/server
```

The MCP endpoint is `http://127.0.0.1:7331/mcp` by default. Each request authenticates with the `Authorization: Bearer <token>` header.

| Variable | Default |
| --- | --- |
| `DEEPSEEK_MODEL` | `deepseek-v4-flash` |
| `DEEPSEEK_API_URL` | `https://api.deepseek.com/chat/completions` |
| `WORKSPACE_RUNNER_BIND` | `127.0.0.1`. Separate multiple bind addresses with commas. |
| `WORKSPACE_RUNNER_PORT` | `7331` |
| `WORKSPACE_RUNNER_ALLOWED_HOSTS` | Loopback names and the configured bind hosts |
| `WORKSPACE_RUNNER_STATE_DIR` | `.runner-state` in this repository |
| `WORKSPACE_RUNNER_TIMEOUT` | 165 seconds of active work per task |
| `WORKSPACE_RUNNER_TERMINAL_IMAGE` | `ruby:4.0.4-bookworm` |
| `WORKSPACE_RUNNER_DIRECT_PROJECTS` | Empty. List project names separated by commas to give their terminals direct access. |
| `WORKSPACE_RUNNER_READ_ONLY_PROJECTS` | Empty. List project names separated by commas to mount their original directories read-only in terminals. Takes precedence over direct access. |

## Run at login on macOS

Copy [the example LaunchAgent](config/launchd/com.anteo.zoe-workspace-runner.plist) to `~/Library/LaunchAgents/com.anteo.zoe-workspace-runner.plist`. Replace the placeholders with absolute paths to the runner, an existing logs directory, and the RVM environment file for the installed Ruby and gemset. With another Ruby manager, update `ProgramArguments` to run `bin/server` with its Ruby available. The service loads credentials from the runner's `.env`.

To listen on both loopback and the local network, set `WORKSPACE_RUNNER_BIND` in the plist to a list such as `127.0.0.1,192.168.1.46`. Use the Mac's reserved LAN address. Stop any manually started runner before loading the LaunchAgent.

```sh
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.anteo.zoe-workspace-runner.plist
```

Use these commands when you need to restart or unload the service.

```sh
launchctl kickstart -k "gui/$(id -u)/com.anteo.zoe-workspace-runner"
launchctl bootout "gui/$(id -u)/com.anteo.zoe-workspace-runner"
```

## Connect Zoe

In Zoe, open **Settings → MCP Servers → Workspace Runner**, enter the MCP endpoint, and enable the connector. Configure the same token in the Zoe web and worker environments with `WORKSPACE_RUNNER_TOKEN`, or set the connector's `Authorization` header in its configuration.

When Zoe's worker can reach the Mac directly on a trusted local network, use the Mac's LAN address in the MCP URL. For other networks, route the connection over an SSH tunnel or an HTTPS reverse proxy. If the proxy forwards its public hostname, add that hostname to `WORKSPACE_RUNNER_ALLOWED_HOSTS`. Separate multiple hostnames with commas.

## MCP tools

- `start_task` accepts `task` and optional `request_id` and `conversation_id`. Omit the conversation ID to open a new dialog or use an existing ID to continue it. Every new task gets its own run ID. A dialog accepts one queued or running task at a time.
- `get_task` accepts `run_id` and an optional integer `after` cursor, which defaults to zero. Use the conversation ID it returns for follow-up tasks.

Reusing a request ID with the same task and same conversation argument returns the existing run. Reusing it with different task text or a different conversation argument returns a tool error.

A task can contain up to 128 KiB of UTF-8 text. For exact file contents, give the agent each document separately and let it use the file tools.

Both tools return `runner_id`, `conversation_id`, `run_id`, `status`, `events`, `last_sequence`, and `history_truncated` in `structuredContent`. The same snapshot is available as JSON text. Events are ordered by `sequence` and include `type`, `message`, `at`, and optional `details`. Pass the last seen sequence as `after` to fetch incremental events. Terminal snapshots always include `result` for `completed` or `error` for `failed`, even after the last event has been consumed.

Tool call events include the tool name, call ID, and a bounded preview of the arguments. Result events use the same call ID and report success. For shell commands, result events also report the exit code and whether the command timed out. Zoe uses these events to show commands and paths as the agent works.

## Workspace and history

The model can list directories, read numbered lines, search for literal text, create and edit UTF-8 files, create directories, and move, rename, or delete files. File creation and moves require an unused destination path. Edits replace a single exact text match. To share a project outside the configured root, create a visible symbolic link to its directory directly under the root. The runner registers these links at startup and lists them with a trailing `/`. Use the link name in workspace-relative paths. Restart the runner to add or retarget a project link. Removing a link revokes access through that name.

Directory listings include only available entries. The runner omits nested links, links to files, and links pointing back to the workspace root or its ancestors. The tools exclude hard-linked files, hidden paths, common credential names, and the runner's history directory. File size, output, and search traversal are bounded. Workspace excerpts inspected by the model are sent to DeepSeek. Completed file operations take effect immediately and persist if a later step fails.

The runner stores conversations and each run's task, events, result, and local model dialogue as private JSON. Follow-ups replay up to eight recent completed turns within 512 KiB, including their original tool calls and observations. If the latest turn alone exceeds the budget, the next task replays its request and final answer with a note that tool calls and observations were omitted. An unusually large request or answer is shortened to a 128 KiB excerpt. The run reports `history_truncated` when any history is shortened or omitted. Full turns remain in local history.

Queued tasks resume after restart. An interrupted running task is marked failed and retains its saved history. Failed runs are omitted from follow-up model context.

The state directory belongs to one workspace installation. Keep it private to the runner account. Its stable runner identity survives restarts and bearer token rotation. On the first launch with an existing state directory, the runner gives each earlier run its own conversation ID. Polling an earlier run still works with its original run ID and returns the new conversation ID.

## Project terminal

To ask for recent commits from the original workstation repository, use the `git_history` tool through Zoe. It returns commit hashes, author dates and subjects from the project's current `HEAD`. Use `next_offset` to read an earlier page. The workstation needs Git and the shared project must contain its own `.git` directory. Git metadata used by the tool stays on the workstation. The returned commit fields can be sent to the model provider.

Start a local Docker daemon on the workstation and install the terminal image once:

```sh
docker pull ruby:4.0.4-bookworm
```

By default, the first terminal command for a project in an agent dialog imports the project's visible files and creates an initial Git commit. Each subsequent command in that dialog mounts the same private working tree in a fresh, network-isolated container. Files, Git branches, staged changes and commits survive new tasks and runner restarts. Each command starts a new shell in the project root. A different dialog has its own working tree.

Set `WORKSPACE_RUNNER_DIRECT_PROJECTS=zoe-ai` in the runner's `.env` and restart the service to use the original `zoe-ai` directory and Git repository for terminal commands. Both file tools and shell commands then save changes to the workstation project. The container still runs with networking disabled. It mounts only the selected project, with common credential paths such as `.env`, `.kamal` and `config/master.key` covered by empty read-only mounts. Rails projects also mask top-level `storage`. Other files in that directory, including most hidden files and Git history, are accessible. Enable direct access for projects whose contents may be sent to the model. Any earlier dialog checkout remains on disk.

For large data directories, set `WORKSPACE_RUNNER_READ_ONLY_PROJECTS=dayflow` and restart the runner. A command with `project: dayflow` uses the original directory at `/project` without creating a snapshot. SQLite files can be opened with `mode=ro`. This setting applies to terminal commands. The host file tools follow the workspace's file access rules.

Working trees are stored under `terminals/` in `WORKSPACE_RUNNER_STATE_DIR`. Keep that directory with the conversation history when backing up the runner. The initial import size limit applies when creating the working tree. Later changes consume disk space on the workstation.

Ask Zoe to create a branch, edit a file and commit it in the project terminal. Later, ask her to continue in the same agent dialog and show `git log -1` or `git status`. Terminal commits belong to the dialog's repository. The file tools still read and write the workstation project directly. To bring a later workstation change into the existing terminal, pass the project-relative paths in `host_files` on `run_command`. For example, with `host_files: ["lib/example.rb"]`, the command can compare `lib/example.rb` with `/host-files/lib/example.rb` or copy the supplied file into its working tree.

For project-specific tests, set `WORKSPACE_RUNNER_TERMINAL_IMAGE` to a locally installed image with the required dependencies, including `/bin/sh`, `git` and `timeout`. The shell accepts scripts up to 256 KiB. It runs as an unprivileged user with a 100-second limit, 1 GiB of memory and 128 KiB of output per stream. Project snapshots allow up to 20,000 entries and 128 MiB of file contents. Snapshot export skips hidden and protected paths, nested links, `node_modules`, and top-level `tmp` and `log` directories. In Rails projects it also skips top-level `storage`, which usually contains uploads and local databases.

## Tests

```sh
bundle exec ruby -Itest -e 'Dir["test/*_test.rb"].sort.each { |file| require_relative file }'
```

The tests use a local scripted model endpoint to exercise a real ActiveHarness tool loop and the official MCP server without an API credential.
