require "../spec_helper"
require "../../src/invidious/routes/api/v1/videos"

Spectator.describe "SponsorBlock category requests" do
  it "requests all selected categories with an encoded JSON array" do
    url = Invidious::Routes::API::V1::Videos.sponsorblock_request_url("dQw4w9WgXcQ", ["intro", "outro", "filler"])
    expect(url.host).to eq("sponsor.ajay.app")
    expect(url.path).to eq("/api/skipSegments")
    expect(url.query_params["videoID"]).to eq("dQw4w9WgXcQ")
    expect(JSON.parse(url.query_params["categories"]).as_a.map(&.as_s)).to eq(["intro", "outro", "filler"])
  end
end

Spectator.describe "SponsorBlock segment cache" do
  it "ignores category order in the cache key" do
    videos = Invidious::Routes::API::V1::Videos
    expect(videos.sponsorblock_cache_key("dQw4w9WgXcQ", ["outro", "intro"])).to eq(videos.sponsorblock_cache_key("dQw4w9WgXcQ", ["intro", "outro"]))
    expect(videos.sponsorblock_cache_key("dQw4w9WgXcQ", ["intro"])).not_to eq(videos.sponsorblock_cache_key("dQw4w9WgXcQ", ["intro", "outro"]))
  end

  it "returns a stored body until it expires" do
    videos = Invidious::Routes::API::V1::Videos
    now = Time.utc(2026, 1, 1, 12, 0, 0)
    key = videos.sponsorblock_cache_key("cacheSpec001", ["sponsor"])

    expect(videos.sponsorblock_cache_get(key, now)).to be_nil
    expect(videos.sponsorblock_cache_put(key, "[1]", now)).to eq("[1]")
    expect(videos.sponsorblock_cache_get(key, now + 9.minutes)).to eq("[1]")
    expect(videos.sponsorblock_cache_get(key, now + 11.minutes)).to be_nil
  end

  it "stays bounded when many videos are cached" do
    videos = Invidious::Routes::API::V1::Videos
    now = Time.utc(2026, 1, 2, 12, 0, 0)
    600.times { |i| videos.sponsorblock_cache_put("bounded#{i}", "[]", now) }
    expect(videos.sponsorblock_cache_get("bounded599", now)).to eq("[]")
    expect(videos.sponsorblock_cache_get("bounded0", now)).to be_nil
  end
end
