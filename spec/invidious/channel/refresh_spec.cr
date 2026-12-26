require "../../parsers_helper"
require "../../config_helper"
require "../../../src/invidious/database/channels"

class RefreshNotifications
  getter events = [] of VideoNotification

  def send(event)
    events << event
  end
end

NOTIFICATION_CHANNEL = RefreshNotifications.new

# Keep the transport doubles local to the channel refresh code.
module Invidious::Channels::Channels
  class RefreshFeed
    def client(&)
      yield self
    end

    def get(path)
      feed = <<-XML
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/">
          <title>Example</title>
          <entry>
            <yt:videoId>id0</yt:videoId><yt:channelId>single</yt:channelId>
            <link rel="alternate" href="https://www.youtube.com/watch?v=id0"/>
            <media:group><media:community><media:statistics views="1"/></media:community></media:group>
            <title>First</title><author><name>Example</name></author>
            <published>2025-01-01T00:00:00Z</published><updated>2025-01-02T00:00:00Z</updated>
          </entry>
        </feed>
        XML
      feed = %(<feed xmlns="http://www.w3.org/2005/Atom"><title>Example</title></feed>) unless path.ends_with?("=single")
      HTTP::Client::Response.new(200, feed)
    end
  end

  YT_POOL = RefreshFeed.new

  module IV::Channel::Tabs
    class_property tokens = [] of String?

    def self.get_videos(channel, *, continuation : String? = nil)
      tokens << continuation
      return {[] of SearchVideo, "last"} if tokens.size == 1 && channel.id != "single"
      return {[] of SearchVideo, nil} if tokens.size > 2 # Bound a restart on the buggy path.

      video = SearchVideo.new({
        id: "id", title: "title", author: channel.author, ucid: channel.id,
        published: Time.unix(1), views: 0_i64, description_html: "", length_seconds: 30,
        premiere_timestamp: nil, author_verified: false, author_thumbnail: nil, badges: VideoBadges::None,
      })
      count = channel.id == "single" ? 16 : 25
      page = Array.new(count) do |i|
        video.id = "id#{i}"
        video
      end
      {page, nil}
    end

    def self.get_shorts(channel)
      {[] of SearchVideo, nil}
    end
  end

  module Invidious::Channels::About
    def self.get_about_info(ucid)
      raise "Unexpected fallback"
    end
  end

  module Invidious::Database::ChannelVideos
    def self.insert(video : ChannelVideo, with_premiere_timestamp : Bool = false)
      raise "Missing premiere timestamp would overwrite stored value" if with_premiere_timestamp && video.premiere_timestamp.nil?
      ::Invidious::Database::ChannelVideos::UpsertResult::Inserted
    end

    def self.mark_shorts(ucid : String, ids : Array(String))
      raise "Unexpected shorts" unless ids.empty?
    end
  end
end

Spectator.describe Invidious::Channels::Channels do
  before_each do
    Invidious::Channels::Channels::IV::Channel::Tabs.tokens.clear
    NOTIFICATION_CHANNEL.events.clear
  end

  it "does not queue messages for a disabled notification worker" do
    previous = CONFIG.jobs
    begin
      CONFIG.jobs = Invidious::Jobs::JobsConfig.from_yaml("notification: {enable: false}")
      Invidious::Channels::Channels.fetch_channel("channel", pull_all_videos: true)
      expect(NOTIFICATION_CHANNEL.events.size).to eq(0)
    ensure
      CONFIG.jobs = previous
    end
  end

  it "fills the rest of a single page without overwriting the RSS timestamp" do
    Invidious::Channels::Channels.fetch_channel("single", pull_all_videos: true)
    events = NOTIFICATION_CHANNEL.events
    expect(events.map(&.video_id)).to eq(Array.new(16) { |i| "id#{i}" })
    expect(events.first.published).to eq(Time.utc(2025, 1, 1))
    expect(Invidious::Channels::Channels::IV::Channel::Tabs.tokens).to eq([nil])
  end

  it "stops a full refresh after a full final page without a continuation" do
    tokens = Invidious::Channels::Channels::IV::Channel::Tabs.tokens
    Invidious::Channels::Channels.fetch_channel("channel", pull_all_videos: true)
    expect(tokens).to eq([nil, "last"])
    expect(NOTIFICATION_CHANNEL.events.size).to eq(25)
  end
end
