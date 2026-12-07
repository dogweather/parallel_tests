# frozen_string_literal: true

require "spec_helper"
require "json"
require "parallel_tests/rspec/progress_event_formatter"

describe ParallelTests::RSpec::ProgressEventFormatter do
  def repo_root
    File.expand_path("../../..", __dir__)
  end

  def run_rspec(example_code)
    Dir.mktmpdir do |dir|
      spec = File.join(dir, "example_spec.rb")
      log = File.join(dir, "progress.jsonl")
      File.write(spec, example_code)
      command = [
        "bundle", "exec", "rspec",
        "-r", File.join(repo_root, "lib/parallel_tests/rspec/progress_event_formatter"),
        "--format", "ParallelTests::RSpec::ProgressEventFormatter",
        spec
      ]
      output = IO.popen({ "PARALLEL_TESTS_PROGRESS_LOG" => log }, command, err: [:child, :out], &:read)
      events = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []
      [events, output, $?.exitstatus]
    end
  end

  it "emits one structured event per example plus the loaded example count" do
    events, output, status = run_rspec(<<~RUBY)
      RSpec.describe "suite" do
        it "passes" do
          expect(1).to eq(1)
        end

        it "waits" do
          pending "not yet"
          expect(1).to eq(2)
        end

        it "fails" do
          expect(1).to eq(2)
        end
      end
    RUBY

    types = events.map { |event| event.fetch("type") }
    expect(types).to include("start", "passed", "pending", "failed", "close")
    expect(types.count("passed")).to eq(1)
    expect(types.count("pending")).to eq(1)
    expect(types.count("failed")).to eq(1)

    start = events.find { |event| event["type"] == "start" }
    expect(start["count"]).to eq(3)

    failure = events.find { |event| event["type"] == "failed" }
    expect(failure["description"]).to eq("suite fails")
    expect(failure["location"]).to include("example_spec.rb")
    expect(failure["formatted"]).to include("Failure/Error")
    expect(failure["seed"]).to be_a(Integer)

    pending_event = events.find { |event| event["type"] == "pending" }
    expect(pending_event["message"]).to eq("not yet")

    # The formatter itself must not write the normal RSpec chatter.
    expect(output).not_to include("Run options:")
    expect(output).not_to include("Finished in")
    expect(status).to eq(1)
  end

  it "forwards errors that are not tied to an example" do
    events, _output, status = run_rspec(<<~RUBY)
      RSpec.configure do |config|
        config.before(:suite) { raise "suite blew up" }
      end

      RSpec.describe "boot" do
        it "works" do
          expect(1).to eq(1)
        end
      end
    RUBY

    message = events.find { |event| event["type"] == "message" && event["diagnostic"] }
    expect(message["message"]).to include("suite blew up")
    expect(message["message"]).to include("before(:suite)")
    expect(events).not_to include(include("message" => a_string_starting_with("Run options:")))

    summary = events.find { |event| event["type"] == "summary" }
    expect(summary["errors_outside"]).to eq(1)
    expect(events.map { |event| event["type"] }).to include("close")
    expect(status).not_to eq(0)
  end

  it "refuses to run without the progress log path" do
    expect do
      described_class.new(StringIO.new)
    end.to raise_error(ArgumentError, /PARALLEL_TESTS_PROGRESS_LOG/)
  end
end
