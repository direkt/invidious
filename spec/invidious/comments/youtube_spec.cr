require "../../parsers_helper"
require "../../../src/invidious/helpers/helpers"
require "../../../src/invidious/helpers/i18n"
require "../../../src/invidious/helpers/i18next"
require "../../../src/invidious/comments/youtube"
require "../../../src/invidious/frontend/comments_youtube"

def comment_response(items : Array(JSON::Any))
  JSON.parse({
    "onResponseReceivedEndpoints" => [{
      "appendContinuationItemsAction" => {"continuationItems" => items},
    }],
  }.to_json).as_h
end

def legacy_comment
  JSON.parse(<<-JSON)
    {"commentRenderer": {
      "commentId": "comment-1", "contentText": {"simpleText": "A comment"},
      "authorText": {"simpleText": "Example"},
      "authorThumbnail": {"thumbnails": [{"url": "https://yt3.ggpht.com/example", "width": 48, "height": 48}]},
      "authorIsChannelOwner": false,
      "actionButtons": {"commentActionButtonsRenderer": {"likeButton": {"toggleButtonRenderer": {"accessibilityData": {"accessibilityData": {"label": "2 likes"}}}}}},
      "publishedTimeText": {"runs": [{"text": "1 day ago"}]}
    }}
    JSON
end

Spectator.describe Invidious::Comments do
  it "ignores filter context and other UI items while preserving comments and pagination" do
    response = comment_response([
      JSON.parse(%({"commentFilterContextViewModel":{"text":{"content":"Top is selected"}}})),
      legacy_comment,
      JSON.parse(%({"messageRenderer":{"text":{"simpleText":"Notice"}}})),
      JSON.parse(%({"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"next-page"}}}})),
    ])
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", response, "json", "en-US", false))
    expect(parsed["comments"].as_a.size).to eq(1)
    expect(parsed["comments"][0]["commentId"].as_s).to eq("comment-1")
    expect(parsed["comments"][0]["content"].as_s).to eq("A comment")
    expect(parsed["continuation"].as_s).to eq("next-page")
  end

  it "keeps legacy comments wrapped in threads" do
    thread = JSON.parse({"commentThreadRenderer" => {"comment" => legacy_comment}}.to_json)
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", comment_response([thread]), "json", "en-US", false))
    expect(parsed["comments"][0]["commentId"].as_s).to eq("comment-1")
  end

  it "keeps modern top-level comments and replies" do
    model = JSON.parse(%({"commentViewModel":{"commentId":"modern-1","commentKey":"key","toolbarStateKey":"toolbar"}}))
    thread = JSON.parse({"commentThreadRenderer" => {"commentViewModel" => model}}.to_json)
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", comment_response([thread, model]), "json", "en-US", false))
    expect(parsed["comments"].as_a.map(&.["commentId"].as_s)).to eq(["modern-1", "modern-1"])
  end

  it "renders HTML comments when a filter context item follows them" do
    response = comment_response([legacy_comment, JSON.parse(%({"commentFilterContextViewModel":{}}))])
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", response, "html", "en-US", false))
    expect(parsed["contentHtml"].as_s).to contain("A comment")
  end

  it "returns an empty comments list for a response containing only UI items" do
    response = comment_response([JSON.parse(%({"commentFilterContextViewModel":{}}))])
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", response, "json", "en-US", false))
    expect(parsed["comments"].as_a).to be_empty
  end

  it "uses the modern author avatar URL and renders HTML" do
    response = JSON.parse(File.read(File.join(__DIR__, "fixtures/modern.json"))).as_h
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", response, "json", "en-US", false))
    expect(parsed["comments"][0]["authorThumbnails"][0]["url"].as_s).to eq("https://yt3.ggpht.com/example=s88")
    expect(parsed["comments"][0]["content"].as_s).to eq("Modern comment")
    html = JSON.parse(Invidious::Comments.parse_youtube("video", response, "html", "en-US", false))
    expect(html["contentHtml"].as_s).to contain("Modern comment")
    expect(html["contentHtml"].as_s).to contain("/ggpht/example=s88")
  end

  it "preserves avatar image sources when available" do
    response = JSON.parse(File.read(File.join(__DIR__, "fixtures/modern.json"))).as_h
    entity = response["frameworkUpdates"]["entityBatchUpdate"]["mutations"][0]["payload"]["commentEntityPayload"]
    entity.as_h["avatar"] = JSON.parse(%({"image":{"sources":[{"url":"https://yt3.ggpht.com/source","width":48,"height":48}]}}))
    parsed = JSON.parse(Invidious::Comments.parse_youtube("video", response, "json", "en-US", false))
    expect(parsed["comments"][0]["authorThumbnails"][0]["url"].as_s).to eq("https://yt3.ggpht.com/source")
    expect(parsed["comments"][0]["authorThumbnails"][0]["width"].as_i).to eq(48)
  end
end
