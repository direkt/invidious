# Run only against a disposable pgvector database named invidious_review:
# INVIDIOUS_TEST_DATABASE_URL=postgres://.../invidious_review crystal spec spec/integration/route_regressions.check.cr
require "crypto/bcrypt/password"
require "athena-negotiation"
require "../../src/invidious/user/captcha"
require "../config_helper"
require "../../src/invidious/recommendations"
require "../parsers_helper"
require "../../src/invidious/jsonify/api_v1/common"
require "../../src/invidious/user/user"
require "../../src/invidious/user/users"
require "../../src/invidious/user/cookies"
require "../../src/invidious/user/converters"
require "../../src/invidious/database/*"
require "../../src/invidious/database/migrations/*"
require "../../src/invidious/http_server/utils"
require "../../src/invidious/frontend/pagination"
require "../../src/invidious/frontend/channel_page"
require "../../src/invidious/routing"
require "../../src/invidious/frontend/watch_page"
require "../../src/invidious/frontend/misc"
require "../../src/invidious/frontend/video_title"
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
  macro rendered(component)
    ""
  end

  macro templated(name)
    {% if name == "feeds/subscriptions" %}
      env.set("feed_html", render "src/invidious/views/feeds/subscriptions.ecr")
      notifications.map(&.id)
    {% else %}
      watched
    {% end %}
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

module Invidious::Routes::Login
  macro templated(name)
    ""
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
  if id == "vid12345678"
    related = %w[old blocked fresh].map { |key| {id: key, title: key, ucid: "UCtest"} }
    tracks = {"French" => "fr-CA", "Spanish" => "es", "English" => "en"}.map do |name, code|
      {name: {simpleText: name}, languageCode: code, baseUrl: "https://example.test"}
    end
    metadata = {title: "Example", relatedVideos: related, captions: {playerCaptionsTracklistRenderer: {captionTracks: tracks}}}
    return Video.new({id: id, info: JSON.parse(metadata.to_json).as_h, updated: Time.utc})
  end
  if id == "pre12345678"
    return Video.new({id: id, info: JSON.parse(%({"title":"Waiting","reason":"Premieres tomorrow"})).as_h, updated: Time.utc})
  end
  raise "Unexpected video request" unless {"web12345678", "api12345678"}.includes?(id)
  info = JSON.parse(%({"title":"Example","author":"Author","ucid":"UCtest","lengthSeconds":123})).as_h
  Video.new({id: id, info: info, updated: Time.utc})
end

module Invidious::JSONify::APIv1
  def self.video(video : Video, json : JSON::Builder, locale)
    json.object { json.field "videoId", video.id }
  end
end

module Invidious::Playlists::Playlists
  def self.fetch_playlist(id : String) : Playlist
    raise "Unexpected remote playlist request"
  end
end

module Invidious::Routes::Watch
  ASSET_COMMIT = "test"

  macro rendered(component)
    {% if component == "components/player" %}
      {preferred_captions.map(&.name), captions.map(&.name)}.to_json
    {% else %}
      ""
    {% end %}
  end

  macro templated(name)
    render "src/invidious/views/watch.ecr"
  end
end

module Invidious::Routes::Embed
  macro rendered(name)
    {preferred_captions.map(&.name), captions.map(&.name)}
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
    {% if name == "channel" %}
      selected_tab
    {% elsif name == "community" %}
      items
    {% else %}
      post_response
    {% end %}
  end
end

module Invidious::Channels::About
  record TestChannel, ucid : String, tabs : Array(String), author : String = "Author", is_age_gated : Bool = false, auto_generated : Bool = false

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
  def self.fetch_youtube(*args)
    raise "Unexpected comments request"
  end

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
      if path.ends_with?("Aabcdefghij.xml")
        return HTTP::Client::Response.new(200, %(<document><annotations><annotation type="text"/></annotations></document>))
      end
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
    class_property closed = 0

    def head(url, headers)
      HTTP::Client::Response.new(200)
    end

    def get(url, headers, &)
      raise "Incorrect playback headers" if headers["Range"]? != "bytes=2-4" || headers.has_key?("Cookie")
      status = URI.parse(url).query_params["sq"].to_i
      raise IO::Error.new("upstream disconnected") if status == 501
      if status == 302
        yield HTTP::Client::Response.new(302, headers: HTTP::Headers{"Location" => "https://video.googlevideo.com/videoplayback?sq=206"})
      elsif status == 200
        yield HTTP::Client::Response.new(200, body_io: IO::Memory.new)
      else
        yield HTTP::Client::Response.new(status, body_io: IO::Memory.new("segment"))
      end
    end

    def close
      self.class.closed += 1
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

module Invidious::Routes::PreferencesRoute
  ASSET_COMMIT = "test"
  CONFIG       = Config.from_yaml("admins: [admin@example.test]")

  module File
    class_property saved : String?

    def self.write(path, content)
      self.saved = content
    end
  end

  macro templated(name)
    rendered {{ name }}
  end
end

# Capture the actual route mappings while skipping unrelated requests.
module Invidious::Routing
  HANDLERS = {} of String => Proc(HTTP::Server::Context, String)

  macro get(path, controller, method = :handle)
    {% if controller.stringify == "Routes::Images" || {"/channel/:ucid", "/channel/:ucid/home", "/channel/:ucid/videos"}.includes?(path) %}
      HANDLERS[{{ path }}] = ->(env : HTTP::Server::Context) { {{ controller }}.{{ method.id }}(env).to_s }
    {% end %}
  end
end

module Invidious::Routes::Images
  record ImagePool, authority : String do
    def client(&)
      yield self
    end

    def get(url, headers, &)
      body = {authority, url, headers["Range"]?, headers["Accept"]?, headers["Cookie"]?}.to_json
      yield HTTP::Client::Response.new(200, body_io: IO::Memory.new(body))
    end
  end

  GGPHT_POOL = ImagePool.new("ggpht")
  YT_POOL    = ImagePool.new("youtube")

  def self.get_ytimg_pool(authority)
    ImagePool.new(authority)
  end
end

module Invidious::Channel::Tabs
  {% for tab in %w[videos 60_videos shorts 60_livestreams] %}
    def self.get_{{ tab.id }}(channel : IV::Channels::About::TestChannel, *, continuation = nil, sort_by = "newest")
      video = PlaylistVideo.new({id: {{ tab }}, title: "Example", author: channel.author, ucid: channel.ucid,
        length_seconds: 100, published: Time.utc, plid: "PLtest", live_now: false, index: 1_i64})
      {[video], continuation ? nil : "next"}
    end
  {% end %}
end

module Invidious::Channels::Playlists
  def self.fetch_channel_playlists(ucid, author, continuation, sort_by)
    fixture("playlists", continuation)
  end

  {% for tab in %w[podcasts releases courses] %}
    def self.fetch_channel_{{ tab.id }}(ucid, author, continuation)
      fixture({{ tab }}, continuation)
    end
  {% end %}

  def self.fixture(tab, continuation)
    playlist = SearchPlaylist.new({title: "Example", id: tab, author: "Author", ucid: "UCtest",
                                   video_count: 0, videos: [] of SearchPlaylistVideo, thumbnail: nil, author_verified: false})
    {[playlist, SearchPlaylistVideo.new({title: "Skip", id: "skip", length_seconds: 5})], continuation ? nil : "next"}
  end
end

def fetch_channel_shows(ucid, author, continuation)
  IV::Channels::Playlists.fixture("shows", continuation)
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

# Hold a row lock until each independent request has read its snapshot
# and is waiting to write. Include waiters queued behind another waiter.
private def wait_for_writers(conn, count)
  deadline = Time.monotonic + 5.seconds
  loop do
    waiting = conn.query_one(<<-SQL, as: Int64)
      SELECT count(*) FROM pg_locks
      WHERE NOT granted AND (transactionid = txid_current()::text::xid
        OR database = (SELECT oid FROM pg_database WHERE datname = current_database()))
      SQL
    return if waiting >= count
    raise "Expected #{count} waiting writers, saw #{waiting}" if Time.monotonic >= deadline
    sleep 5.milliseconds
  end
end

private def race_playlist_edits(user, plid, index : Int64? = nil)
  results = Channel(Int32 | Exception).new(2)
  PG_DB.transaction do |tx|
    conn = tx.connection
    conn.query_one("SELECT id FROM playlists WHERE id = $1 FOR UPDATE", plid, as: String)
    spawn do
      begin
        action = index ? "remove_video&set_video_id=#{index}" : "add_video&video_id=web12345678"
        web = route_env("/playlist_ajax?playlist_id=#{plid}&action=#{action}&redirect=false", user, "POST")
        web.params.body["csrf_token"] = IV::Helpers::Tokens.generate_response("test-session", {":playlist_ajax"}, HMAC_KEY)
        IV::Routes::Playlists.playlist_ajax(web)
        results.send(web.response.status_code)
      rescue ex
        results.send(ex)
      end
    end
    spawn do
      begin
        path = "/api/v1/auth/playlists/#{plid}/videos"
        api = index ? route_env("#{path}/#{index.to_s(16)}", user, "DELETE") : route_env(path, user, "POST", %({"videoId":"api12345678"}))
        api.params.url["plid"] = plid
        if index
          api.params.url["index"] = index.to_s(16)
          IV::Routes::API::V1::Authenticated.delete_video_in_playlist(api)
        else
          IV::Routes::API::V1::Authenticated.insert_video_into_playlist(api)
        end
        results.send(api.response.status_code)
      rescue ex
        results.send(ex)
      end
    end
    wait_for_writers(conn, 2)
  end
  Array.new(2) do
    result = results.receive
    raise result if result.is_a?(Exception)
    result
  end.sort
end

private def inbox_user(name, only = false)
  user = route_user("#{name}@example.test")
  user.preferences = Preferences.from_json(%({"notifications_only":#{only}}))
  user.subscriptions = ["#{name}-a", "#{name}-b"]
  user.notifications = ["#{name}-first", "#{name}-second"]
  user.feed_needs_update = true
  IV::Database::Users.insert(user)
  PG_DB.exec(<<-SQL, user.notifications[0], user.subscriptions[0], user.notifications[1], user.subscriptions[1])
    INSERT INTO channel_videos VALUES
      ($1,'Newer',now(),now(),$2,'Author',600,false,NULL,100,false),
      ($3,'Older',now()-interval '1 day',now(),$4,'Author',600,false,NULL,100,false)
    SQL
  user
end

Spectator.describe "Route regressions" do
  before_all do
    PG_DB.exec("DROP SCHEMA public CASCADE")
    PG_DB.exec("CREATE SCHEMA public")
    Invidious::Database::Migrator.new(PG_DB).migrate
  end

  it "reports live registration settings between statistics refreshes" do
    flags = {CONFIG.statistics_enabled, CONFIG.registration_enabled}
    begin
      CONFIG.statistics_enabled = true
      [false, true].each do |enabled|
        CONFIG.registration_enabled = enabled
        stats = JSON.parse(IV::Routes::API::V1::Misc.stats(route_env("/api/v1/stats")))
        expect(stats["openRegistrations"].as_bool).to eq(enabled)
      end
    ensure
      CONFIG.statistics_enabled, CONFIG.registration_enabled = flags
    end
  end

  it "reports failed seed writes but acknowledges durable watches when snapshots fail" do
    user = route_user("seed@example.test")
    user.preferences = Preferences.from_json(%({"use_watch_history_for_recommendations":true}))
    IV::Database::Users.insert(user)
    {"recommendation_seeds" => 503, "video_recommendations" => 200}.each do |table, status|
      column = table == "recommendation_seeds" ? "video_id" : "source_video_id"
      PG_DB.exec("ALTER TABLE #{table} ADD CONSTRAINT reject_watch CHECK (#{column} <> 'api12345678') NOT VALID")
      begin
        env = route_env("/recommendation_ajax?action=record_watch&redirect=false&id=api12345678", user, "POST")
        env.params.body["csrf_token"] = IV::Helpers::Tokens.generate_response("test-session", {":recommendation_ajax"}, HMAC_KEY)
        env.params.body["watched_seconds"] = "60"
        IV::Routes::Recommendations.update_feedback(env)
        expect(env.response.status_code).to eq(status)
        expect(IV::Database::RecommendationSeeds.select_recent(user.email).size).to eq(status == 200 ? 1 : 0)
      ensure
        PG_DB.exec("ALTER TABLE #{table} DROP CONSTRAINT reject_watch")
      end
    end
  end

  it "honors independent history and recommendation preferences for manual watches" do
    [false, true].each do |history|
      [false, true].each do |seeds|
        user = route_user("manual-#{history}-#{seeds}@example.test")
        user.watched = ["old12345678"]
        user.preferences = Preferences.from_json(%({"watch_history":#{history},"use_watch_history_for_recommendations":#{seeds}}))
        IV::Database::Users.insert(user)
        {"mark_watched" => "web12345678", "mark_unwatched" => "old12345678"}.each do |action, id|
          env = route_env("/watch_ajax?action=#{action}&redirect=false&id=#{id}", user, "POST")
          env.params.body["csrf_token"] = IV::Helpers::Tokens.generate_response("test-session", {":watch_ajax"}, HMAC_KEY)
          IV::Routes::Watch.mark_watched(env)
          expect(env.response.status_code).to eq(history || (seeds && action == "mark_watched") ? 200 : 409)
        end
        watched = IV::Database::Users.select(email: user.email).not_nil!.watched
        expect(watched.includes?("web12345678")).to eq(history)
        expect(watched.includes?("old12345678")).to eq(!history)
        expect(IV::Database::RecommendationSeeds.select_recent(user.email).size).to eq(seeds ? 1 : 0)
      end
    end
  end

  it "keeps notifications and history intact on failed raw delivery and waiting pages" do
    {"web12345678" => "quality=medium&raw=1", "pre12345678" => "quality=sabr"}.each do |id, query|
      [false, true].each do |embed|
        user = route_user("raw-#{id}-#{embed}@example.test")
        user.preferences = Preferences.from_json(%({"watch_history":true}))
        user.notifications = [id]
        IV::Database::Users.insert(user)
        env = route_env(embed ? "/embed/#{id}?#{query}" : "/watch?v=#{id}&#{query}", user)
        env.params.url["id"] = id
        env.set("csrf_token", "test")
        embed ? IV::Routes::Embed.show(env) : IV::Routes::Watch.handle(env)
        expect(env.response.status_code).to eq(id.starts_with?("web") ? 404 : 200)
        stored = IV::Database::Users.select(email: user.email).not_nil!
        expect(stored.notifications).to eq([id])
        expect(stored.watched).not_to contain(id)
      end
    end
  end

  it "uses the archive alias only for fetching leading-hyphen annotations" do
    previous = CONFIG.cache_annotations
    begin
      CONFIG.cache_annotations = true
      env = route_env("/api/v1/annotations/-abcdefghij")
      env.params.url["id"] = "-abcdefghij"
      IV::Routes::API::V1::Videos.annotations(env)
      expect(IV::Database::Annotations.select("-abcdefghij")).not_to be_nil
      expect(IV::Database::Annotations.select("Aabcdefghij")).to be_nil
    ensure
      CONFIG.cache_annotations = previous
    end
  end

  it "removes the same playlist entry exactly once across concurrent web and API requests" do
    user = route_user("remove-race@example.test")
    playlist = IV::Playlists::Playlists.create_playlist("remove", PlaylistPrivacy::Private, user)
    IV::Playlists::Playlists.add_video(playlist.id, get_video("web12345678"))
    index = IV::Database::Playlists.select(id: playlist.id).not_nil!.index.first
    statuses = race_playlist_edits(user, playlist.id, index)
    saved = IV::Database::Playlists.select(id: playlist.id).not_nil!
    expect(saved.video_count).to eq(0)
    expect(saved.index).to be_empty
    expect(IV::Database::PlaylistVideos.select_ids(saved.id, saved.index)).to be_empty
    expect(statuses.last).to eq(404)
    expect([200, 204]).to contain(statuses.first)
  end

  it "allows only one concurrent web or API addition into the last playlist slot" do
    user = route_user("add-race@example.test")
    playlist = IV::Playlists::Playlists.create_playlist("add", PlaylistPrivacy::Private, user)
    old_limit = CONFIG.playlist_length_limit
    begin
      CONFIG.playlist_length_limit = 1
      statuses = race_playlist_edits(user, playlist.id)
      saved = IV::Database::Playlists.select(id: playlist.id).not_nil!
      expect(saved.video_count).to eq(1)
      expect(saved.index.size).to eq(1)
      expect(PG_DB.query_all("SELECT index FROM playlist_videos WHERE plid=$1", playlist.id, as: Int64)).to eq(saved.index)
      expect(statuses.last).to eq(400)
      expect([200, 201]).to contain(statuses.first)
    ensure
      CONFIG.playlist_length_limit = old_limit
    end
  end

  it "rolls back playlist item writes when updating the parent fails" do
    playlist = IV::Playlists::Playlists.create_playlist("rollback", PlaylistPrivacy::Private, route_user)
    PG_DB.exec("ALTER TABLE playlists ADD CONSTRAINT reject_count CHECK (video_count = 0) NOT VALID")
    begin
      expect { IV::Playlists::Playlists.add_video(playlist.id, get_video("web12345678")) }.to raise_error(PQ::PQError, /reject_count/)
      expect(IV::Database::PlaylistVideos.select_ids(playlist.id, playlist.index)).to be_empty
    ensure
      PG_DB.exec("ALTER TABLE playlists DROP CONSTRAINT reject_count")
    end
  end

  it "retains children when deletion of their playlist fails" do
    playlist = IV::Playlists::Playlists.create_playlist("protected", PlaylistPrivacy::Private, route_user)
    IV::Playlists::Playlists.add_video(playlist.id, get_video("web12345678"))
    PG_DB.exec("CREATE TABLE protect_playlist (id text REFERENCES playlists(id))")
    begin
      PG_DB.exec("INSERT INTO protect_playlist VALUES ($1)", playlist.id)
      expect { IV::Database::Playlists.delete(playlist.id) }.to raise_error(PQ::PQError, /protect_playlist/)
      saved = IV::Database::Playlists.select(id: playlist.id).not_nil!
      expect(IV::Database::PlaylistVideos.select_ids(saved.id, saved.index)).to eq(["web12345678"])
    ensure
      PG_DB.exec("DROP TABLE protect_playlist")
    end
  end

  it "preserves unread notifications when the feed query fails" do
    user = inbox_user("failed")
    PG_DB.exec("ALTER TABLE channel_videos RENAME TO unavailable_videos")
    begin
      expect(IV::Routes::Feeds.subscriptions(route_env("/feed/subscriptions", user))).to be_empty
      expect(IV::Database::Users.select_notifications(user)).to eq(%w[failed-first failed-second])
    ensure
      PG_DB.exec("ALTER TABLE unavailable_videos RENAME TO channel_videos")
    end
  end

  it "keeps a notification delivered after the feed read but before acknowledgement" do
    user = inbox_user("delivery")
    env = route_env("/feed/subscriptions", user)
    result = Channel(Exception?).new(1)
    PG_DB.transaction do |tx|
      IV::Database::Users.add_multiple_notifications(user.subscriptions.first, ["arriving"], tx.connection)
      spawn do
        begin
          IV::Routes::Feeds.subscriptions(env)
          result.send(nil)
        rescue ex
          result.send(ex)
        end
      end
      wait_for_writers(tx.connection, 1)
    end
    if error = result.receive
      raise error
    end
    expect(IV::Database::Users.select_notifications(user)).to eq(["arriving"])
    expect(env.get("user").as(IV::User).notifications).to eq(["arriving"])
  end

  {% for number in [1, 2] %}
    it "acknowledges only page {{number}} of a notifications-only feed" do
      page = {{number}}
      user = inbox_user("page#{page}", true)
      ids = user.notifications.dup
      env = route_env("/feed/subscriptions?max_results=1&page=#{page}", user)
      expect(IV::Routes::Feeds.subscriptions(env)).to eq([ids[page - 1]])
      expect(IV::Database::Users.select_notifications(user)).to eq([ids[2 - page]])
      expect(env.get("user").as(IV::User).notifications).to eq([ids[2 - page]])
    end
  {% end %}

  it "links to the next unread item after removing the current page from the inbox" do
    user = inbox_user("next", true)
    env = route_env("/feed/subscriptions?max_results=1", user)
    expect(IV::Routes::Feeds.subscriptions(env)).to eq(["next-first"])
    html = XML.parse_html(env.get("feed_html").as(String))
    link = html.xpath_string("string(//div[contains(@class,'page-next-container')]/a/@href)")
    expect(link).to contain("max_results=1")
    expect(IV::Routes::Feeds.subscriptions(route_env(link, user))).to eq(["next-second"])
    expect(IV::Database::Users.select_notifications(user)).to be_empty
  end

  it "acknowledges nothing on an empty feed" do
    user = inbox_user("empty")
    expect(IV::Routes::Feeds.subscriptions(route_env("/feed/subscriptions?group=missing", user))).to be_empty
    expect(IV::Database::Users.select_notifications(user)).to eq(%w[empty-first empty-second])
  end

  it "preserves notifications from other groups" do
    user = inbox_user("group")
    PG_DB.exec("INSERT INTO subscription_groups VALUES ($1, 'one', $2)", user.email, [user.subscriptions.first])
    expect(IV::Routes::Feeds.subscriptions(route_env("/feed/subscriptions?group=one", user))).to eq(["group-first"])
    expect(IV::Database::Users.select_notifications(user)).to eq(["group-second"])
  end

  it "persists web and API additions with the same playlist ordering and API location" do
    user = route_user("additions@example.test")
    playlist = IV::Playlists::Playlists.create_playlist("additions", PlaylistPrivacy::Private, user)
    env = route_env("/playlist_ajax?playlist_id=#{playlist.id}&action=add_video&video_id=web12345678&redirect=false", user, "POST")
    env.params.body["csrf_token"] = IV::Helpers::Tokens.generate_response("test-session", {":playlist_ajax"}, HMAC_KEY)
    expect(IV::Routes::Playlists.playlist_ajax(env)).to eq("{}")
    api = route_env("/api/v1/auth/playlists/#{playlist.id}/videos", user, "POST", %({"videoId":"api12345678"}))
    api.params.url["plid"] = playlist.id
    body = JSON.parse(IV::Routes::API::V1::Authenticated.insert_video_into_playlist(api))
    expect(api.response.status_code).to eq(201)
    saved = IV::Database::Playlists.select(id: playlist.id).not_nil!
    expect(saved.video_count).to eq(2)
    expect(body["index"].as_i).to eq(1)
    index = saved.index.last.to_s(16).upcase
    expect(body["indexId"].as_s).to eq(index)
    expect(api.response.headers["Location"]).to eq("#{HOST_URL}#{api.request.path}/#{index}")
    items = IV::Playlists::Playlists.get_playlist_videos(saved, offset: 0).map(&.as(PlaylistVideo))
    expect(items.map(&.id)).to eq(%w[web12345678 api12345678])
    items.each do |item|
      expect({item.title, item.author, item.ucid, item.length_seconds, item.live_now}).to eq({"Example", "Author", "UCtest", 123, false})
    end
  end

  it "updates admin switches only for admins, treating omitted and off fields as false" do
    route = IV::Routes::PreferencesRoute
    keys = %w[popular_enabled captcha_enabled login_enabled registration_enabled statistics_enabled]
    guest = route_user("guest@example.test")
    admin = route_user("admin@example.test")
    IV::Database::Users.insert(guest)
    IV::Database::Users.insert(admin)
    route.update(account_post("preferences", guest, nil))
    expect(IV::Routes::PreferencesRoute::File.saved).to be_nil
    {"on", "off", nil}.each_with_index do |value, i|
      fields = {} of String => String
      keys.each_with_index do |key, j|
        input = i.zero? || (i + j).even? ? value : "on"
        fields[key] = input if input
      end
      route.update(account_post("preferences", admin, nil, fields))
      saved = YAML.parse(IV::Routes::PreferencesRoute::File.saved.not_nil!)
      keys.each { |key| expect(saved[key].as_bool).to eq(fields[key]? == "on") }
    end
  end

  it "offers SponsorBlock categories in order, saves checked values and filters the API request" do
    keys = %w[sponsor intro outro interaction selfpromo music_offtopic preview filler]
    user = route_user("categories@example.test")
    IV::Database::Users.insert(user)
    form = XML.parse_html(IV::Routes::PreferencesRoute.show(route_env("/preferences", user)))
    inputs = form.xpath_nodes("//input[starts-with(@name, 'sponsor_block_categories[')]").to_a
    expect(inputs.map(&.["name"])).to eq(keys.map { |key| "sponsor_block_categories[#{key}]" })
    expect(inputs.last["checked"]?).to be_nil
    inputs.each_with_index do |input, i|
      expect(input.parent.not_nil!.content.strip).to eq(I18n.translate("en-US", "preferences_sponsor_block_category_#{keys[i]}_label"))
    end
    fields = {"sponsor_block_categories[filler]" => "on", "sponsor_block_categories[intro]" => "on", "sponsor_block_categories[unknown]" => "on"}
    IV::Routes::PreferencesRoute.update(account_post("preferences", user, nil, fields))
    saved = IV::Database::Users.select(email: user.email).not_nil!
    expect(saved.preferences.sponsor_block_categories).to eq(%w[intro filler])
    saved.preferences.sponsor_block_categories << "unknown"
    api = IV::Routes::API::V1::Videos
    env = route_env("/api/v1/sponsors/abcdefghijk", saved)
    env.params.url["id"] = "abcdefghijk"
    api.sponsorblock_cache_put(api.sponsorblock_cache_key("abcdefghijk", %w[intro filler]), "[1]")
    expect(api.sponsors(env)).to eq("[1]")
  end

  it "routes all channel landing URLs to the videos tab" do
    IV::Routing.register_channel_routes
    {"/channel/:ucid", "/channel/:ucid/home", "/channel/:ucid/videos"}.each do |path|
      env = route_env(path.sub(":ucid", "UCtest"))
      env.params.url["ucid"] = "UCtest"
      expect(IV::Routing::HANDLERS[path].call(env)).to eq("Videos")
    end
  end

  it "keeps image proxy authorities, request paths and selected headers" do
    IV::Routing.register_image_routes
    paths = {"/ggpht/:id" => {"ggpht", "/abc"}, "/pl_c/:id/:name" => {"i", "/pl_c/abc/photo"},
             "/tvfilm_banner/:id/:name" => {"i", "/tvfilm_banner/abc/photo"}, "/s_p/:id/:name" => {"i9", "/s_p/abc/photo"},
             "/sb/:authority/:id/:storyboard/:index" => {"i2", "/sb/abc/story/2?sig=xyz"},
             "/yts/img/:name" => {"youtube", "/yts/img/photo"}, "/vi/:id/:name" => {"i", "/vi/abc/photo"}}
    paths.each do |route, target|
      env = route_env(route.starts_with?("/ggpht") ? "/ggpht/abc" : target[1])
      {"id" => "abc", "name" => "photo", "authority" => "i2", "storyboard" => "story", "index" => "2"}.each { |key, value| env.params.url[key] = value }
      env.request.headers["Range"] = "bytes=2-4"
      env.request.headers["Accept"] = "image/jpeg"
      env.request.headers["Cookie"] = "private"
      env.response.output = output = IO::Memory.new
      IV::Routing::HANDLERS[route].call(env)
      expect(output.to_s).to eq({target[0], target[1], "bytes=2-4", "image/jpeg", nil}.to_json)
    end
  end

  {% for tab, id in {"videos" => "60_videos", "shorts" => "shorts", "streams" => "60_livestreams", "playlists" => "playlists", "podcasts" => "podcasts", "releases" => "releases", "courses" => "courses", "shows" => "shows"} %}
    it "serializes channel {{ tab.id }} with a continuation only when available" do
      {"", "?continuation=next"}.each do |query|
        env = route_env("/api/v1/channels/shorts/{{ tab.id }}#{query}")
        env.params.url["ucid"] = "shorts"
        result = JSON.parse(IV::Routes::API::V1::Channels.{{ tab.id }}(env))
        {% if {"videos", "shorts", "streams"}.includes?(tab) %}
          expect(result["videos"].as_a.map(&.["videoId"].as_s)).to eq([{{ id }}])
        {% else %}
          expect(result["playlists"].as_a.map(&.["playlistId"].as_s)).to eq([{{ id }}])
        {% end %}
        expect(result["continuation"]?.try(&.as_s)).to eq(query.empty? ? "next" : nil)
      end
    end
  {% end %}

  it "sets each preference checkbox only for on" do
    user = route_user("checkbox@example.test")
    IV::Database::Users.insert(user)
    keys = %w[video_loop annotations annotations_subscribed sponsor_block sponsor_block_auto_skip
      preload autoplay continue continue_autoplay listen local watch_history use_watch_history_for_recommendations
      for_you_english_only for_you_hide_gaming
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

  {% for status in [200, 501, 302] %}
    it "closes the upstream and avoids false success on live segment {{status}}" do
      client = IV::Routes::VideoPlayback::SegmentClient
      client.closed = 0
      env = route_env("/videoplayback?host=video.googlevideo.com&sq={{status}}")
      env.request.headers["Range"] = "bytes=2-4"
      IV::Routes::VideoPlayback.get_video_playback(env)
      expect(env.response.status_code).to eq({{status}} == 302 ? 302 : 502)
      expect(client.closed).to eq(1)
    end
  {% end %}

  it "rolls back registration if creating the feed view fails" do
    email = "failed-registration@example.test"
    env = route_env("/login", route_user, "POST")
    env.set("header_x-forwarded-host", "example.test")
    env.params.body["email"] = email
    env.params.body["password"] = "example"
    previous = CONFIG.captcha_enabled
    begin
      CONFIG.captcha_enabled = false
      PG_DB.exec("CREATE TABLE subscriptions_#{sha256(email)} (id text)")
      expect { IV::Routes::Login.login(env) }.to raise_error(PQ::PQError, /already exists/)
      expect(IV::Database::Users.select(email: email)).to be_nil
      expect(IV::Database::SessionIDs.select_all(email)).to be_empty
    ensure
      CONFIG.captcha_enabled = previous
    end
  end

  it "rolls back account cleanup if dropping a dependent feed view fails" do
    user = route_user("failed-delete@example.test")
    IV::Database::Users.insert(user)
    IV::Database::SessionIDs.insert("delete-rollback", user.email)
    IV::Database::RecommendationFeedback.set_hidden_video(user.email, "web12345678")
    view = "subscriptions_#{sha256(user.email)}"
    PG_DB.exec("CREATE MATERIALIZED VIEW #{view} AS SELECT 1 AS id")
    PG_DB.exec("CREATE VIEW dependent_feed AS SELECT * FROM #{view}")
    token = IV::Helpers::Tokens.generate_response("test-session", [":delete_account"], HMAC_KEY)
    expect { IV::Routes::Account.post_delete(account_post("delete_account", user, token)) }.to raise_error(PQ::PQError, /depend/)
    expect(IV::Database::Users.select(email: user.email)).not_to be_nil
    expect(IV::Database::SessionIDs.select_email("delete-rollback")).to eq(user.email)
    expect(IV::Database::RecommendationFeedback.select(user.email).size).to eq(1)
  end

  it "closes the live client when the downstream disconnects during delivery" do
    client = IV::Routes::VideoPlayback::SegmentClient
    client.closed = 0
    env = route_env("/videoplayback?host=video.googlevideo.com&sq=206")
    env.request.headers["Range"] = "bytes=2-4"
    output = IO::Memory.new
    output.close
    env.response.output = output
    IV::Routes::VideoPlayback.get_video_playback(env)
    expect(client.closed).to eq(1)
  end

  it "returns live segment status for streamed data and empty errors" do
    {206, 404}.each do |status|
      env = route_env("/videoplayback?host=video.googlevideo.com&sq=#{status}")
      env.request.headers["Range"] = "bytes=2-4"
      env.request.headers["Cookie"] = "private"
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

  it "removes owned playlists and their items before the account email can be reused" do
    user = route_user("deleted-owner@example.test")
    other = route_user("other-owner@example.test")
    IV::Database::Users.insert(user)
    IV::Database::Users.insert(other)
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT 1 AS id")
    owned = IV::Playlists::Playlists.create_playlist("Mine", PlaylistPrivacy::Public, user)
    IV::Playlists::Playlists.add_video(owned.id, get_video("web12345678"))
    IV::Database::Playlists.subscribe(owned, other.email)
    saved = IV::Playlists::Playlists.create_playlist("Other", PlaylistPrivacy::Public, other)
    IV::Database::Playlists.subscribe(saved, user.email)

    token = IV::Helpers::Tokens.generate_response("test-session", {":delete_account"}, HMAC_KEY)
    IV::Routes::Account.post_delete(account_post("delete_account", user, token))
    IV::Database::Users.insert(route_user(user.email))
    expect(IV::Database::Playlists.select_like_iv(user.email)).to be_empty
    expect(PG_DB.query_one("SELECT count(*) FROM playlist_videos WHERE plid = $1", owned.id, as: Int64)).to eq(0_i64)
    expect(IV::Database::Playlists.subscribed?(owned.id, other.email)).to be_false
    expect(IV::Database::Playlists.select_like_iv(other.email).map(&.id)).to eq([saved.id])
  end

  it "delivers the next live notification when a video lookup fails" do
    output = IO::Memory.new
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(output))
    env.set("preferences", Preferences.from_json("{}"))
    connections = Channel({Bool, Channel(PQ::Notification)}).new(2)
    spawn { IV::Helpers.create_notification_stream(env, ["channel"], connections) }
    _, connection = connections.receive
    begin
      %w[unavailable web12345678].each do |id|
        payload = {topic: "channel", videoId: id, published: Time.utc.to_unix}.to_json
        connection.send(PQ::Notification.new(1, "notifications", payload))
      end
      # Closing the buffered channel lets the receiver drain both events and unregister.
      connection.close
      select
      when connections.receive
      when timeout(2.seconds)
        raise "Notification receiver did not unregister"
      end
      expect(output.to_s).to contain("web12345678")
    ensure
      env.response.close
    end
  end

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
    env = route_env("/embed/?list=#{playlist.id}&index=0")
    Invidious::Routes::Embed.redirect(env)
    expect(env.response.headers["Location"]?).to eq("/embed/abcdefghijk?list=#{playlist.id}&index=0")
    series = route_env("/embed/videoseries?list=#{playlist.id}&index=0")
    series.params.url["id"] = "videoseries"
    IV::Routes::Embed.show(series)
    expect(series.response.headers["Location"]).to eq(env.response.headers["Location"])
  end

  it "orders captions by name or language and filters watched page suggestions before autoplay" do
    user = route_user
    user.preferences = Preferences.from_json(%({"captions":["English","fr",""],"blocked_phrases":["blocked"],"watch_history":false,"continue":true}))
    env = route_env("/embed/vid12345678?quality=sabr", user)
    env.params.url["id"] = "vid12345678"
    tracks = { %w[English French], ["Spanish"] }
    expect(IV::Routes::Embed.show(env)).to eq(tracks)
    watch = route_env("/watch?v=vid12345678&quality=sabr", user)
    watch.set("csrf_token", "test")
    html = IV::Routes::Watch.handle(watch).to_s
    expect(html).to contain(tracks.to_json)
    expect(html).not_to contain("/watch?v=blocked")
    expect(html.scan(/class="video-card-row".*?href="\/watch\?v=(\w+)/m).map(&.[1])).to eq(%w[fresh old])
    data = JSON.parse(XML.parse_html(html).xpath_string("string(//script[@id='video_data'])"))
    expect(data["play_next"].as_bool).to be_true
    expect(data["next_video"].as_s).to eq("fresh")
  end

  it "keeps explicit embedded series order when no playlist ID is supplied" do
    env = route_env("/embed/videoseries?playlist=abcdefghijk,abcdefghij2&start=9")
    env.params.url["id"] = "videoseries"
    IV::Routes::Embed.show(env)
    expect(env.response.headers["Location"]).to eq("/embed/abcdefghijk?start=9&playlist=abcdefghij2")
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
