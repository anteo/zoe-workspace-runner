# frozen_string_literal: true

require "dotenv/load"

bind "tcp://#{ENV.fetch('WORKSPACE_RUNNER_BIND', '127.0.0.1')}:#{Integer(ENV.fetch('WORKSPACE_RUNNER_PORT', '7331'), 10)}"
workers 0
threads 1, 5
