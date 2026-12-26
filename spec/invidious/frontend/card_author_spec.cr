require "../../config_helper"
require "../../parsers_helper"
require "../../../src/invidious/user/user"
require "../../../src/invidious/database/recommendations"

add_context_storage_type(Preferences)
add_context_storage_type(Invidious::User)

private module CardView
  alias User = Invidious::User

  def self.card(item, locale = "en-US")
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))
    env.set("preferences", Preferences.from_json("{}"))
    ECR.render("src/invidious/views/components/item.ecr")
  end
end

Spectator.describe CardView do
  it "renders escaped playlist and video authors with optional channel links and badges" do
    {"UCexample", ""}.each do |ucid|
      {true, false}.each do |verified|
        common = {title: "Test", id: "id", author: "A & B", ucid: ucid, author_verified: verified}
        playlist = SearchPlaylist.new(common.merge(video_count: 0, videos: [] of SearchPlaylistVideo, thumbnail: nil))
        video = SearchVideo.new(common.merge(published: Time.utc, views: 0_i64, description_html: "",
          premiere_timestamp: nil, author_thumbnail: nil, badges: VideoBadges::None, length_seconds: 5))
        [playlist, video].each do |item|
          html = CardView.card(item)
          expect(html).to contain(%(<p class="channel-name" dir="auto">A &amp; B))
          expect(html.includes?(%(href="/channel/))).to eq(!ucid.empty?)
          expect(html.includes?("ion-md-checkmark-circle")).to eq(verified)
        end
      end
    end
  end
end
