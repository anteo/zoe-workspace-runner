# frozen_string_literal: true

require "dotenv/load"

addresses = ENV.fetch("WORKSPACE_RUNNER_BIND", "127.0.0.1").split(",").map(&:strip).reject(&:empty?).uniq
raise ArgumentError, "Set WORKSPACE_RUNNER_BIND to at least one address" if addresses.empty?

port = Integer(ENV.fetch("WORKSPACE_RUNNER_PORT", "7331"), 10)
addresses.each { |address| bind "tcp://#{address}:#{port}" }
workers 0
threads 1, 5
