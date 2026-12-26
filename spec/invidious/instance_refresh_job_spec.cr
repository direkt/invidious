require "../parsers_helper"
require "http/client"
require "yaml"
require "../../src/invidious/jobs/base_job"
require "../../src/invidious/jobs/instance_refresh_job"

# The production constant lives in invidious.cr, which also boots the server.
CURRENT_VERSION = "2026.01.01"

class InstanceRefreshProbeComplete < Exception
end

# Replaces external I/O and wall-clock waits while exercising the real loop. This
# reopens the job because BaseJob does not support subclasses of a job.
class Invidious::Jobs::InstanceListRefreshJob
  property probe_failures = 0
  property probe_failure : Exception = Socket::Addrinfo::Error.new("temporary DNS failure")
  getter probe_attempts = 0
  getter probe_waits = [] of Time::Span
  getter probe_lists_at_wait = [] of Array(Tuple(String, String))

  private def refresh_instances
    @probe_attempts += 1
    raise @probe_failure if @probe_attempts <= @probe_failures
    INSTANCES["INSTANCES"] = [{"test", "fresh.example"}]
  end

  private def sleep(interval : Time::Span)
    @probe_waits << interval
    @probe_lists_at_wait << INSTANCES["INSTANCES"].dup
    raise InstanceRefreshProbeComplete.new if interval == 30.minutes
  end
end

Spectator.describe Invidious::Jobs::InstanceListRefreshJob do
  let(job) { Invidious::Jobs::InstanceListRefreshJob.new }
  let(instances) { Invidious::Jobs::InstanceListRefreshJob::INSTANCES }
  let(previous_instances) { instances["INSTANCES"].dup }

  before_each do
    previous_instances
    instances["INSTANCES"] = [{"test", "cached.example"}]
  end

  after_each { instances["INSTANCES"] = previous_instances }

  it "retries repeated DNS failures, preserves the cached list and resumes the normal interval" do
    job.probe_failures = 3

    expect { job.begin }.to raise_error(InstanceRefreshProbeComplete)
    expect(job.probe_attempts).to eq(4)
    expect(job.probe_waits).to eq([30.seconds, 30.seconds, 30.seconds, 30.minutes])
    expect(job.probe_lists_at_wait.first(3)).to eq(Array.new(3) { [{"test", "cached.example"}] })
    expect(job.probe_lists_at_wait.last).to eq([{"test", "fresh.example"}])
  end

  it "uses the normal interval immediately when the refresh succeeds" do
    expect { job.begin }.to raise_error(InstanceRefreshProbeComplete)
    expect(job.probe_attempts).to eq(1)
    expect(job.probe_waits).to eq([30.minutes])
  end

  it "does not swallow unrelated programming errors" do
    job.probe_failures = 1
    job.probe_failure = ArgumentError.new("unexpected invalid value")

    expect { job.begin }.to raise_error(ArgumentError, "unexpected invalid value")
    expect(job.probe_attempts).to eq(1)
    expect(job.probe_waits).to be_empty
  end
end

class Invidious::Jobs::InstanceListRefreshJob
  module HTTP
    class Client
      class_property body = ""
      class_property? closed = false
      setter connect_timeout : Time::Span = 0.seconds
      setter dns_timeout : Time::Span = 0.seconds

      def initialize(uri)
        Client.closed = false
      end

      def get(path)
        ::HTTP::Client::Response.new(200, Client.body)
      end

      def close
        Client.closed = true
      end
    end
  end

  def probe_fetch(body)
    HTTP::Client.body = body
    fetch_instances
  end
end

Spectator.describe Invidious::Jobs::InstanceListRefreshJob do
  it "rejects non-list payloads and can fetch the next list" do
    job = described_class.new
    expect(job.probe_fetch("{}")).to be_empty
    expect(job.probe_fetch(%(["next"])).first.as_s).to eq("next")
  end

  it "closes the HTTP client even if the response is not valid JSON" do
    expect(described_class.new.probe_fetch("{")).to be_empty
    expect(Invidious::Jobs::InstanceListRefreshJob::HTTP::Client.closed?).to be_true
  end
end
