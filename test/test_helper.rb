# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# Keep the app's log lines out of the test output.
ENV["LOG_FILE"] ||= File::NULL

require "minitest/autorun"
