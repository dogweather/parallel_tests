# frozen_string_literal: true

require "spec_helper"
require "parallel_tests/rspec/progress_display"

describe ParallelTests::RSpec::ProgressDisplay do
  def display(mode: :fuubar, processes: 2, tty: false, color: false, width: 80)
    times = [0.0]
    output = StringIO.new
    clock = -> { times[0] }
    view = described_class.new(
      mode: mode,
      processes: processes,
      output: output,
      tty: tty,
      color: color,
      clock: clock,
      started_at: 0.0,
      width: width
    )
    [view, output, times]
  end

  def event(type, extra = {})
    { "type" => type }.merge(extra)
  end

  it "keeps the total unknown until every process has reported, then sums example counts" do
    view, output, = display(tty: true)
    view.apply(event("start", "slot" => 0, "count" => 10, "load_time" => 0.2))
    view.apply(event("passed", "slot" => 0))

    expect(output.string).to include("(1/?)")
    expect(output.string).not_to include("(1/10)")

    output.truncate(0)
    output.rewind
    view.apply(event("start", "slot" => 1, "count" => 30, "load_time" => 0.5))

    expect(output.string).to include("2%")
    expect(output.string).to include("(1/40)")
  end

  it "turns the bar red after the first failure and prints that failure above it" do
    view, output, = display(tty: true, color: true)
    view.apply(event("start", "slot" => 0, "count" => 2, "load_time" => 0.1))
    view.apply(event("start", "slot" => 1, "count" => 2, "load_time" => 0.1))
    view.apply(event("passed", "slot" => 0))
    expect(output.string).to include("\e[32m")
    expect(output.string).not_to include("\e[31m")

    view.apply(
      event(
        "failed",
        "slot" => 1,
        "description" => "Widget breaks",
        "location" => "./spec/widget_spec.rb:4",
        "formatted" => "\n  1) Widget breaks\n     Failure/Error: expect(1).to eq(2)\n",
        "seed" => 42
      )
    )

    expect(output.string).to include("\e[31m")
    expect(output.string).to include("1) Widget breaks")
    expect(output.string).to include("(2/4, 1 failed)")
  end

  it "prints one dot stream and one summary when not a terminal" do
    view, output, times = display
    view.apply(event("seed", "slot" => 0, "seed" => 7))
    view.apply(event("seed", "slot" => 1, "seed" => 8))
    view.apply(event("start", "slot" => 0, "count" => 2, "load_time" => 0.25))
    view.apply(event("start", "slot" => 1, "count" => 1, "load_time" => 0.5))
    view.apply(event("passed", "slot" => 0))
    view.apply(
      event(
        "pending",
        "slot" => 0,
        "description" => "Widget waits",
        "formatted" => "\n  1) Widget waits\n     # not yet\n",
        "message" => "not yet"
      )
    )
    view.apply(
      event(
        "failed",
        "slot" => 1,
        "description" => "Widget breaks",
        "location" => "./spec/widget_spec.rb:4",
        "formatted" => "\n  1) Widget breaks\n     Failure/Error: boom\n",
        "seed" => 8
      )
    )
    times[0] = 12.5
    view.summary

    text = output.string
    expect(text).to include(".*F") # pass, pending, fail, in that order
    expect(text.scan('Finished in').size).to eq(1)
    expect(text).to include("Finished in 12.50 seconds (wall clock, slowest load 0.50 seconds)")
    expect(text).to include("Randomized with per-process seeds")
    expect(text).to include("3 examples, 1 failure, 1 pending")
    expect(text).to include("Pending:")
    expect(text).to include("Failures:")
    expect(text).to include("rspec ./spec/widget_spec.rb:4 --seed 8 # Widget breaks")
    expect(text.scan('Widget breaks').size).to be >= 2
  end

  it "shows an ETA from examples finished so far once the total is known" do
    view, output, times = display(tty: true, processes: 1)
    view.apply(event("start", "slot" => 0, "count" => 4, "load_time" => 0.1))
    times[0] = 10
    2.times { view.apply(event("passed", "slot" => 0)) }

    expect(output.string).to include("ETA: 00:10")
    expect(output.string).to include("(2/4)")
  end

  it "shell-escapes rerun locations that contain spaces" do
    view, output, = display(processes: 1)
    view.apply(event("start", "slot" => 0, "count" => 1, "load_time" => 0.1))
    view.apply(
      event(
        "failed",
        "slot" => 0,
        "description" => "breaks",
        "location" => "./spec/a b_spec.rb:2",
        "formatted" => "\n  1) breaks\n",
        "seed" => 3
      )
    )
    view.summary

    expect(output.string).to include("rspec ./spec/a\\ b_spec.rb:2 --seed 3 # breaks")
    expect(output.string).not_to include("rspec ./spec/a b_spec.rb:2")
  end

  it "prints diagnostics for errors outside examples and keeps them in the summary" do
    view, output, = display(processes: 1)
    view.apply(event("start", "slot" => 0, "count" => 1, "load_time" => 0.1))
    view.apply(
      event(
        "message",
        "slot" => 0,
        "diagnostic" => true,
        "message" => "An error occurred in a `before(:suite)` hook.\nFailure/Error: raise 'suite blew up'\n"
      )
    )
    view.apply(event("summary", "slot" => 0, "errors_outside" => 1))
    view.apply(event("close", "slot" => 0))
    view.summary

    expect(output.string).to include("suite blew up")
    expect(output.string).to include("1 error occurred outside of examples")
    expect(output.string).to include("Errors outside of examples:")
    expect(output.string.scan("suite blew up").size).to eq(2)
  end

  it "prints captured output for an outside error when no diagnostic message arrived" do
    view, output, = display(processes: 1)
    view.apply(event("summary", "slot" => 0, "errors_outside" => 1))
    view.apply(
      event(
        "stream_closed",
        "slot" => 0,
        "exit_status" => 1,
        "saw_close" => true,
        "output" => "suite blew up\n"
      )
    )
    view.summary

    expect(output.string).to include("Process 1 error output:")
    expect(output.string).to include("suite blew up")
    expect(output.string).to include("1 error occurred outside of examples")
  end

  it "prints a crash tail when a process exits before start" do
    view, output, = display(processes: 1)
    view.apply(
      event(
        "stream_closed",
        "slot" => 0,
        "exit_status" => 1,
        "output" => "syntax error, unexpected end-of-input\n"
      )
    )
    view.summary

    expect(output.string).to include("Process 1 exited 1")
    expect(output.string).to include("syntax error")
    expect(output.string).to include("0 examples, 0 failures")
  end

  it "draws one line per process in processes mode" do
    view, output, = display(mode: :processes, tty: true, processes: 2)
    view.apply(event("stream_opened", "slot" => 0))
    view.apply(event("stream_opened", "slot" => 1))
    view.apply(event("start", "slot" => 0, "count" => 10, "load_time" => 0.1))
    view.apply(event("passed", "slot" => 0))
    view.summary

    expect(output.string).to include("[ 1]")
    expect(output.string).to include("[ 2]")
    expect(output.string).to include("loading examples")
    expect(output.string).to include("Processes:")
    expect(output.string).to include("1: 1 example, 0 failures")
  end
end
