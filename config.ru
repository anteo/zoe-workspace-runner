# frozen_string_literal: true

require "dotenv/load"
require_relative "lib/workspace_runner"

root = File.realpath(ENV.fetch("WORKSPACE_RUNNER_ROOT"))
token = ENV.fetch("WORKSPACE_RUNNER_TOKEN")
api_key = ENV.fetch("DEEPSEEK_API_KEY")
raise ArgumentError, "Set DEEPSEEK_API_KEY" if api_key.strip.empty?

timeout = Integer(ENV.fetch("WORKSPACE_RUNNER_TIMEOUT", "165"), 10)
raise ArgumentError, "WORKSPACE_RUNNER_TIMEOUT must be positive" unless timeout.positive?

bind_addresses = ENV.fetch("WORKSPACE_RUNNER_BIND", "127.0.0.1")
allowed_hosts = [bind_addresses, ENV.fetch("WORKSPACE_RUNNER_ALLOWED_HOSTS", "")]
  .flat_map { |addresses| addresses.split(",") }.map(&:strip).reject(&:empty?).uniq
state_directory = ENV.fetch("WORKSPACE_RUNNER_STATE_DIR", File.join(__dir__, ".runner-state"))
store = WorkspaceRunner::TaskStore.new(state_directory, workspace_root: root)
workspace = WorkspaceRunner::Workspace.new(root, state_directory: store.directory)
agent = WorkspaceRunner::Agent.new(
  workspace: workspace,
  api_key: api_key,
  model: ENV.fetch("DEEPSEEK_MODEL", WorkspaceRunner::Agent::DEEPSEEK_DEFAULT_MODEL),
  api_url: ENV.fetch("DEEPSEEK_API_URL", WorkspaceRunner::Agent::DEEPSEEK_DEFAULT_URL)
)
service = WorkspaceRunner::TaskService.new(store: store, agent: agent, timeout: timeout)
run WorkspaceRunner::MCPApp.new(service: service, token: token, allowed_hosts: allowed_hosts)
