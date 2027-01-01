require "../../spec_helper"

# Track the actual lookup fibers, including ones whose lookup raises.
module Invidious::Channels::Channels
  class_property batch_workers = [] of Fiber

  def self.get_channel(id : String)
    batch_workers << Fiber.current
    Fiber.yield
    raise "Unavailable" if id == "missing"
    id
  end
end

Spectator.describe "Channel batch imports" do
  it "finishes every lookup fiber after returning successful IDs" do
    workers = Invidious::Channels::Channels.batch_workers
    workers.clear
    ids = Array.new(12) { |i| "channel-#{i}" }
    expect(get_batch_channels(ids + ["missing"]).sort).to eq(ids.sort)
    Fiber.yield
    expect(workers.size).to eq(13)
    expect(workers.count(&.dead?)).to eq(workers.size)
  end
end
