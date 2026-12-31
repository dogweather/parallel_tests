# frozen_string_literal: true

require "json"
require "tempfile"
require "parallel_tests/rspec/progress_display"

module ParallelTests
  module RSpec
    # Tails one JSON-lines log per child process and hands events to ProgressDisplay.
    #
    # A file (rather than an inherited socket) is the channel so the same code
    # works on Windows, where extra file descriptors are not passed to children.
    # The log is created by the parent before the child starts, and the child
    # only appends. Example totals stay unknown until every process has either
    # reported its `start` count or exited.
    class ProgressReporter
      LOG_ENV = "PARALLEL_TESTS_PROGRESS_LOG"

      def self.start(mode:, processes:, output: $stdout, tty: nil, color: nil, clock: nil, width: nil)
        reporter = new(
          mode: mode,
          processes: processes,
          output: output,
          tty: tty,
          color: color,
          clock: clock,
          width: width
        )
        reporter.start
        reporter
      end

      def initialize(mode:, processes:, output:, tty:, color:, clock:, width:)
        @output = output
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @queue = Queue.new
        @streams = []
        @mutex = Mutex.new
        @started_at = @clock.call
        resolved_tty = tty.nil? ? output.respond_to?(:tty?) && output.tty? : tty
        resolved_color = color.nil? ? resolved_tty : color
        @display = ProgressDisplay.new(
          mode: mode,
          processes: processes,
          output: output,
          tty: resolved_tty,
          color: resolved_color,
          clock: @clock,
          started_at: @started_at,
          width: width
        )
        @renderer = nil
        @error = nil
        @finished = false
      end

      def start
        @renderer = Thread.new do
          render_loop
        end
        self
      end

      def open_stream(slot)
        stream = Stream.new(slot: slot, queue: @queue)
        @mutex.synchronize { @streams << stream }
        stream
      end

      def finish
        return if @finished

        @finished = true
        @mutex.synchronize { @streams.dup }.each(&:join_reader)
        @queue << { "type" => "suite_done" }
        @renderer&.join
        raise @error if @error
      end

      private

      def render_loop
        loop do
          event = @queue.pop
          break if event["type"] == "suite_done"

          @display.apply(event)
        end
        @display.summary
      rescue StandardError => e
        @error = e
        @output.puts
        @output.puts "progress reporter failed: #{e.class}: #{e.message}"
      end

      class Stream
        attr_reader :path, :seed

        def initialize(slot:, queue:)
          @slot = slot
          @queue = queue
          @seed = nil
          @saw_close = false
          @saw_message = false
          @errors_outside = 0
          @done = false
          @joined = false
          file = Tempfile.create(["parallel-tests-progress-", ".jsonl"])
          @path = file.path
          file.close
          @queue << { "type" => "stream_opened", "slot" => @slot }
          @thread = Thread.new { read_loop }
        end

        def finish(exit_status:, output:)
          @done = true
          join_reader
        ensure
          begin
            publish_closed(exit_status, output)
          ensure
            File.unlink(@path) if @path && File.exist?(@path)
          end
        end

        def publish_closed(exit_status, output)
          return if @closed_event_sent

          @closed_event_sent = true
          @queue << {
            "type" => "stream_closed",
            "slot" => @slot,
            "exit_status" => exit_status,
            "saw_close" => @saw_close,
            "output" => crash_excerpt(exit_status, output)
          }
        end

        def join_reader
          return if @joined

          @done = true
          @thread.join
          @joined = true
        end

        private

        def crash_excerpt(exit_status, output)
          return if exit_status.nil? || exit_status == 0 || exit_status >= 128
          return if output.nil? || output.strip.empty?
          # A normal close means the formatter finished. Still keep captured
          # output when RSpec counted an error outside examples and no
          # diagnostic message was forwarded for it.
          return if @saw_close && (@errors_outside == 0 || @saw_message)

          lines = output.lines
          tail = lines.last(40)
          omitted = lines.size - tail.size
          text = tail.join
          text = "(#{omitted} lines omitted)\n#{text}" if omitted > 0
          text
        end

        def read_loop
          buffer = +""
          File.open(@path, "rb") do |io|
            loop do
              chunk = io.read
              if chunk && !chunk.empty?
                buffer << chunk
                extract_lines(buffer)
              elsif @done
                break
              else
                sleep 0.02
              end
            end
            rest = io.read
            if rest && !rest.empty?
              buffer << rest
              extract_lines(buffer)
            end
          end
          extract_lines(buffer << "\n") unless buffer.empty?
        rescue StandardError => e
          @queue << {
            "type" => "message",
            "slot" => @slot,
            "message" => "progress log reader failed: #{e.class}: #{e.message}"
          }
        end

        def extract_lines(buffer)
          while (line = buffer.slice!(/\A.*\n/))
            line = line.strip
            next if line.empty?

            begin
              event = JSON.parse(line)
            rescue JSON::ParserError
              @queue << {
                "type" => "message",
                "slot" => @slot,
                "message" => "malformed progress event: #{line[0, 200]}"
              }
              next
            end
            @saw_close = true if event["type"] == "close"
            @saw_message = true if event["type"] == "message" && event["diagnostic"]
            @errors_outside += event["errors_outside"].to_i if event["type"] == "summary"
            @seed = event["seed"] if event["type"] == "seed" && event["seed"]
            event["slot"] = @slot
            @queue << event
          end
        end
      end
    end
  end
end
