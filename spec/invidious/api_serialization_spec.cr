require "../config_helper"
require "../parsers_helper"
require "../../src/invidious/database/recommendations"
require "../../src/invidious/http_server/utils"
require "../../src/invidious/jsonify/api_v1/video_json"

struct Video
  alias IV = Invidious
end

Spectator.describe Invidious::JSONify::APIv1 do
  it "renders search entries with either JSON overload and preserves thumbnail dimensions" do
    thumbnail = "https://example.test/avatar=s88-c"
    common = {title: "Example", id: "id", author: "Author", ucid: "UCid", author_verified: false, author_thumbnail: thumbnail, description_html: ""}
    channel = SearchChannel.new(common.merge(video_count: 1, subscriber_count: 1, channel_handle: nil, auto_generated: false))
    search = SearchVideo.new(common.merge(published: Time.utc - 2.days, views: 1_i64, length_seconds: 10, badges: VideoBadges::None, premiere_timestamp: nil))
    playlist = SearchPlaylist.new(common.merge(video_count: 0, videos: [] of SearchPlaylistVideo, thumbnail: nil))
    category = Category.new(common.merge(contents: [channel, search, playlist] of SearchItem, url: nil, badges: nil))
    [channel, search, playlist, category].each do |entry|
      localized = JSON.build { |json| entry.to_json("en-US", json) }
      expected = JSON.parse(entry.to_json("en-US", nil))
      expect(JSON.parse(localized)).to eq(expected)
      expect(JSON.parse(entry.to_json)).to eq(expected)
      expect(JSON.parse(entry.to_json(nil, nil))).to eq(expected)
    end
    expect(JSON.parse(search.to_json)["viewCountText"].as_s).to eq("1 view")
    expect(JSON.parse(search.to_json("fr", nil))["viewCountText"].as_s).to eq("1 vue")
    contents = JSON.parse(category.to_json("en-US", nil))["contents"].as_a
    expect(contents.map(&.["type"].as_s)).to eq(%w[channel video playlist])
    recommendation = Invidious::Recommendations::Video.new("id", "Example", "Author", "UCid", author_thumbnail: thumbnail)
    video = Video.new({id: "id", updated: Time.utc, info: JSON.parse({authorThumbnail: thumbnail}.to_json).as_h})
    expected = [32, 48, 76, 100, 176, 512].map { |size| {url: "https://example.test/avatar=s#{size}-c", width: size, height: size} }
    [contents[0], contents[1], JSON.parse(recommendation.to_json("en-US", nil)), JSON.parse(video.to_json("en-US", nil))].each do |entry|
      expect(entry["authorThumbnails"]).to eq(JSON.parse(expected.to_json))
    end
    recommendation.author_thumbnail = nil
    search.author_thumbnail = nil
    expect(JSON.parse(recommendation.to_json("en-US", nil)).as_h.has_key?("authorThumbnails")).to be_false
    expect(JSON.parse(search.to_json("en-US", nil)).as_h.has_key?("authorThumbnails")).to be_false
  end

  it "retains proxy, resolution and codec fields with per-stream metadata" do
    url = "https://media.googlevideo.com/watch?id=42"
    stream = {url: url, itag: 18, mimeType: "video/mp4", width: 360, height: 640, fps: 60, bitrate: 123}
    adaptive = stream.merge(projectionType: "RECTANGULAR", lastModified: "123456", initRange: {start: "0", end: "87"})
    audio = {url: url, itag: 140, mimeType: "audio/mp4", projectionType: "RECTANGULAR", audioSampleRate: "44100"}
    data = {streamingData: {formats: [stream.merge(quality: "small")], adaptiveFormats: [adaptive, audio]}}
    video = Video.new({id: "id", updated: Time.utc, info: JSON.parse(data.to_json).as_h})
    {true, false}.each do |proxy|
      result = JSON.parse(JSON.build { |json| Invidious::JSONify::APIv1.video(video, json, locale: "en-US", proxy: proxy) })
      expected_url = proxy ? "#{HOST_URL}/watch?id=42&host=media.googlevideo.com" : url
      regular = result["formatStreams"][0]
      sound, picture = result["adaptiveFormats"].as_a
      [regular, picture].each do |item|
        expect(item["url"].as_s).to eq(expected_url)
        expect(item["itag"].as_s).to eq("18")
        expect(item["type"].as_s).to eq("video/mp4")
        expect(item["size"].as_s).to eq("360x640")
        expect(item["qualityLabel"].as_s).to eq("360p60")
        expect(item["resolution"].as_s).to eq("640p")
        expect(item["encoding"].as_s).to eq("h264")
        expect(item["container"].as_s).to eq("mp4")
        expect(item["fps"].as_i).to eq(60)
        expect(item["bitrate"].as_s).to eq("123")
      end
      expect(regular["quality"].as_s).to eq("small")
      expect(picture["init"].as_s).to eq("0-87")
      expect(sound.as_h.has_key?("qualityLabel")).to be_false
      expect(sound["audioSampleRate"].as_i).to eq(44100)
    end
  end
end
