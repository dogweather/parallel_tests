# frozen_string_literal: true

require "io/console"
require "shellwords"

module ParallelTests
  module RSpec
    # Renders one suite-wide progress view from events emitted by child processes.
    #
    # On a terminal, `fuubar` redraws a single bar (green, yellow once something
    # is pending, red after the first failure) and prints each failure above it.
    # `processes` redraws one line per process instead. When stdout is not a
    # terminal, both modes print one progress-formatter stream (`.` / `F` / `*`)
    # so CI logs stay coherent. Either way there is one summary at the end.
    class ProgressDisplay
      GREEN = 32
      YELLOW = 33
      RED = 31
      DETAIL = 36

      def initialize(mode:, processes:, output:, tty:, color:, clock:, started_at:, width: nil)
        @mode = mode
        @processes = processes
        @output = output
        @tty = tty
        @color = color
        @clock = clock
        @started_at = started_at
        @width_override = width

        @counts = Hash.new(0)
        @passed_by_slot = Hash.new(0)
        @failed_by_slot = Hash.new(0)
        @pending_by_slot = Hash.new(0)
        @load_times = {}
        @seeds = {}
        @started_slots = {}
        @opened_slots = {}
        @dead_slots = {}
        @failures = []
        @pending = []
        @outside_errors = []
        @errors_outside = 0
        @completed = 0
        @column = 0
        @live_lines = 0
      end

      def apply(event)
        slot = event["slot"]
        case event["type"]
        when "stream_opened"
          @opened_slots[slot] = true
          refresh if @mode == :processes
        when "start"
          @opened_slots[slot] = true
          @started_slots[slot] = true
          @counts[slot] += event["count"].to_i
          @load_times[slot] = event["load_time"].to_f if event["load_time"]
          refresh
        when "seed"
          @seeds[slot] = event["seed"] if event["seed"]
        when "passed"
          @passed_by_slot[slot] += 1
          @completed += 1
          advance(:passed)
        when "failed"
          event["seed"] ||= @seeds[slot]
          @failures << event
          @failed_by_slot[slot] += 1
          @completed += 1
          # On a terminal, print the failure first and redraw the bar under it.
          # Refreshing before that flashes a full-width bar over the line the
          # failure is about to use.
          advance(:failed) unless @tty
          print_block(renumber(event["formatted"].to_s, @failures.size))
        when "pending"
          event["seed"] ||= @seeds[slot]
          @pending << event
          @pending_by_slot[slot] += 1
          @completed += 1
          advance(:pending)
        when "summary"
          @errors_outside += event["errors_outside"].to_i
        when "message"
          text = event["message"].to_s
          print_block(text)
          @outside_errors << text if event["diagnostic"]
        when "stream_closed"
          note_closed(event)
        end
      end

      def summary
        refresh if @tty
        if @tty && @mode == :fuubar
          @output.puts
        elsif !@tty && @column > 0
          @output.puts
          @column = 0
        end

        @output.puts
        @output.puts finished_line
        seed_line = randomized_line
        @output.puts seed_line if seed_line
        @output.puts colorize(totals_line, status_color)
        print_outside_errors
        print_pending_section
        print_failure_section
        print_rerun_section
        print_process_section if @mode == :processes
        @output.flush
      end

      private

      def note_closed(event)
        slot = event["slot"]
        @opened_slots[slot] = true
        @dead_slots[slot] = true unless @started_slots[slot]

        excerpt = event["output"].to_s
        return if excerpt.strip.empty?

        status = event["exit_status"].to_i
        header = if event["saw_close"]
          "Process #{display_slot(slot)} error output:"
        else
          "Process #{display_slot(slot)} exited #{status} without a complete report"
        end
        print_block("#{header}\n\n#{excerpt.rstrip}")
      end

      def advance(status)
        if @tty
          refresh
        else
          print_char(status)
        end
      end

      def print_char(status)
        char, code = {
          passed: [".", GREEN],
          failed: ["F", RED],
          pending: ["*", YELLOW]
        }.fetch(status)
        @output.print colorize(char, code)
        @column += 1
        if @column >= terminal_width
          @output.puts
          @column = 0
        end
        @output.flush
      end

      def print_block(text)
        return if text.nil? || text.strip.empty?

        if @tty && @mode == :processes && @live_lines > 0
          clear_process_block
        elsif @tty && @mode == :fuubar
          @output.print "\r\e[2K"
        elsif !@tty && @column > 0
          @output.puts
          @column = 0
        end
        @output.puts text
        @output.flush
        refresh if @tty
      end

      def refresh
        return unless @tty

        if @mode == :processes
          paint(process_lines)
        else
          @output.print "\r\e[2K#{colorize(bar_line, status_color)}"
          @output.flush
        end
      end

      def paint(lines)
        @output.print "\e[#{@live_lines}A" if @live_lines > 0
        lines.each { |line| @output.print "\e[2K#{colorize(line, status_color)}\n" }
        extra = @live_lines - lines.size
        if extra > 0
          extra.times { @output.print "\e[2K\n" }
          @output.print "\e[#{extra}A"
        end
        @live_lines = lines.size
        @output.flush
      end

      def clear_process_block
        return unless @live_lines > 0

        @output.print "\e[#{@live_lines}A"
        @live_lines.times { @output.print "\e[2K\n" }
        @output.print "\e[#{@live_lines}A"
        @live_lines = 0
      end

      def bar_line
        suffix = " #{percent_text} #{counts_text} #{timing_text}"
        prefix = "Progress: "
        inner = terminal_width - prefix.length - suffix.length - 2
        return fit("Progress:#{suffix}") if inner < 4

        filled = if !loaded? || total == 0
          0
        else
          ((@completed * inner) / total).clamp(0, inner)
        end
        bar = ("█" * filled) + ("░" * (inner - filled))
        "#{prefix}|#{bar}|#{suffix}".rstrip
      end

      def process_lines
        slots = (@opened_slots.keys | @started_slots.keys | @dead_slots.keys).uniq.sort
        return ["Progress: no processes"] if slots.empty?

        slots.map { |slot| process_line(slot) }
      end

      def process_line(slot)
        label = "[#{display_slot(slot).to_s.rjust(2)}]"
        done = @passed_by_slot[slot] + @failed_by_slot[slot] + @pending_by_slot[slot]
        unless @started_slots[slot]
          return "#{label} loading examples…" if @dead_slots[slot].nil? || !@dead_slots[slot]

          return "#{label} exited before loading examples"
        end

        slot_total = @counts[slot]
        suffix = " #{done}/#{slot_total}"
        suffix += "  #{@failed_by_slot[slot]} failed" if @failed_by_slot[slot] > 0
        suffix += "  #{@pending_by_slot[slot]} pending" if @pending_by_slot[slot] > 0
        inner = terminal_width - label.length - suffix.length - 3
        return fit("#{label}#{suffix}") if inner < 4

        filled = slot_total == 0 ? 0 : ((done * inner) / slot_total).clamp(0, inner)
        bar = ("█" * filled) + ("░" * (inner - filled))
        "#{label} |#{bar}|#{suffix}"
      end

      def percent_text
        return " ?%" unless loaded?
        return "  0%" if total == 0

        "#{[(@completed * 100) / total, 100].min.to_s.rjust(3)}%"
      end

      def counts_text
        failed = @failures.size
        pending = @pending.size
        extra = +""
        extra << ", #{failed} failed" if failed > 0
        extra << ", #{pending} pending" if pending > 0
        if loaded?
          "(#{@completed}/#{total}#{extra})"
        else
          "(#{@completed}/?#{extra})"
        end
      end

      def timing_text
        text = "Time: #{format_clock(elapsed)}"
        eta = eta_seconds
        text << ",  ETA: #{format_clock(eta)}" if eta
        text
      end

      def eta_seconds
        return nil unless loaded?
        return 0 if @completed >= total
        return nil if @completed == 0

        elapsed = self.elapsed
        return nil if elapsed <= 0

        ((total - @completed) * elapsed) / @completed
      end

      def elapsed
        [@clock.call - @started_at, 0].max
      end

      def loaded?
        return true if @processes == 0

        settled = (@started_slots.keys | @dead_slots.keys).uniq.size
        settled >= @processes
      end

      def total
        @counts.values.sum
      end

      def finished_line
        load = @load_times.values.max
        load_text = load ? ", slowest load #{format('%.2f', load)} seconds" : ""
        "Finished in #{format('%.2f', elapsed)} seconds (wall clock#{load_text})"
      end

      def randomized_line
        seeds = @seeds.values.compact.uniq
        return if seeds.empty?
        return "Randomized with seed #{seeds.first}" if seeds.size == 1

        "Randomized with per-process seeds (rerun commands include the seed)"
      end

      def totals_line
        text = "#{pluralize(@completed, 'example')}, #{pluralize(@failures.size, 'failure')}"
        text += ", #{@pending.size} pending" if @pending.any?
        if @errors_outside > 0
          text += ", #{pluralize(@errors_outside, 'error')} occurred outside of examples"
        end
        not_run = loaded? ? total - @completed : 0
        text += ", #{pluralize(not_run, 'example')} not run" if not_run > 0
        text
      end

      def print_outside_errors
        return if @outside_errors.empty?

        @output.puts
        @output.puts "Errors outside of examples:"
        @outside_errors.each { |text| @output.puts text }
      end

      def print_pending_section
        return if @pending.empty?

        @output.puts
        @output.puts "Pending: (Failures listed here are expected and do not affect your suite's status)"
        @pending.each_with_index do |event, index|
          formatted = event["formatted"].to_s
          formatted = "#{event['description']}\n     # #{event['message']}" if formatted.strip.empty?
          @output.puts renumber(formatted, index + 1)
        end
      end

      def print_failure_section
        return if @failures.empty?

        @output.puts
        @output.puts "Failures:"
        @failures.each_with_index do |event, index|
          @output.puts renumber(event["formatted"].to_s, index + 1)
        end
      end

      def print_rerun_section
        return if @failures.empty?

        @output.puts
        @output.puts "Failed examples:"
        @output.puts
        @failures.each do |event|
          command = "rspec #{Shellwords.escape(event['location'].to_s)}"
          command << " --seed #{event['seed']}" if event["seed"]
          line = "#{colorize(command, RED)} #{colorize("# #{event['description']}", DETAIL)}"
          @output.puts line
        end
      end

      def print_process_section
        slots = (@started_slots.keys | @dead_slots.keys).uniq.sort
        return if slots.empty?

        @output.puts
        @output.puts "Processes:"
        slots.each do |slot|
          examples = @passed_by_slot[slot] + @failed_by_slot[slot] + @pending_by_slot[slot]
          text = "  #{display_slot(slot)}: #{pluralize(examples, 'example')}, #{pluralize(@failed_by_slot[slot], 'failure')}"
          text += ", #{@pending_by_slot[slot]} pending" if @pending_by_slot[slot] > 0
          @output.puts text
        end
      end

      def display_slot(slot)
        slot.to_i + 1
      end

      def renumber(text, number)
        text.sub(/(\n|\A)((?:\e\[[\d;]*m)*)( *)1\)/, "\\1\\2\\3#{number})")
      end

      def pluralize(count, word)
        "#{count} #{word}#{'s' unless count == 1}"
      end

      def status_color
        if @failures.any? || @errors_outside > 0
          RED
        elsif @pending.any?
          YELLOW
        else
          GREEN
        end
      end

      def colorize(text, code)
        return text unless @color

        "\e[#{code}m#{text}\e[0m"
      end

      def format_clock(seconds)
        seconds = 0 if seconds < 0
        whole = seconds.round
        hours, rem = whole.divmod(3600)
        minutes, secs = rem.divmod(60)
        clock = "#{minutes.to_s.rjust(2, '0')}:#{secs.to_s.rjust(2, '0')}"
        hours > 0 ? "#{hours}:#{clock}" : clock
      end

      def fit(line)
        line.length > terminal_width ? line[0, terminal_width] : line
      end

      def terminal_width
        return @width_override if @width_override

        if @output.respond_to?(:winsize)
          width = @output.winsize[1]
          return width if width.to_i > 0
        end
        IO.console&.winsize&.last || 80
      rescue StandardError
        80
      end
    end
  end
end
