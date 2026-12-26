require "../spec_helper"
require "../../src/invidious/routes/api/manifest"

Spectator.describe Invidious::Routes::API::Manifest do
  describe ".hls_request_target" do
    it "removes proxy options anywhere in the query without reencoding signatures" do
      path = "/api/manifest/hls_playlist/id/test"
      expect(described_class.hls_request_target(path)).to eq(path)
      expect(described_class.hls_request_target("#{path}?local=true")).to eq(path)
      expect(described_class.hls_request_target("#{path}?sig=a%2fb+z&local=true&token=x%3Dy")).to eq("#{path}?sig=a%2fb+z&token=x%3Dy")
      expect(described_class.hls_request_target("#{path}?local=true&sig=x&local=false")).to eq("#{path}?sig=x")
    end
  end

  describe ".extend_live_dvr_playlist" do
    it "keeps each segment paired with one duration even without a date tag" do
      manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:1200\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:1200,\nhttps://example.test/videoplayback/sq/200/file/seg.ts\n"
      extended = described_class.extend_live_dvr_playlist(manifest)
      segments = extended.lines.select(&.starts_with?("https:"))
      durations = extended.lines.select(&.starts_with?("#EXTINF:"))

      expect(segments.size).to eq(3)
      expect(durations.size).to eq(3)
      expect(extended).to contain("#EXT-X-MEDIA-SEQUENCE:98\n")
      expect(segments.map { |url| url.match!(/\/sq\/(\d+)/)[1] }).to eq(["198", "199", "200"])
      expect(extended).not_to contain("#EXTINF:1200,\n#EXTINF:")
    end

    it "rewrites a terminal sequence number with or without a query" do
      ["", "?sig=a%2Fb"].each do |suffix|
        base = "https://example.test/videoplayback/sq/"
        manifest = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:1800,\n#{base}100#{suffix}\n"
        segments = described_class.extend_live_dvr_playlist(manifest).lines.select(&.starts_with?("https:"))
        expect(segments).to eq(["#{base}99#{suffix}", "#{base}100#{suffix}"])
      end
    end

    it "preserves the original timestamp and query-style segment URL" do
      manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:1800\n#EXT-X-MEDIA-SEQUENCE:100\n#EXT-X-PROGRAM-DATE-TIME:2026-10-04T00:00:00Z\n#EXTINF:1800,\nhttps://example.test/videoplayback?sq=100&sig=x\n"
      extended = described_class.extend_live_dvr_playlist(manifest)
      expect(extended).to contain("#EXTINF:1800.0,\nhttps://example.test/videoplayback?sq=99&sig=x\n#EXT-X-PROGRAM-DATE-TIME:")
      expect(extended).to contain("#EXT-X-MEDIA-SEQUENCE:99\n")
    end

    it "leaves encrypted and discontinuous playlists intact" do
      manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:1800\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:1800,\nhttps://example.test/videoplayback?sq=100\n"
      ["#EXT-X-KEY:METHOD=AES-128,URI=key\n", "#EXT-X-DISCONTINUITY\n"].each do |tag|
        original = tag + manifest
        expect(described_class.extend_live_dvr_playlist(original)).to eq(original)
      end
    end
  end
end
