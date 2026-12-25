require "../spec_helper"
require "../../src/invidious/frontend/watch_page"

Spectator.describe Invidious::Frontend::WatchPage do
  def build_video(*, hls_manifest_url : String? = nil, post_live_dvr : Bool = false, video_type : String = "video")
    info = {
      "version"       => JSON::Any.new(Video::SCHEMA_VERSION.to_i64),
      "videoType"     => JSON::Any.new(video_type),
      "isPostLiveDvr" => JSON::Any.new(post_live_dvr),
    } of String => JSON::Any

    if hls_manifest_url
      streaming_data = {
        "hlsManifestUrl" => JSON::Any.new(hls_manifest_url),
      } of String => JSON::Any

      info["streamingData"] = JSON::Any.new(streaming_data)
    end

    Video.new({
      id:      "video123456",
      info:    info,
      updated: Time.utc,
    })
  end

  describe ".player_hls_manifest" do
    it "prefers HLS for live videos" do
      video = build_video(hls_manifest_url: "https://example.com/live.m3u8", video_type: "livestream")

      manifest = described_class.player_hls_manifest(video, [] of Hash(String, JSON::Any), "dash")

      expect(manifest).to eq("https://example.com/live.m3u8")
    end

    it "prefers HLS for post-live DVR videos when dash is requested" do
      video = build_video(hls_manifest_url: "https://example.com/dvr.m3u8", post_live_dvr: true)
      fmt_stream = [{"itag" => JSON::Any.new(18)}] of Hash(String, JSON::Any)

      manifest = described_class.player_hls_manifest(video, fmt_stream, "dash")

      expect(manifest).to eq("https://example.com/dvr.m3u8")
    end

    it "prefers HLS for post-live DVR videos without progressive streams" do
      video = build_video(hls_manifest_url: "https://example.com/dvr.m3u8", post_live_dvr: true)

      manifest = described_class.player_hls_manifest(video, [] of Hash(String, JSON::Any), "medium")

      expect(manifest).to eq("https://example.com/dvr.m3u8")
    end

    it "keeps regular videos on non-HLS sources" do
      video = build_video(hls_manifest_url: "https://example.com/vod.m3u8")
      fmt_stream = [{"itag" => JSON::Any.new(18)}] of Hash(String, JSON::Any)

      manifest = described_class.player_hls_manifest(video, fmt_stream, "medium")

      expect(manifest).to be_nil
    end
  end
end
