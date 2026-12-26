# Run only against a disposable pgvector database named invidious_review:
# INVIDIOUS_TEST_DATABASE_URL=postgres://.../invidious_review crystal spec spec/integration/route_regressions.check.cr
require "crypto/bcrypt/password"
require "../config_helper"
require "../../src/invidious/recommendations"
require "../parsers_helper"
require "../../src/invidious/user/user"
require "../../src/invidious/user/cookies"
require "../../src/invidious/user/converters"
require "../../src/invidious/database/*"
require "../../src/invidious/database/migrations/*"
require "../../src/invidious/http_server/utils"
require "../../src/invidious/frontend/pagination"
require "../../src/invidious/routes/api/v1/*"
require "../../src/invidious/routes/*"

alias IV = Invidious
SOFTWARE = {"version" => "test", "branch" => "test"}
HMAC_KEY = "route-tests"
add_context_storage_type(Preferences)
add_context_storage_type(Invidious::User)

test_url = ENV["INVIDIOUS_TEST_DATABASE_URL"]
raise "Use a disposable database named invidious_review" unless URI.parse(test_url).path == "/invidious_review"
PG_DB = DB.open(ENV["INVIDIOUS_TEST_DATABASE_URL"])

private def route_user(email = "viewer@example.test")
  Invidious::User.new({
    updated: Time.utc, notifications: [] of String, subscriptions: [] of String,
    email: email, preferences: Preferences.from_json("{}"), password: nil,
    token: "token", watched: %w[old middle new], feed_needs_update: false,
  })
end

private def route_env(path, user = route_user, method = "GET", body = nil)
  request = HTTP::Request.new(method, path, HTTP::Headers{"Content-Type" => "application/json"}, body)
  env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  env.set("user", user)
  env.set("preferences", user.preferences)
  env.set("sid", "test-session")
  env.set("current_page", URI.encode_www_form(path))
  env
end

# Exercise the real handlers and SQL, leaving unrelated page layouts out.
module Invidious::Routes::Feeds
  macro templated(name)
    watched
  end
end

module Invidious::Routes::Playlists
  macro templated(name)
    {% if name == "delete_playlist" %}
      playlist.title
    {% else %}
      page_nav_html
    {% end %}
  end
end

module Errors
  macro templated(name)
    rendered {{ name }}
  end
end

module Invidious::Routes::Account
  macro templated(name)
    rendered {{ name }}
  end
end

module Invidious::Routes::Search
  macro templated(name)
    page_nav_html
  end
end

module Invidious::Search::Hashtag
  def self.fetch_hashtag(hashtag, page)
    [] of String
  end
end

# Replace network calls. A redirect or unsupported command must not request a video.
def get_video(id : String, region = nil)
  raise "Unexpected video request"
end

module Invidious::Playlists::Playlists
  def self.fetch_playlist(id : String) : Playlist
    raise "Unexpected remote playlist request"
  end
end

module Invidious::Routes::Embed
  macro rendered(name)
    "unexpected playback"
  end

  module YT
    def self.client(&)
      raise "Unexpected YouTube request"
    end
  end

  YT_POOL = YT
end

module Invidious::Routes::Channels
  macro templated(name)
    {% if name == "community" %}
      items
    {% else %}
      post_response
    {% end %}
  end
end

module Invidious::Channels::About
  record TestChannel, ucid : String, tabs : Array(String)

  def self.get_about_info(ucid : String)
    TestChannel.new(ucid, [ucid])
  end
end

module Invidious::Channels::Community
  def self.fetch_channel_community(ucid : String, cursor, locale, format, thin_mode)
    {"channel" => ucid}.to_json
  end

  def self.fetch_channel_community_post(ucid : String, id, locale, format, thin_mode)
    {"thin" => thin_mode}.to_json
  end
end

module YoutubeAPI
  def self.resolve_url(url)
    raise "Unexpected resolution"
  end
end

module Invidious::Comments
  def self.fetch_community_post_comments(ucid, id)
    raise "Unexpected comment request"
  end
end

module Invidious::Routes::API::V1::Videos
  class MediaClient < HTTP::Client
    def head(path : String)
      HTTP::Client::Response.new(path.includes?("/M0.jpg") ? 200 : 404)
    end

    def get(path : String)
      HTTP::Client::Response.new(404)
    end
  end

  def self.make_client(host : URI, &)
    yield MediaClient.new("example.invalid")
  end

  module YT
    def self.client(&)
      raise "Unexpected annotation source"
    end
  end

  YT_POOL = YT

  def self.probe_storyboard(index)
    sb = Invidious::Videos::Storyboard.new(
      url: URI.parse("https://i.ytimg.com/sb/test/M$M.jpg?sig=#{index}"),
      width: 160, height: 90, count: -1, interval: 0, rows: 3, columns: 3, images_count: -1)
    resolve_live_storyboard_images_count(sb)
  end

  def self.probe_cache_size
    @@live_storyboard_image_cache.size
  end
end

# Render the actual controls without the unrelated video card component.
module PlaylistControls
  ASSET_COMMIT = "test"

  macro rendered(component)
    ""
  end

  def self.html(playlist, user)
    plid = playlist.id
    env = route_env("/playlist?list=#{plid}", user)
    # Read by the ECR template.
    # ameba:disable Lint/UselessAssign
    locale = env.get("preferences").as(Preferences).locale
    render "src/invidious/views/playlist.ecr"
  end
end

module Invidious::Routes::VideoPlayback
  CONFIG = Config.from_yaml("invidious_companion: [{}]")

  module Companion
    def self.client(&)
      raise "Unexpected n transform"
    end
  end

  COMPANION_POOL = Companion

  class SegmentClient
    def head(url, headers)
      HTTP::Client::Response.new(200)
    end

    def get(url, headers, &)
      status = URI.parse(url).query_params["sq"].to_i
      yield HTTP::Client::Response.new(status, body_io: IO::Memory.new("segment"))
    end

    def close
    end
  end

  def self.make_client(host, region, *, force_resolve, force_youtube_headers = false)
    SegmentClient.new
  end
end

module Invidious::Channel::Tabs
  module YoutubeAPI
    def self.browse(*, continuation)
      continuation
    end
  end

  def self.extract_items(token : String, author, ucid)
    {[token], token == "second" ? "third" : "second"}
  end
end

private def account_post(path, user, token, fields = {} of String => String)
  headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
  fields["csrf_token"] = token if token
  body = HTTP::Params.encode(fields)
  request = HTTP::Request.new("POST", "/#{path}?referer=/preferences", headers, body)
  env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  env.set("preferences", Preferences.from_json("{}"))
  env.set("current_page", path)
  if user
    env.set("user", user)
    env.set("sid", "test-session")
  end
  env
end

Spectator.describe "Route regressions" do
  before_all do
    PG_DB.exec("DROP SCHEMA public CASCADE")
    PG_DB.exec("CREATE SCHEMA public")
    Invidious::Database::Migrator.new(PG_DB).migrate
  end

  it "sets each preference checkbox only for on" do
    user = route_user("checkbox@example.test")
    IV::Database::Users.insert(user)
    keys = %w[video_loop annotations annotations_subscribed sponsor_block sponsor_block_auto_skip
      preload autoplay continue continue_autoplay listen local watch_history use_watch_history_for_recommendations
      extend_desc vr_mode save_player_pos show_nick related_videos automatic_instance_redirect thin_mode
      latest_only unseen_only notifications_only search_privacy]
    # Alternate adjacent fields to catch mixing up two checkbox names.
    values = {"on", "off", "true", nil}
    values.size.times do |index|
      fields = {} of String => String
      keys.each_with_index do |key, i|
        input = values[(i + index) % values.size]
        fields[key] = input if input
      end
      env = account_post("preferences", user, nil, fields)
      IV::Routes::PreferencesRoute.update(env)
      saved = JSON.parse(IV::Database::Users.select(email: user.email).not_nil!.preferences.to_json)
      keys.each { |key| expect(saved[key].as_bool).to eq(fields[key]? == "on") }
    end
  end

  it "preserves repeated playback parameters in path then query order" do
    env = route_env("/videoplayback/id/one%2Btwo/id/three/mime/video/mp4/file/seg.ts?id=4&id=5&lang=en&lang=ar")
    IV::Routes::VideoPlayback.get_video_playback_greedy(env)
    params = URI.parse(env.response.headers["Location"]).query_params
    expect(params.fetch_all("id")).to eq(["one+two", "three", "4", "5"])
    expect(params.fetch_all("lang")).to eq(["en", "ar"])
    expect(params["mime"]).to eq("video/mp4")
    expect(params["path"]).to eq(env.request.path)
  end

  it "returns live segment status for streamed data and empty errors" do
    {206, 404}.each do |status|
      env = route_env("/videoplayback?host=video.googlevideo.com&sq=#{status}")
      output = IO::Memory.new
      env.response.output = output
      IV::Routes::VideoPlayback.get_video_playback(env)
      expect(env.response.status_code).to eq(status)
      expect(output.to_s).to eq(status == 206 ? "segment" : "")
    end
  end

  it "reverses arrow positions and directions for RTL numeric and continuation navigation" do
    pagination = IV::Frontend::Pagination
    back = %(<i class="icon ion-ios-arrow-back"></i>&nbsp;&nbsp;)
    forward = %(&nbsp;&nbsp;<i class="icon ion-ios-arrow-forward"></i>)
    {"en-US", "ar"}.each do |locale|
      numeric = pagination.nav_numeric(locale, base_url: "/search", current_page: 3)
      cursor = pagination.nav_ctoken(locale, base_url: "/videos", ctoken: "more", first_page: false, params: URI::Params.new)
      previous = I18n.translate(locale, "Previous page")
      first = I18n.translate(locale, "First page")
      following = I18n.translate(locale, "Next page")
      expect(numeric).to contain(locale == "ar" ? previous + forward : back + previous)
      expect(cursor).to contain(locale == "ar" ? first + forward : back + first)
      {numeric, cursor}.each { |html| expect(html).to contain(locale == "ar" ? back + following : following + forward) }
      expect(numeric).to contain(%(href="/search?page=2"))
      expect(cursor).to contain(%(href="/videos?continuation=more"))
    end
  end

  {% for tab in %w[videos livestreams] %}
    it "uses the requested sort for initial {{ tab.id }} and honors later continuation tokens" do
      channel = AboutChannel.new("UCtest", "Example", false, "", "", nil, "", "", 0_i64, 0, Time.utc, true, nil, [] of String, [] of String, [] of String, false, false)
      tabs = IV::Channel::Tabs
      popular, _ = tabs.get_{{ tab.id }}(channel, sort_by: "popular")
      expect(tabs.get_60_{{ tab.id }}(channel, sort_by: "popular")).to eq({popular + ["second"], "third"})
      expect(tabs.get_60_{{ tab.id }}(channel, continuation: "resume", sort_by: "popular")).to eq({["resume", "second"], "third"})
    end
  {% end %}

  it "links the crash report to the repository's GitHub issue form" do
    html = Errors.error_template_helper(route_env("/watch"), 500, Exception.new("oops"))
    url = XML.parse_html(html).xpath_string("string(//a[starts-with(@href,'https://github.com/iv-org/invidious/issues/new')]/@href)")
    template = URI.parse(url).query_params["template"]
    expect(File.file?(File.join(".github/ISSUE_TEMPLATE", template))).to be_true
  end

  it "offers next steps for YouTube playlists even when list is not the first query parameter" do
    path = "/playlist?index=2&list=PLexternal"
    html = Errors.error_redirect_helper(route_env(path))
    expect(html).to contain(%(href="https://www.youtube.com/playlist?index=2&amp;list=PLexternal"))
    expect(Errors.error_redirect_helper(route_env("/playlist?list=IVlocal"))).to eq("")
  end

  it "rejects malformed hashtag pages" do
    env = route_env("/hashtag/music?page=invalid")
    env.params.url["hashtag"] = "music"
    Invidious::Routes::Search.hashtag(env)
    expect(env.response.status_code).to eq(400)
  end

  it "rejects hashtag pages whose cursor would overflow" do
    env = route_env("/hashtag/music?page=2147483647")
    env.params.url["hashtag"] = "music"
    Invidious::Routes::Search.hashtag(env)
    expect(env.response.status_code).to eq(400)
  end

  it "retains valid hashtag page numbers" do
    env = route_env("/hashtag/music?page=3")
    env.params.url["hashtag"] = "music"
    expect(Invidious::Routes::Search.hashtag(env)).to contain("/hashtag/music?page=2")
  end

  {% for action in %w[clear_watch_history clear_recommendation_data delete_account] %}
    it "preserves the local return link when cancelling {{ action.id }}" do
      path = "/preferences?tab=data&lang=en"
      env = route_env("/{{ action.id }}?referer=#{URI.encode_www_form(path)}")
      html = Invidious::Routes::Account.get_{{ action.gsub(/watch_|_account/, "").id }}(env).to_s
      expect(html).to contain(%(href="/preferences?tab=data&amp;lang=en"))
      expect(html).to contain(%(action="/{{ action.id }}?referer=#{URI.encode_www_form(path)}"))
    end
  {% end %}

  {% for action, handler in {
                              "change_password"           => :post_change_password,
                              "delete_account"            => :post_delete,
                              "clear_watch_history"       => :post_clear_history,
                              "clear_recommendation_data" => :post_clear_recommendation_data,
                              "authorize_token"           => :post_authorize_token,
                            } %}
    it "guards {{ action.id }} before running the action" do
      path = {{ action }}
      user = route_user("#{path}@example.test")
      Invidious::Database::Users.insert(user)
      IV::Database::RecommendationSeeds.upsert(user.email, "test-video", "test", nil, nil)

      anonymous = account_post(path, nil, nil)
      IV::Routes::Account.{{ handler.id }}(anonymous)
      expect(anonymous.response.headers["Location"]).to eq("/preferences")

      tokens = [nil, IV::Helpers::Tokens.generate_response("test-session", [":#{path}"], "other-key"),
                IV::Helpers::Tokens.generate_response("other", [":#{path}"], HMAC_KEY),
                IV::Helpers::Tokens.generate_response("test-session", [":other"], HMAC_KEY)]
      tokens.each do |token|
        denied = account_post(path, user, token)
        IV::Routes::Account.{{ handler.id }}(denied)
        expect(denied.response.status_code).to eq(400)
      end
      expect(IV::Database::Users.select(email: user.email).not_nil!.watched).to eq(user.watched)
      expect(IV::Database::RecommendationSeeds.select_ids(user.email)).to eq(["test-video"])
      expect(IV::Database::SessionIDs.select_all(user.email)).to be_empty

      token = IV::Helpers::Tokens.generate_response("test-session", [":#{path}"], HMAC_KEY)
      accepted = account_post(path, user, token)
      {% if action == "delete_account" %}
        PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT 1 AS id")
      {% end %}
      IV::Routes::Account.{{ handler.id }}(accepted)
      {% if action == "change_password" %}
        expect(accepted.response.status_code).to eq(401) # No password supplied.
      {% elsif action == "authorize_token" %}
        expect(IV::Database::SessionIDs.select_all(user.email).size).to eq(1)
        expect(accepted.get?("access_token")).not_to be_nil
      {% else %}
        expect(accepted.response.headers["Location"]).to eq("/preferences")
        {% if action == "clear_watch_history" %}
          expect(IV::Database::Users.select(email: user.email).not_nil!.watched).to be_empty
        {% elsif action == "clear_recommendation_data" %}
          expect(IV::Database::RecommendationSeeds.select_ids(user.email)).to be_empty
        {% else %}
          expect(IV::Database::Users.select(email: user.email)).to be_nil
        {% end %}
      {% end %}
    end
  {% end %}

  it "updates the password and redirects after a verified submission" do
    user = route_user("password@example.test")
    user.password = Crypto::Bcrypt::Password.create("original", cost: 4).to_s
    IV::Database::Users.insert(user)
    token = IV::Helpers::Tokens.generate_response("test-session", [":change_password"], HMAC_KEY)
    fields = {"password" => "original", "new_password[0]" => "new value", "new_password[1]" => "new value"}
    env = account_post("change_password", user, token, fields)
    IV::Routes::Account.post_change_password(env)
    expect(env.response.headers["Location"]).to eq("/preferences")
    stored = IV::Database::Users.select(email: user.email).not_nil!.password.not_nil!
    expect(Crypto::Bcrypt::Password.new(stored).verify("new value")).to be_true
  end

  it "preserves the callback query when issuing a token" do
    user = route_user("callback@example.test")
    IV::Database::Users.insert(user)
    token = IV::Helpers::Tokens.generate_response("test-session", [":authorize_token"], HMAC_KEY)
    env = account_post("authorize_token", user, token, {"callbackUrl" => "https://example.test/return?state=abc"})
    IV::Routes::Account.post_authorize_token(env)
    location = URI.parse(env.response.headers["Location"])
    expect(location.path).to eq("/return")
    expect(location.query_params["state"]).to eq("abc")
    issued = JSON.parse(URI.decode_www_form(location.query_params["token"]))
    expect(IV::Database::SessionIDs.select_email(issued["session"].as_s)).to eq(user.email)
  end

  it "tracks saved playlists separately for each viewer, including pre-upgrade rows" do
    alice = route_user("alice@example.test")
    bob = route_user("bob@example.test")
    Invidious::Database::Users.insert(alice)
    Invidious::Database::Users.insert(bob)
    remote = Playlist.new({title: "External", id: "PLshared", author: "creator", author_thumbnail: "",
                           ucid: "channel", description: "", description_html: "", video_count: 5, views: 20_i64,
                           updated: Time.utc, thumbnail: nil, subtitle: nil})
    PG_DB.exec("DROP TABLE IF EXISTS playlist_subscriptions")
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version = 22")
    PG_DB.exec("INSERT INTO playlists (id,title,author,description,video_count,created,updated,privacy,index) VALUES ('PLshared','External',$1,'',5,now(),now(),'Private','{}')", alice.email)
    PG_DB.exec("INSERT INTO playlists (id, author) VALUES ('PLmissing', 'missing@example.test')")
    Invidious::Database::Migrator.new(PG_DB).migrate
    expect(PG_DB.query_one("SELECT author FROM playlists WHERE id = 'PLmissing'", as: String)).to eq("missing@example.test")
    expect(PlaylistControls.html(remote, alice)).to contain("/delete_playlist?list=PLshared")
    expect(PlaylistControls.html(remote, bob)).to contain("/subscribe_playlist?list=PLshared")
    2.times { Invidious::Playlists::Playlists.subscribe_playlist(bob, remote) }
    expect(Invidious::Database::Playlists.select_all(author: bob.email).map(&.id)).to eq(["PLshared"])
    env = route_env("/api/v1/auth/playlists/PLshared", alice, "DELETE")
    env.params.url["plid"] = remote.id
    Invidious::Routes::API::V1::Authenticated.delete_playlist(env)
    expect(env.response.status_code).to eq(204)
    expect(PlaylistControls.html(remote, alice)).to contain("/subscribe_playlist?list=PLshared")
    expect(PlaylistControls.html(remote, bob)).to contain("/delete_playlist?list=PLshared")
    remove = route_env("/delete_playlist?list=PLshared", bob, "POST")
    remove.params.body["csrf_token"] = Invidious::Helpers::Tokens.generate_response("test-session", {":delete_playlist"}, HMAC_KEY)
    Invidious::Routes::Playlists.delete(remove)
    expect(Invidious::Database::Playlists.select(id: remote.id)).to be_nil
  end

  it "does not expose the title of a saved local playlist after it becomes private" do
    owner = route_user("owner@example.test")
    reader = route_user("reader@example.test")
    Invidious::Database::Users.insert(reader)
    playlist = Invidious::Playlists::Playlists.create_playlist("Public", PlaylistPrivacy::Public, owner)
    Invidious::Routes::Playlists.subscribe(route_env("/subscribe_playlist?list=#{playlist.id}", reader))
    expect(Invidious::Database::Playlists.select_saved(reader.email).map(&.id)).to eq([playlist.id])
    Invidious::Database::Playlists.update(playlist.id, "Private title", PlaylistPrivacy::Private, "", Time.utc)
    env = route_env("/delete_playlist?list=#{playlist.id}", reader)
    Invidious::Routes::Playlists.delete_page(env)
    expect(env.response.status_code).to eq(302)
    expect(Invidious::Database::Playlists.select_saved(reader.email)).to be_empty
  end

  it "rejects malformed preferences without writing them" do
    user = route_user
    Invidious::Database::Users.insert(user)
    PG_DB.exec("UPDATE users SET preferences = '{}' WHERE email = $1", user.email)
    env = route_env("/api/v1/auth/preferences", user, "POST", "{")
    Invidious::Routes::API::V1::Authenticated.set_preferences(env)
    expect(env.response.status_code).to eq(400)
    expect(PG_DB.query_one("SELECT preferences FROM users WHERE email = $1", user.email, as: String)).to eq("{}")
  end

  it "paginates API history from page one" do
    api = Invidious::Routes::API::V1::Authenticated
    expect(api.get_history(route_env("/api/v1/auth/history?page=0&max_results=1"))).to eq(["new"].to_json)
  end

  it "does not overflow large API history pages" do
    expect(Invidious::Routes::API::V1::Authenticated.get_history(route_env("/api/v1/auth/history?page=2147483647"))).to eq("[]")
  end

  it "paginates web history from page one" do
    expect(Invidious::Routes::Feeds.history(route_env("/feed/history?page=-1&max_results=1"))).to eq(["new"])
  end

  it "does not overflow large history pages" do
    expect(Invidious::Routes::Feeds.history(route_env("/feed/history?page=2147483647"))).to eq([] of String)
  end

  it "allows description-only playlist patches" do
    user = route_user
    playlist = Invidious::Playlists::Playlists.create_playlist("original", PlaylistPrivacy::Private, user)
    env = route_env("/api/v1/auth/playlists/#{playlist.id}", user, "PATCH", %({"description":"new"}))
    env.params.url["plid"] = playlist.id
    Invidious::Routes::API::V1::Authenticated.update_playlist_attribute(env)
    expect(env.response.status_code).to eq(204)
    saved = Invidious::Database::Playlists.select(id: playlist.id).not_nil!
    expect({saved.title, saved.description}).to eq({"original", "new"})
  end

  it "does not split a UTF-8 character at the playlist title byte limit" do
    user = route_user
    prefix = "a" * 149
    playlist = Invidious::Playlists::Playlists.create_playlist(prefix + "🍎", PlaylistPrivacy::Private, user)
    expect(playlist.title).to eq(prefix)
  end

  it "truncates API titles without cutting a multibyte character" do
    prefix = "a" * 149
    body = {"title" => prefix + "é", "privacy" => "private"}.to_json
    env = route_env("/api/v1/auth/playlists", route_user, "POST", body)
    response = Invidious::Routes::API::V1::Authenticated.create_playlist(env)
    expect(JSON.parse(response.to_s)["title"].as_s).to eq(prefix)
  end

  it "truncates patched titles at a valid byte boundary" do
    prefix = "a" * 149
    user = route_user
    playlist = Invidious::Playlists::Playlists.create_playlist("original", PlaylistPrivacy::Private, user)
    patch = route_env("/api/v1/auth/playlists/#{playlist.id}", user, "PATCH", {"title" => prefix + "é"}.to_json)
    patch.params.url["plid"] = playlist.id
    Invidious::Routes::API::V1::Authenticated.update_playlist_attribute(patch)
    expect(Invidious::Database::Playlists.select(id: playlist.id).not_nil!.title).to eq(prefix)
  end

  it "keeps pagination links in the playlist editor" do
    user = route_user
    playlist = Invidious::Playlists::Playlists.create_playlist("edit", PlaylistPrivacy::Private, user)
    page = Invidious::Routes::Playlists.edit(route_env("/edit_playlist?list=#{playlist.id}&page=2", user))
    expect(page.to_s).to contain("/edit_playlist?list=#{playlist.id}")
  end

  it "rejects an unsupported move instead of reporting success" do
    user = route_user
    playlist = Invidious::Playlists::Playlists.create_playlist("move", PlaylistPrivacy::Private, user)
    env = route_env("/playlist_ajax?playlist_id=#{playlist.id}&action=move_video_before&redirect=false", user, "POST")
    env.params.body["csrf_token"] = Invidious::Helpers::Tokens.generate_response("test-session", {":playlist_ajax"}, HMAC_KEY)
    body = Invidious::Routes::Playlists.playlist_ajax(env)
    expect(env.response.status_code).to eq(400)
    expect(body.to_s).to contain("Unsupported action")
  end

  it "keeps a single query string on a playlist embed redirect" do
    user = route_user
    playlist = Invidious::Playlists::Playlists.create_playlist("embed", PlaylistPrivacy::Public, user)
    video = PlaylistVideo.new({id: "abcdefghijk", title: "example", author: "author", ucid: "channel",
                               length_seconds: 1, published: Time.utc, plid: playlist.id, live_now: false, index: 1_i64})
    Invidious::Database::PlaylistVideos.insert(video)
    Invidious::Database::Playlists.update_video_added(playlist.id, video.index)
    env = route_env("/embed/?list=#{playlist.id}&index=0")
    Invidious::Routes::Embed.redirect(env)
    expect(env.response.headers["Location"]?).to eq("/embed/abcdefghijk?list=#{playlist.id}&index=0")
  end

  it "redirects a long embed ID before attempting playback" do
    env = route_env("/embed/abcdefghijkextra?start=9")
    env.params.url["id"] = "abcdefghijkextra"
    Invidious::Routes::Embed.show(env)
    expect(env.response.headers["Location"]?).to eq("/embed/abcdefghijk?start=9")
  end

  it "accepts either spelling of the community tab" do
    %w[community posts].each do |tab|
      env = route_env("/channel/#{tab}/community")
      env.params.url["ucid"] = tab
      expect(Invidious::Routes::Channels.community(env)).to eq(JSON.parse({"channel" => tab}.to_json))
    end
  end

  it "uses the saved thin mode unless the post request overrides it" do
    user = route_user
    user.preferences = Preferences.from_json(%({"thin_mode":true}))
    {"", "&thin_mode=false"}.each do |suffix|
      env = route_env("/post/id?ucid=channel#{suffix}", user)
      env.params.url["id"] = "id"
      expect(Invidious::Routes::Channels.post(env)).to eq(JSON.parse({"thin" => suffix.empty?}.to_json))
    end
  end

  it "handles archive misses without a Location header" do
    env = route_env("/api/v1/annotations/abcdefghijk")
    env.params.url["id"] = "abcdefghijk"
    Invidious::Routes::API::V1::Videos.annotations(env)
    expect(env.response.status_code).to eq(404)
  end

  it "bounds the cache across distinct signed storyboard URLs" do
    videos = Invidious::Routes::API::V1::Videos
    501.times { |i| expect(videos.probe_storyboard(i)).to eq(1) }
    expect(videos.probe_cache_size).to eq(500)
  end
end
