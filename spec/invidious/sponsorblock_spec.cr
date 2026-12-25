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
