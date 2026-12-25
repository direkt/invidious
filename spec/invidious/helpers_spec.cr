require "../spec_helper"

Spectator.describe "Helper" do
  describe "#append_query_param" do
    it "adds query params to URLs without existing query" do
      result = Invidious::Helpers.append_query_param("/watch?v=3sGEMMcI8Co", "local", "true")
      parsed = URI.parse(result)

      expect(parsed.query_params["local"]).to eq("true")
      expect(parsed.query_params["v"]).to eq("3sGEMMcI8Co")
    end

    it "adds query param while preserving existing params" do
      result = Invidious::Helpers.append_query_param("/videoplayback?foo=bar&baz=1", "local", "true")
      parsed = URI.parse(result)

      expect(parsed.query_params["foo"]).to eq("bar")
      expect(parsed.query_params["baz"]).to eq("1")
      expect(parsed.query_params["local"]).to eq("true")
    end

    it "overwrites an existing query param value" do
      result = Invidious::Helpers.append_query_param("/videoplayback?local=false", "local", "true")
      parsed = URI.parse(result)

      expect(parsed.query_params["local"]).to eq("true")
      expect(parsed.query_params.size).to eq(1)
    end

    it "adds local param even for malformed host-style URLs" do
      url = "http://[::1"
      expect(Invidious::Helpers.append_query_param(url, "local", "true")).to eq("/?local=true")
    end
  end

  describe "#livestream_segment_request?" do
    it "detects live segments using sq query param" do
      query_params = HTTP::Params.parse("sq=1")

      expect(Invidious::Helpers.livestream_segment_request?("https://r3---c4s.googlevideo.com/videoplayback?v=3sGEMMcI8Co", query_params)).to be_true
    end

    it "detects live segments from file=seg.ts in query" do
      query_params = HTTP::Params.parse("file=seg.ts")

      expect(Invidious::Helpers.livestream_segment_request?("https://r3---c4s.googlevideo.com/videoplayback?v=3sGEMMcI8Co", query_params)).to be_true
    end

    it "detects live segments from file=seg.ts in the request target" do
      query_params = HTTP::Params.parse("v=3sGEMMcI8Co")

      expect(Invidious::Helpers.livestream_segment_request?("/videoplayback?file=seg.ts&v=3sGEMMcI8Co", query_params)).to be_true
    end

    it "detects live segments when a redirect target reveals file=seg.ts" do
      query_params = HTTP::Params.parse("v=3sGEMMcI8Co")

      expect(Invidious::Helpers.livestream_segment_request?("/videoplayback?file=seg.ts&v=3sGEMMcI8Co", query_params, false)).to be_true
    end

    it "preserves live-segment classification once it becomes true" do
      query_params = HTTP::Params.parse("v=3sGEMMcI8Co")

      expect(Invidious::Helpers.livestream_segment_request?("/videoplayback?file=audio.mp4&v=3sGEMMcI8Co", query_params, true)).to be_true
    end

    it "does not detect non-live video playback requests" do
      query_params = HTTP::Params.parse("file=audio.mp4")

      expect(Invidious::Helpers.livestream_segment_request?("/videoplayback?file=audio.mp4&v=3sGEMMcI8Co", query_params)).to be_false
    end
  end
end
