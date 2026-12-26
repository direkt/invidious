require "../../config_helper"
require "../../parsers_helper"
require "../../../src/invidious/frontend/watch_page"

private module PlaybackViews
  ASSET_COMMIT          = "test"
  SHAKA_PLAYER_SCRIPT   = "test"
  YT_DEFAULT_USER_AGENT = "test"
  alias Helpers = Invidious::Helpers

  record Caption, name : String
  record SearchOptions, search_privacy : Bool

  def self.player(query, preferred_captions = [Caption.new("French"), Caption.new("German")],
                  captions = [Caption.new("English")], invidious_companion = nil,
                  thumbnail = "", aspect_ratio = "", locale = "en-US")
    # Locals are used by the player template.
    preferences = Preferences.from_json("{}")
    params = Invidious::Videos.process_video_params(HTTP::Params.parse(query), preferences) # ameba:disable Lint/UselessAssign
    video = Video.new({id: "test", info: JSON.parse(%({"title":"Example","shortDescription":""})).as_h, updated: Time.utc})
    fmt_stream = video.fmt_stream       # ameba:disable Lint/UselessAssign
    audio_streams = video.adaptive_fmts # ameba:disable Lint/UselessAssign
    ECR.render("src/invidious/views/components/player.ecr")
  end

  def self.search(preferences, env, autofocus = true, locale = "en-US")
    ECR.render("src/invidious/views/components/search_box.ecr")
  end

  macro content_for(name, &block)
  end

  macro rendered(component)
    {% unless {"components/feed_menu", "components/item"}.includes?(component) %}
      ECR.render("src/invidious/views/{{ component.id }}.ecr")
    {% end %}
  end

  def self.live(env, videos = ["id"], locale = "en-US")
    ECR.render("src/invidious/views/feeds/live.ecr")
  end
end

Spectator.describe PlaybackViews do
  it "uses the validated SABR codec in the player" do
    {"unsupported" => "vp9", "av1" => "av1"}.each do |codec, expected|
      html = PlaybackViews.player("quality=sabr&quality_sabr=#{codec}")
      expect(html).to contain(%(data-quality-sabr="#{expected}"))
    end
  end

  it "places preferred caption tracks first without losing other tracks" do
    html = PlaybackViews.player("quality=high")
    expect(html.scan(/<track .*?label="([^"]+)"/).map(&.[1])).to eq(%w[French German English])
  end

  it "uses POST for private searches and GET otherwise" do
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))
    {true, false}.each do |privacy|
      html = PlaybackViews.search(PlaybackViews::SearchOptions.new(privacy), env)
      expect(html.scan(/<form .*?method="([^"]+)"/).map(&.[1])).to eq([privacy ? "post" : "get"])
    end
  end

  it "loads the watched widget after its encoded token on populated feeds" do
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))
    env.set("csrf_token", "a+/=")
    html = PlaybackViews.live(env)
    config = html.match!(/id="watched_data"[^>]*>(.*?)<\/script>\s*<script src="\/js\/watched_widget.js"/m)
    expect(JSON.parse(config[1])["csrf_token"]).to eq("a%2B%2F%3D")
    expect(PlaybackViews.live(env, [] of String)).not_to contain("watched_widget")
  end
end
