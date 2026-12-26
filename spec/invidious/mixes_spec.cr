require "../parsers_helper"
require "../config_helper"
require "../../src/invidious/jsonify/api_v1/common"
require "../../src/invidious/routes/api/v1/misc"
require "../../src/invidious/playlists/mixes"

private class MixFeed
  def client(&)
    yield self
  end

  def get(path, headers)
    contents = path.includes?("v=empty") ? "[]" : %([{"playlistPanelVideoRenderer":{"videoId":"unavailable"}}])
    body = <<-HTML
      <script>var ytInitialData = {"contents":{"twoColumnWatchNextResults":{"playlist":{"playlist":{"title":"Mix","contents":#{contents}}}}}};</script>
      HTML
    HTTP::Client::Response.new(200, body)
  end
end

YT_POOL = MixFeed.new

Spectator.describe "fetch_mix" do
  it "returns an empty mix without requesting another page when no videos are playable" do
    expect(fetch_mix("RDempty", "empty").videos).to be_empty
    expect(fetch_mix("RDunavailable", "unavailable").videos).to be_empty
  end
end

add_context_storage_type(Preferences)

Spectator.describe Invidious::Routes::API::V1::Misc do
  it "returns an empty mix for a continuation with no playable second video" do
    request = HTTP::Request.new("GET", "/api/v1/mixes/RDtest?continuation=empty")
    env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
    env.params.url["rdid"] = "RDtest"
    env.set("preferences", Preferences.from_json("{}"))
    result = JSON.parse(described_class.mixes(env))
    expect(env.response.status_code).to eq(200)
    expect(result["videos"].as_a).to be_empty
  end
end

module Invidious::Playlists::Playlists::YoutubeAPI
  def self.browse(id, *, params)
    label = id.ends_with?("podcast") ? "episodes" : "videos"
    JSON.parse(<<-JSON)
      {"sidebar":{"playlistSidebarRenderer":{"items":[{"playlistSidebarPrimaryInfoRenderer":{
        "stats":[{"simpleText":"1,234 #{label}"},{"runs":[{"text":"9,876 views"}]}]
      }}]}}}
      JSON
  end
end

Spectator.describe Invidious::Playlists::Playlists do
  it "keeps playlist and podcast item counts separate from views" do
    %w[PLvideos PLpodcast].each do |id|
      playlist = described_class.fetch_playlist(id)
      expect(playlist.video_count).to eq(1234)
      expect(playlist.views).to eq(9876)
    end
  end
end
