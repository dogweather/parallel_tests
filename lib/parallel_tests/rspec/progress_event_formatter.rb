# frozen_string_literal: true

require "json"
require "rspec/core/formatters"

module ParallelTests
  module RSpec
  end
end

# Child-side formatter. Writes one JSON object per line to the file given by
# PARALLEL_TESTS_PROGRESS_LOG and stays silent on stdout, so the parent can
# draw a single suite-wide progress view.
class ParallelTests::RSpec::ProgressEventFormatter
  LOG_ENV = "PARALLEL_TESTS_PROGRESS_LOG"

  RSpec::Core::Formatters.register(
    self,
    :start,
    :example_passed,
    :example_failed,
    :example_pending,
    :message,
    :seed,
    :dump_summary,
    :close
  )

  def initialize(_output)
    path = ENV[LOG_ENV]
    raise ArgumentError, "#{LOG_ENV} is not set; this formatter is started by parallel_rspec --progress" if path.to_s.empty?

    @io = File.open(path, "ab")
    @io.sync = true
    @seed = nil
  end

  def seed(notification)
    return unless notification.seed_used?

    @seed = notification.seed
    emit("type" => "seed", "seed" => @seed)
  end

  def start(notification)
    emit(
      "type" => "start",
      "count" => notification.count,
      "load_time" => notification.load_time
    )
  end

  def example_passed(_notification)
    emit("type" => "passed")
  end

  # `message` carries both filter announcements ("Run options: ...") and
  # diagnostics for errors that are not tied to an example (`before(:suite)`,
  # a file that fails to load). The announcements are the noise this mode
  # exists to hide; the diagnostics are the only copy of those exceptions.
  def message(notification)
    text = notification.message.to_s
    return if text.strip.empty?
    return if text.lstrip.start_with?("Run options:")

    emit(
      "type" => "message",
      "message" => text,
      "diagnostic" => diagnostic_message?(text)
    )
  end

  def example_failed(notification)
    example = notification.example
    emit(
      "type" => "failed",
      "description" => example.full_description,
      "location" => example.location_rerun_argument,
      "formatted" => notification.fully_formatted(1),
      "seed" => @seed
    )
  end

  def example_pending(notification)
    example = notification.example
    formatted = notification.respond_to?(:fully_formatted) ? notification.fully_formatted(1) : example.full_description
    emit(
      "type" => "pending",
      "description" => example.full_description,
      "location" => example.location_rerun_argument,
      "formatted" => formatted,
      "message" => example.execution_result.pending_message,
      "seed" => @seed
    )
  end

  def dump_summary(notification)
    emit(
      "type" => "summary",
      "errors_outside" => notification.errors_outside_of_examples_count,
      "duration" => notification.duration
    )
  end

  def close(_notification)
    emit("type" => "close")
  ensure
    @io.close unless @io.closed?
  end

  private

  def diagnostic_message?(text)
    text.include?("An error occurred") || text.include?("SyntaxError") || text.include?("Failure/Error")
  end

  def emit(payload)
    @io.puts(JSON.generate(sanitize(payload)))
  end

  def sanitize(obj)
    case obj
    when String
      copy = obj.dup
      copy.force_encoding(Encoding::UTF_8)
      copy.valid_encoding? ? copy : copy.scrub
    when Hash
      obj.transform_values { |value| sanitize(value) }
    when Array
      obj.map { |value| sanitize(value) }
    else
      obj
    end
  end
end
