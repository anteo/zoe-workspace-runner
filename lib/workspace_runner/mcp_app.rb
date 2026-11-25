# frozen_string_literal: true

require "digest"
require "json"
require "mcp"
require "rack"

module WorkspaceRunner
  class MCPApp
    def initialize(service:, token:, allowed_hosts: [])
      unless /\A[A-Za-z0-9._~+\/-]+=*\z/.match?(token.to_s)
        raise ArgumentError, "Set WORKSPACE_RUNNER_TOKEN to a nonempty bearer token"
      end
      @token_digest = Digest::SHA256.digest(token)
      server = MCP::Server.new(name: "zoe-workspace-runner", version: "0.1.0")

      respond_tool = method(:respond)

      server.define_tool(
        name: "start_task",
        description: "Queue a task to inspect or modify files in the host workspace or run shell and local Git commands in the dialog's private project checkout. The checkout imports host files on first use and preserves changes across tasks in the dialog. Supply conversation_id to continue a dialog, or omit it to start one.",
        annotations: { read_only_hint: false, destructive_hint: true, open_world_hint: true },
        input_schema: {
          type: "object",
          properties: {
            task: { type: "string", minLength: 1, maxLength: TaskStore::MAX_TASK_BYTES },
            request_id: { type: "string", minLength: 1, maxLength: 128 },
            conversation_id: { type: "string", minLength: 36, maxLength: 36 }
          },
          required: ["task"],
          additionalProperties: false
        }
      ) do |task:, request_id: nil, conversation_id: nil, **|
        respond_tool.call { service.start(task: task, request_id: request_id, conversation_id: conversation_id) }
      end

      server.define_tool(
        name: "get_task",
        description: "Poll a workspace task and return events whose sequence is greater than after.",
        annotations: { read_only_hint: true, open_world_hint: false },
        input_schema: {
          type: "object",
          properties: {
            run_id: { type: "string" },
            after: { type: "integer", minimum: 0 }
          },
          required: ["run_id"],
          additionalProperties: false
        }
      ) do |run_id:, after: 0, **|
        respond_tool.call { service.get(run_id: run_id, after: after) }
      end

      @transport = MCP::Server::Transports::StreamableHTTPTransport.new(
        server,
        stateless: true,
        enable_json_response: true,
        allowed_hosts: allowed_hosts,
        max_request_bytes: 160_000
      )
    end

    def call(env)
      return [404, { "content-type" => "text/plain" }, ["Not found"]] unless env["PATH_INFO"] == "/mcp"

      unless authorized?(env["HTTP_AUTHORIZATION"])
        return [401, { "content-type" => "text/plain", "www-authenticate" => 'Bearer realm="workspace-runner"' }, ["Unauthorized"]]
      end

      @transport.call(env)
    end

    private

    def authorized?(header)
      token = header.to_s[/\ABearer ([A-Za-z0-9._~+\/-]+=*)\z/i, 1]
      token && Rack::Utils.secure_compare(@token_digest, Digest::SHA256.digest(token))
    end

    def respond
      snapshot = yield
      MCP::Tool::Response.new([{ type: "text", text: JSON.generate(snapshot) }], structured_content: snapshot)
    rescue TaskStore::InvalidTask => error
      MCP::Tool::Response.new([{ type: "text", text: error.message }], error: true)
    end
  end
end
