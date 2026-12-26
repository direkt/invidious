require "../../parsers_helper"
require "../../spec_helper"
require "../../../src/invidious/channels/community"
require "../../../src/invidious/frontend/comments_youtube"
require "../../../src/invidious/jsonify/api_v1/common"

module Invidious::Channels::About::YoutubeAPI
  def self.browse(*, browse_id, params)
    JSON.parse(<<-JSON).as_h
      {
        "header": {"interactiveTabbedHeaderRenderer": {
          "title": {"simpleText": "Example"},
          "boxArt": {"thumbnails": [{"url": "image"}]},
          "description": {"runs": [{"text": "First "}, {"text": "& last"}]}
        }},
        "microformat": {"microformatDataRenderer": {"urlCanonical": "https://youtube.com/channel/test", "familySafe": true}},
        "contents": {"twoColumnBrowseResultsRenderer": {}}
      }
      JSON
  end
end

module Invidious::Channels::Community
  alias IV = Invidious
end

Spectator.describe Invidious::Channels::About do
  it "preserves both plain and escaped text from auto-generated description runs" do
    about = described_class.get_about_info("test")
    expect(about.description).to eq("First & last")
    expect(about.description_html).to eq("First &amp; last")
  end

  it "retains intervening and trailing text around repeated links" do
    text = "https://example.com and https://example.com again"
    runs = text_to_parsed_content(text)["runs"].as_a
    expect(runs.map(&.["text"].as_s).join).to eq(text + "\n")
    expect(runs.count(&.["navigationEndpoint"]?)).to eq(2)
  end
end

private def post_thread
  JSON.parse(<<-JSON)
      {"commentThreadRenderer": {"comment": {"commentRenderer": {
        "commentId": "post", "authorText": {"runs": [{"text": "Unavailable"}]},
        "authorThumbnail": {"thumbnails": [{"url":"thumbnail"}]},
        "publishedTimeText": {"runs":[{"text":"1 day ago"}]},
        "actionButtons": {"commentActionButtonsRenderer": {"likeButton": {"toggleButtonRenderer": {"accessibilityData": {"accessibilityData": {"label":"2 likes"}}}}}}
      }}}}
      JSON
end

Spectator.describe Invidious::Channels::Community do
  it "serializes an empty community page" do
    result = described_class.extract_channel_community([] of JSON::Any, ucid: "test", locale: "en-US", format: "json", thin_mode: false)
    expect(JSON.parse(result)["comments"].as_a).to be_empty
  end

  it "preserves posts without an author endpoint" do
    thread = post_thread
    result = described_class.extract_channel_community([thread], ucid: "test", locale: "en-US", format: "json", thin_mode: false)
    post = JSON.parse(result)["comments"][0]
    expect(post["commentId"].as_s).to eq("post")
    expect(post["authorId"].as_s).to eq("")
    expect(post["authorIsChannelOwner"].as_bool).to be_false
    expect(post["isEdited"].as_bool).to be_false
    edited = JSON.parse(thread.to_json.sub("1 day ago", "1 day ago (edited)"))
    result = described_class.extract_channel_community([edited], ucid: "test", locale: "en-US", format: "json", thin_mode: false)
    expect(JSON.parse(result)["comments"][0]["isEdited"].as_bool).to be_true
  end

  it "preserves image sizes and nesting for single images, polls and galleries" do
    image = {thumbnails: [{width: 4, height: 3, url: "image=w4-h3-p-nd-df-rwa"}]}
    single = {backstageImageRenderer: {image: image}}
    poll = {pollRenderer: {totalVotes: {simpleText: "2 votes"}, choices: [{image: image, text: {runs: [{text: "first"}]}}]}}
    gallery = {postMultiImageRenderer: {images: [single]}}
    threads = {single, poll, gallery}.map do |attachment|
      thread = post_thread
      thread["commentThreadRenderer"]["comment"]["commentRenderer"].as_h["backstageAttachment"] = JSON.parse(attachment.to_json)
      thread
    end
    result = described_class.extract_channel_community(threads.to_a, ucid: "test", locale: "en-US", format: "json", thin_mode: false)
    attachments = JSON.parse(result)["comments"].as_a.map(&.["attachment"])
    expected = [320, 560, 640, 1280, 2000].map { |size| {url: "image=s#{size}", width: size, height: size * 3 // 4} }
    expect(attachments[0]["imageThumbnails"].to_json).to eq(expected.to_json)
    expect(attachments[1]["choices"][0]["image"].to_json).to eq(expected.to_json)
    expect(attachments[2]["images"][0].to_json).to eq(expected.to_json)
  end
end
