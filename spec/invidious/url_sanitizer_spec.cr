require "spectator"
require "../../src/invidious/yt_backend/url_sanitizer"

Spectator.describe UrlSanitizer do
  it "keeps the handle and channel subpath, filtering unrelated query parameters" do
    url = UrlSanitizer.process("https://www.youtube.com/@example-channel/videos?lb=post&v=irrelevant")
    expect(url.request_target).to eq("/@example-channel/videos?lb=post")
  end

  it "rejects malformed handle segments" do
    expect(UrlSanitizer.process("https://youtube.com/@..").path).to eq("/")
    expect(UrlSanitizer.process("https://youtube.com/@foo%2fbar").path).to eq("/")
  end
end
