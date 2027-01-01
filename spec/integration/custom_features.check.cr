# Run explicitly against a disposable pgvector database named invidious_review:
# INVIDIOUS_TEST_DATABASE_URL=postgres://.../invidious_review crystal spec spec/integration/custom_features.check.cr
require "digest/md5"
require "compress/zip"
# Match the server's DB drivers. Crystal 1.17 cannot narrow nested DB::ResultSet loops with pg alone.
require "sqlite3"
require "../parsers_helper"
require "athena-negotiation"
require "../config_helper"
require "../../src/invidious/user/user"
require "../../src/invidious/user/converters"
require "../../src/invidious/user/users"
require "../../src/invidious/search/filters"
require "../../src/invidious/search/query"
require "../../src/invidious/search/processors"
require "../../src/invidious/database/base"
require "../../src/invidious/database/channels"
require "../../src/invidious/database/statistics"
require "../../src/invidious/database/users"
require "../../src/invidious/database/playlists"
require "../../src/invidious/user/imports"
require "../../src/invidious/user/exports"

module Invidious::User::Import
  module YoutubeAPI
    def self.resolve_url(url)
      raise "Unexpected external lookup"
    end
  end

  def self.get_batch_channels(channels)
    raise "Duplicate channel lookup" unless channels == channels.uniq
    channels.reject { |id| id == "unavailable" }
  end

  def self.get_video(id, refresh = true) : Video
    info = id == "blocked" ? {reason: "Unavailable"}.to_json : {title: refresh ? "fresh" : "cached"}.to_json
    Video.new({id: id, info: JSON.parse(info).as_h, updated: Time.utc})
  end
end

require "../../src/invidious/database/subscription_groups"
require "../../src/invidious/database/sessions"
require "../../src/invidious/database/nonces"
require "../../src/invidious/database/recommendations"
require "../../src/invidious/database/recommendation_candidates"
require "../../src/invidious/database/video_embeddings"
require "../../src/invidious/recommendations"
require "../../src/invidious/database/migration"
require "../../src/invidious/database/migrator"
require "../../src/invidious/database/migrations/*"
require "../../src/invidious/routes/before_all"

HMAC_KEY = "review-test-hmac"

add_context_storage_type(Preferences)
add_context_storage_type(Invidious::User)

review_database_url = ENV["INVIDIOUS_TEST_DATABASE_URL"]
raise "Use a disposable database named invidious_review" unless URI.parse(review_database_url).path == "/invidious_review"
PG_DB = DB.open(ENV["INVIDIOUS_TEST_DATABASE_URL"])

private def reset_review_database
  PG_DB.exec("DROP SCHEMA public CASCADE")
  PG_DB.exec("CREATE SCHEMA public")
end

private def review_user(preferences = Preferences.from_json("{}"))
  Invidious::User.new({
    updated:           Time.utc,
    notifications:     [] of String,
    subscriptions:     ["channel-a", "channel-b"],
    email:             "review@example.test",
    preferences:       preferences,
    password:          nil,
    token:             "test-token",
    watched:           [] of String,
    feed_needs_update: false,
  })
end

Spectator.describe "Custom database features" do
  before_each do
    reset_review_database
  end

  it "reads current subscriptions from a populated dirty feed with refresh disabled" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    user.feed_needs_update = true
    Invidious::Database::Users.insert(user)
    PG_DB.exec("INSERT INTO channel_videos VALUES ('video-a','Upload',now(),now(),'channel-a','Author',600,false,NULL,100)")
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT * FROM channel_videos")
    PG_DB.exec("INSERT INTO channel_videos VALUES ('video-b','Upload',now(),now(),'channel-b','Author',600,false,NULL,100), ('video-c','Upload',now(),now(),'channel-c','Author',600,false,NULL,100)")
    old = CONFIG.feed_threads
    begin
      CONFIG.feed_threads = 0
      expect(Invidious::User::Users.get_subscription_feed(user)[0].map(&.id).sort).to eq(%w[video-a video-b])
      query = Invidious::Search::Query.new(HTTP::Params.parse("q=Upload"), :subscriptions)
      expect(Invidious::Search::Processors.subscriptions(query, user).map(&.id)).to eq(%w[video-b video-a])
    ensure
      CONFIG.feed_threads = old
    end
  end

  it "paginates tied subscription search results without a materialized view" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    PG_DB.exec(<<-SQL)
      INSERT INTO channel_videos
      SELECT 'video-' || n, 'Music', now(), now(), 'channel-a', 'Author', 600, false, NULL, 100, false
      FROM generate_series(10,30) AS n
      SQL
    first = Invidious::Search::Query.new(HTTP::Params.parse("q=subscriptions:true+music"))
    page = Invidious::Search::Processors.subscriptions(first, user)
    expect(page.map(&.id)).to eq((11..30).map { |i| "video-#{i}" }.reverse)
    params = first.to_http_params
    params["page"] = "2"
    second = Invidious::Search::Query.new(params)
    expect(second.type.subscriptions?).to be_true
    expect(Invidious::Search::Processors.subscriptions(second, user).map(&.id)).to eq(["video-10"])
  end

  it "keeps the last valid channel choice on feedback import" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    channel = "UC" + "a"*22
    entries = %w[block boost hide].map { |action| {action: action, targetType: "channel", targetId: channel} }
    entries << {action: "boost", targetType: "channel", targetId: "invalid"}
    Invidious::User::Import.from_invidious(user, {recommendation_feedback: entries}.to_json)
    expect(Invidious::Database::RecommendationFeedback.select(user.email).map(&.action)).to eq(["boost"])
  end

  it "round trips expired feedback and ignored watch seeds" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    Invidious::Database::Users.insert(user)
    feedback = Invidious::Database::RecommendationFeedback
    seeds = Invidious::Database::RecommendationSeeds
    id = "web12345678"
    seeds.upsert(user.email, id, "Example", nil, nil)
    feedback.set_video_preference(user.email, id, "less", true)
    feedback.set_video_preference(user.email, id, "ignore", true)
    PG_DB.exec("UPDATE recommendation_feedback SET updated = now() - interval '15 days'")
    before = feedback.select(user.email).first.updated.to_unix
    body = Invidious::User::Export.to_invidious(user)
    Invidious::User::Import.from_invidious(user, body)
    expect(feedback.select(user.email).map(&.updated.to_unix)).to eq([before, before])
    feedback.set_video_preference(user.email, id, "ignore", false)
    expect(seeds.select_recent(user.email).map(&.video_id)).to eq([id])
  end

  it "distinguishes feed changes from metadata and preserves optional premiere and duration fields" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    videos = Invidious::Database::ChannelVideos
    now = Time.unix(1_750_000_000)
    item = ChannelVideo.new({id: "clip", title: "Clip", published: now, updated: now, ucid: "channel-a", author: "Author",
                             length_seconds: 350, live_now: false, premiere_timestamp: now, views: 5_i64, is_short: false})
    expect(videos.insert(item).inserted?).to be_true
    item.premiere_timestamp = nil
    item.length_seconds = 0
    expect(videos.insert(item).unchanged?).to be_true
    item.views = 6_i64
    expect(videos.insert(item).metadata_updated?).to be_true
    expect(videos.select(["clip"]).first.premiere_timestamp).to eq(now)
    expect(videos.insert(item, with_premiere_timestamp: true).feed_updated?).to be_true
    item.is_short = true
    expect(videos.insert(item).feed_updated?).to be_true
    item.is_short = false
    expect(videos.insert(item).unchanged?).to be_true
    stored = videos.select(["clip"]).first
    expect(stored.is_short).to be_true
    expect(stored.premiere_timestamp).to be_nil
    expect(stored.length_seconds).to eq(350)
  end

  it "preserves import order and skips unavailable videos for CSV and JSON playlists" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    importer = Invidious::User::Import
    importer.parse_playlist_export_csv(user, "CSV", "Video Id\nfirst\nblocked\nlast")
    importer.from_invidious(user, %({"playlists":[{"title":"JSON","description":"","privacy":"Private","videos":["first","blocked","last"]}]}))
    playlists = Invidious::Database::Playlists.select_like_iv(user.email)
    expect(playlists.map(&.title).sort!).to eq(["CSV", "JSON"])
    playlists.each do |playlist|
      videos = Invidious::Database::PlaylistVideos.select(playlist.id, playlist.index, 0)
      expect(videos.map(&.id)).to eq(["first", "last"])
      expect(videos.map(&.title)).to eq(playlist.title == "CSV" ? ["fresh", "fresh"] : ["cached", "cached"])
      expect(playlist.video_count).to eq(2)
      expect(videos.map(&.index)).to eq(playlist.index)
    end
  end

  it "deduplicates imported subscriptions before channel lookup across account formats" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    users = Invidious::Database::Users
    users.insert(user)
    importer = Invidious::User::Import
    expected = user.subscriptions.dup
    id = "UC" + "a" * 22
    importer.from_invidious(user, {subscriptions: [id, id]}.to_json)
    expected << id
    expect(users.select!(email: user.email).subscriptions).to eq(expected)
    id = "UC" + "b" * 22
    importer.from_freetube(user, {subscriptions: [{id: id}, {id: id}]}.to_json)
    expected << id
    expect(users.select!(email: user.email).subscriptions).to eq(expected)
    id = "UC" + "c" * 22
    channel = {url: "https://www.youtube.com/channel/#{id}"}
    importer.from_newpipe_subs(user, {subscriptions: [channel, channel]}.to_json)
    expected << id
    expect(users.select!(email: user.email).subscriptions).to eq(expected)
    id = "UC" + "d" * 22
    expect(importer.from_youtube(user, "Channel ID\n#{id}\n#{id}", "subscriptions.csv", "text/csv")).to be_true
    expected << id
    expect(users.select!(email: user.email).subscriptions).to eq(expected)

    archive = IO::Memory.new
    File.tempfile("subscriptions", ".db") do |file|
      DB.open("sqlite3://" + file.path) do |db|
        db.exec("CREATE TABLE streams (url text)")
        db.exec("CREATE TABLE subscriptions (url text)")
        2.times { db.exec("INSERT INTO subscriptions VALUES ('https://www.youtube.com/channel/sqlite')") }
      end
      Compress::Zip::Writer.open(archive) { |zip| zip.add("newpipe.db", File.read(file.path)) }
    ensure
      file.delete
    end
    expect(importer.from_newpipe(user, archive.to_s)).to be_true
    expect(users.select(email: user.email).not_nil!.subscriptions).to eq(expected + ["sqlite"])
  end

  it "preserves existing subscriptions when channel resolution fails during import" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    user.subscriptions << "unavailable"
    users = Invidious::Database::Users
    users.insert(user)
    users.subscribe_channel(user, "added-in-another-tab")
    2.times { Invidious::User::Import.from_invidious(user, {subscriptions: %w[unavailable new new]}.to_json) }
    expect(users.select!(email: user.email).subscriptions).to eq(%w[channel-a channel-b unavailable added-in-another-tab new])
  end

  it "inspects columns on the supplied connection, including transaction-local tables" do
    PG_DB.transaction do |tx|
      tx.connection.exec("CREATE TEMP TABLE local_columns (visible text) ON COMMIT DROP")
      expect(Invidious::Database.get_column_array(tx.connection, "local_columns")).to eq(["visible"])
    end
  end

  it "repairs playlist schema without rewriting legacy ownership before migration" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    PG_DB.exec("DROP TABLE playlist_subscriptions")
    PG_DB.exec("ALTER TABLE playlists DROP COLUMN subscribed")
    PG_DB.exec("INSERT INTO playlists (id, author) VALUES ('PLold', 'legacy')")
    Invidious::Database.check_table("playlists", InvidiousPlaylist, extra_columns: ["subscribed"])
    Invidious::Database.check_table("playlist_subscriptions")
    expect(PG_DB.query_one("SELECT author FROM playlists WHERE subscribed IS NULL", as: String)).to eq("legacy")
  end

  it "updates the playlist webhook subscription time after migration" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    PG_DB.exec("INSERT INTO playlists (id) VALUES ('PLtest')")
    Invidious::Database::Playlists.update_subscription_time("PLtest")
    expect(PG_DB.query_one("SELECT subscribed IS NOT NULL FROM playlists", as: Bool)).to be_true
  end

  it "applies the viewer's sort across page boundaries" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    Invidious::Database::Users.insert(user)
    PG_DB.exec <<-SQL
      INSERT INTO channel_videos (id,title,published,updated,ucid,author,length_seconds,live_now)
      VALUES ('a','Apple',now()-interval '1 day',now(),'channel-a','Zoo',600,false),
             ('z','Zebra',now(),now(),'channel-b','Alpha',600,false)
      SQL
    {"alphabetically" => "a", "alphabetically - reverse" => "z", "channel name" => "z",
     "channel name - reverse" => "a", "published - reverse" => "a", "published" => "z"}.each do |sort, first|
      user.preferences = Preferences.from_json({sort: sort, latest_only: false}.to_json)
      ids = [1, 2].flat_map do |page|
        Invidious::User::Users.get_grouped_subscription_feed(user, user.subscriptions, 1, page)[0].map(&.id)
      end
      expect(ids).to eq([first, first == "a" ? "z" : "a"])
    end
  end

  it "rejects an oversized Takeout playlist before creating it" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    csv = "Video Id,Time Added\n" + "dQw4w9WgXcQ,now\n" * (CONFIG.playlist_length_limit + 1)
    expect { Invidious::User::Import.parse_playlist_export_csv(review_user, "Test", csv) }.to raise_error(InfoException, /more than/)
    expect(PG_DB.query_one("SELECT count(*) FROM playlists", as: Int64)).to eq(0_i64)
  end

  it "rejects a JSON playlist one entry beyond the limit before creating it" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    item = {title: "Test", description: "", privacy: "Private", videos: Array.new(CONFIG.playlist_length_limit + 1, "dQw4w9WgXcQ")}
    expect { Invidious::User::Import.from_invidious(review_user, {playlists: [item]}.to_json) }.to raise_error(InfoException, /more than/)
    expect(PG_DB.query_one("SELECT count(*) FROM playlists", as: Int64)).to eq(0_i64)
  end

  it "initializes the recommendation schema on fresh check_tables startup" do
    config = Config.from_yaml("check_tables: true")
    Invidious::Database.check_integrity(config)
    expect(Invidious::Database::RecommendationImpressions.select_recent("fresh@example.test")).to be_empty
    expect(PG_DB.query_one("SELECT count(*) FROM recommendation_feed_generations", as: Int64)).to eq(0_i64)
    PG_DB.exec("SELECT recommendation_public_item(item), hydration_failures, first_views FROM recommendation_candidates")
    expect(Invidious::Database::Migrator.new(PG_DB).pending_migrations?).to be_false
  end

  it "repairs missing columns while retaining custom columns and rows" do
    PG_DB.exec("CREATE TABLE channel_videos (id text, custom text, title text)")
    PG_DB.exec("INSERT INTO channel_videos VALUES ('abc', 'keep', 'Video')")
    PG_DB.exec("CREATE UNLOGGED TABLE videos (id text, info text)")
    2.times do
      Invidious::Database.check_table("channel_videos", ChannelVideo)
      Invidious::Database.check_table("videos", Video)
    end
    expect(PG_DB.query_one("SELECT custom, title, is_short FROM channel_videos", as: {String, String, Bool})).to eq({"keep", "Video", false})
    PG_DB.exec("INSERT INTO videos (id, updated) VALUES ('abc', now())")

    PG_DB.exec("CREATE TABLE users (subscriptions text[], email text)")
    view_sql = Invidious::User::Users::MATERIALIZED_VIEW_SQL.call("viewer@example.test")
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_test AS #{view_sql}")
    expect(Invidious::Database.get_column_array(PG_DB, "subscriptions_test")).to eq(ChannelVideo.type_array)
  end

  it "round-trips a user after adding a missing column to a customized table" do
    PG_DB.exec("CREATE TABLE users (email text PRIMARY KEY, custom text DEFAULT 'keep')")
    Invidious::Database.check_table("users", Invidious::User)
    user = review_user
    Invidious::Database::Users.insert(user)
    saved = Invidious::Database::Users.select(email: user.email).not_nil!
    expect(saved.subscriptions).to eq(user.subscriptions)
    expect(PG_DB.query_one("SELECT custom FROM users", as: String)).to eq("keep")
  end

  it "rolls back incomplete bootstrap so a fresh startup can retry" do
    PG_DB.exec("CREATE TYPE public.channels AS ENUM ('conflict')")
    expect { Invidious::Database.check_integrity(Config.from_yaml("check_tables: true")) }.to raise_error(PQ::PQError)
    expect(PG_DB.query_one("SELECT count(*) FROM pg_tables WHERE schemaname = 'public'", as: Int64)).to eq(0_i64)
  end

  it "serializes concurrent first starts without rerunning migrations" do
    results = Channel(Exception?).new
    2.times do
      spawn do
        Invidious::Database.check_integrity(Config.from_yaml("check_tables: true"))
        results.send(nil)
      rescue ex
        results.send(ex)
      end
    end
    errors = Array.new(2) { results.receive }.compact
    expect(errors.map(&.message)).to be_empty
    expect(PG_DB.query_one("SELECT count(*) FROM invidious_migrations", as: Int64)).to eq(Invidious::Database::Migrator.migrations.size)
  end

  it "repairs every legacy version-14 table combination and runs only once" do
    [0, 1, 2, 3].each do |legacy_tables|
      reset_review_database
      Invidious::Database::Migrator.new(PG_DB).migrate
      PG_DB.exec("DELETE FROM invidious_migrations WHERE version IN (15, 16)")
      PG_DB.exec("INSERT INTO invidious_migrations (version) VALUES (14)")
      PG_DB.exec("DROP TABLE subscription_groups") if legacy_tables & 1 == 0
      PG_DB.exec("DROP TABLE video_embeddings") if legacy_tables & 2 == 0

      migrator = Invidious::Database::Migrator.new(PG_DB)
      expect(migrator.pending_migrations?).to be_true
      migrator.migrate
      expect(PG_DB.query_one("SELECT COUNT(*) FROM subscription_groups", as: Int64)).to eq(0_i64)
      expect(PG_DB.query_one("SELECT COUNT(*) FROM video_embeddings", as: Int64)).to eq(0_i64)
      expect(migrator.pending_migrations?).to be_false
      count = PG_DB.query_one("SELECT COUNT(*) FROM invidious_migrations", as: Int64)
      migrator.migrate
      expect(PG_DB.query_one("SELECT COUNT(*) FROM invidious_migrations", as: Int64)).to eq(count)
    end
  end

  it "assigns a unique version to every registered migration" do
    versions = Invidious::Database::Migrator.migrations.map(&.new(PG_DB).version)
    expect(versions.uniq.size).to eq(versions.size)
  end

  it "issues a token that authorizes subscription-group forms and permits SponsorBlock requests" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    Invidious::Database::Users.insert(user)
    Invidious::Database::SessionIDs.insert("review-session", user.email)
    request = HTTP::Request.new("GET", "/subscription_groups", HTTP::Headers{"Cookie" => "SID=review-session"})
    env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
    Invidious::Routes::BeforeAll.handle(env)
    token = env.get("csrf_token").as(String)
    post = HTTP::Request.new("POST", "/subscription_groups_ajax?action=create")
    Invidious::Helpers::Tokens.validate_request(token, "review-session", post, HMAC_KEY, "en-US")
    csp = env.response.headers["Content-Security-Policy"]
    expect(csp.split(';').find!(&.strip.starts_with?("connect-src"))).to contain("https://sponsor.ajay.app")
  end

  it "imports duplicate watch IDs using their newest watch without losing other users' data" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    Invidious::Database::RecommendationSeeds.upsert("other@example.test", "other-video", "Other", nil, nil)
    seeds = [
      Invidious::Recommendations::Seed.new("video-a", "Old", 10_i64, nil, nil),
      Invidious::Recommendations::Seed.new("video-a", "New", 20_i64, nil, nil),
      Invidious::Recommendations::Seed.new("video-b", "B", 15_i64, nil, nil),
    ]
    Invidious::Database::RecommendationSeeds.replace("review@example.test", seeds)
    imported = Invidious::Database::RecommendationSeeds.select_recent("review@example.test")
    expect(imported.map(&.video_id)).to eq(["video-a", "video-b"])
    expect(imported.first.video_title).to eq("New")
    expect(Invidious::Database::RecommendationSeeds.select_ids("other@example.test")).to eq(["other-video"])
  end

  it "rolls back history and feedback replacements if any insert fails" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    email = "review@example.test"
    Invidious::Database::RecommendationSeeds.upsert(email, "original", "Original", nil, nil)
    PG_DB.exec("ALTER TABLE recommendation_seeds ADD CHECK (video_id <> 'reject')")
    seeds = [Invidious::Recommendations::Seed.new("reject", "Reject", 10_i64, nil, nil)]
    expect { Invidious::Database::RecommendationSeeds.replace(email, seeds) }.to raise_error(PQ::PQError)
    expect(Invidious::Database::RecommendationSeeds.select_ids(email)).to eq(["original"])

    Invidious::Database::RecommendationFeedback.set_hidden_video(email, "original")
    PG_DB.exec("ALTER TABLE recommendation_feedback ADD CHECK (target_id <> 'reject')")
    feedback = [Invidious::Recommendations::Feedback.new("hide", "video", "reject")]
    expect { Invidious::Database::RecommendationFeedback.replace(email, feedback) }.to raise_error(PQ::PQError)
    expect(Invidious::Database::RecommendationFeedback.select(email).map(&.target_id)).to eq(["original"])
  end

  it "hides Shorts before paginating both Must Watch views" do
    PG_DB.using_connection do |conn|
      %w[users subscription_groups channel_videos videos].each do |table|
        conn.as(PG::Connection).exec_all(File.read("config/sql/#{table}.sql"))
      end
    end
    user = review_user(Preferences.from_json(%({"latest_only":true,"shorts_threshold":60})))
    groups = Invidious::Database::SubscriptionGroups
    Invidious::Database::Users.insert(user)
    groups.save_must_watch(user, ["channel-a", "channel-a", "outside"])
    selected = groups.members(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)
    expect(selected).to eq(["channel-a"])
    expect(groups.members("another@example.test", Invidious::Database::SubscriptionGroups::MUST_WATCH)).to be_empty

    PG_DB.exec <<-SQL
      INSERT INTO channel_videos VALUES
        ('z', 'Tagged Short', now(), now(), 'channel-a', 'A', 120, false, NULL, 10, true),
        ('y', 'Threshold', now(), now(), 'channel-a', 'A', 60, false, NULL, 10, false),
        ('x', 'Cached duration', now(), now(), 'channel-a', 'A', 0, false, NULL, 10, false),
        ('b', 'Video', now(), now(), 'channel-a', 'A', 61, false, NULL, 10, false),
        ('a', 'Video', now(), now(), 'channel-a', 'A', 600, false, NULL, 10, false),
        ('c', 'Other', now(), now(), 'channel-b', 'B', 300, false, NULL, 10, false)
      SQL
    PG_DB.exec(%(INSERT INTO videos VALUES ('x', '{"lengthSeconds":"15"}', now())))
    feeds = Invidious::User::Users
    expect(feeds.get_must_watch_feed(user, selected, 10, false, nil).map(&.id)).to eq(["b", "a"])
    first = feeds.get_must_watch_feed(user, selected, 1, false, nil)
    expect(first.map(&.id)).to eq(["b"])
    user.watched = ["b"]
    expect(feeds.get_must_watch_feed(user, selected, 1, false, first.last.id).map(&.id)).to eq(["a"])
    expect(feeds.get_must_watch_feed(user, selected, 10, false, nil).map(&.id)).to eq(["a"])
    expect(feeds.get_must_watch_feed(user, selected, 10, true, nil).map(&.id)).to eq(["b", "a"])
    user.subscriptions = ["channel-b"]
    expect(feeds.get_must_watch_feed(user, selected, 10, true, nil)).to be_empty
    groups.save_must_watch(user, [] of String)
    expect(groups.members(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)).to be_empty
  end

  it "adds and removes a channel from Must Watch without replacing the other picks" do
    PG_DB.using_connection do |conn|
      %w[users subscription_groups].each do |table|
        conn.as(PG::Connection).exec_all(File.read("config/sql/#{table}.sql"))
      end
    end
    user = review_user
    users = Invidious::Database::Users
    groups = Invidious::Database::SubscriptionGroups
    name = Invidious::Database::SubscriptionGroups::MUST_WATCH
    users.insert(user)
    groups.add_must_watch(user, "channel-a")
    2.times { groups.add_must_watch(user, "channel-c") }
    expect(groups.members(user.email, name)).to eq(["channel-a", "channel-c"])
    groups.remove_channel(user.email, name, "channel-c")
    expect(groups.members(user.email, name)).to eq(["channel-a"])
    expect(users.select!(email: user.email).subscriptions).to eq(["channel-a", "channel-b", "channel-c"])
    users.unsubscribe_channel(user, "channel-a")
    expect(groups.members(user.email, name)).to be_empty
    expect(users.select!(email: user.email).subscriptions).to eq(["channel-b", "channel-c"])
  end

  it "paginates grouped latest videos and shows notifications once on their own page" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user(Preferences.from_json(%({"latest_only":true,"shorts_threshold":60})))
    user.notifications = ["video-a"]
    Invidious::Database::Users.insert(user)
    ["a", "b"].each_with_index do |suffix, index|
      PG_DB.exec("INSERT INTO channel_videos VALUES ($1, $2, $3, $3, $4, $5, 600, false, NULL, 100)",
        "video-#{suffix}", "Video #{suffix}", Time.utc - index.hours, "channel-#{suffix}", "Author #{suffix}")
    end
    first, notifications, count = Invidious::User::Users.get_grouped_subscription_feed(user, user.subscriptions, 1, 1)
    expect(first).to be_empty
    expect(notifications.map(&.id)).to eq(["video-a"])
    expect(count).to eq(1)
    second, notifications, count = Invidious::User::Users.get_grouped_subscription_feed(user, user.subscriptions, 1, 2)
    expect(second.map(&.id)).to eq(["video-b"])
    expect(notifications).to be_empty
    expect(count).to eq(1)
    last, notifications, count = Invidious::User::Users.get_grouped_subscription_feed(user, user.subscriptions, 1, Int32::MAX)
    expect(last).to be_empty
    expect(notifications).to be_empty
    expect(count).to eq(0)
  end

  it "returns an empty notifications-only feed when there are no notifications" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user(Preferences.from_json(%({"notifications_only":true})))
    Invidious::Database::Users.insert(user)
    PG_DB.exec("INSERT INTO channel_videos VALUES ('video-a', 'A', now(), now(), 'channel-a', 'Author', 600, false, NULL, 100)")
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT * FROM channel_videos")
    videos, notifications, count = Invidious::User::Users.get_subscription_feed(user)
    expect(videos).to be_empty
    expect(notifications).to be_empty
    expect(count).to eq(0)
  end

  it "recognizes newly identified Shorts in stale views and preserves the flag across refreshes" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user(Preferences.from_json(%({"shorts_threshold":60})))
    Invidious::Database::Users.insert(user)
    PG_DB.exec("INSERT INTO channel_videos VALUES ('short', 'Upload', now(), now(), 'channel-a', 'Author', 0, false, NULL, 100)")
    PG_DB.exec("INSERT INTO channel_videos VALUES ('regular', 'Upload', now() - interval '1 hour', now(), 'channel-a', 'Author', 650, false, NULL, 100)")
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT * FROM channel_videos")

    short = Invidious::Database::ChannelVideos.select(["short"]).first
    short.is_short = true
    expect(Invidious::Database::ChannelVideos.insert(short).feed_updated?).to be_true
    expect(Invidious::User::Users.get_subscription_feed(user, 1)[0].map(&.id)).to eq(["regular"])

    short.is_short = false
    short.length_seconds = 130
    Invidious::Database::ChannelVideos.insert(short, with_premiere_timestamp: true)
    stored = Invidious::Database::ChannelVideos.select(["short"]).first
    expect(stored.is_short).to be_true
    expect(stored.length_seconds).to eq(130)
    expect(Invidious::User::Users.get_subscription_feed(user)[0].map(&.id)).to eq(["regular"])
    expect(Invidious::User::Users.get_trending_subscription_feed(user).map(&.id)).to eq(["regular"])
    query = Invidious::Search::Query.new(HTTP::Params.parse("q=Upload"), Invidious::Search::Query::Type::Subscriptions)
    expect(Invidious::Search::Processors.subscriptions(query, user).map(&.id)).to eq(["regular"])

    user.preferences = Preferences.from_json(%({"shorts_threshold":0}))
    expect(Invidious::User::Users.get_subscription_feed(user)[0].map(&.id)).to eq(["short", "regular"])
  end

  it "backfills Shorts from the channel tab without inventing dates or durations" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    Invidious::Database::Users.insert(user)
    PG_DB.exec("INSERT INTO channel_videos VALUES ('older', 'Upload', now(), now(), 'channel-a', 'Author', 130, false, NULL, 100)")
    original = Invidious::Database::ChannelVideos.select(["older"]).first
    Invidious::Database::ChannelVideos.mark_shorts("channel-b", ["older"])
    expect(Invidious::Database::ChannelVideos.select(["older"]).first.is_short).to be_false
    Invidious::Database::ChannelVideos.mark_shorts("channel-a", ["older", "missing"])
    rows = Invidious::Database::ChannelVideos.select(["older", "missing"])
    expect(rows.size).to eq(1)
    expect(rows.first.is_short).to be_true
    expect(rows.first.published).to eq(original.published)
    expect(rows.first.length_seconds).to eq(130)
    expect(PG_DB.query_one("SELECT feed_needs_update FROM users WHERE email = $1", user.email, as: Bool)).to be_true
  end

  it "filters before pagination and latest selection across groups, fallback and notifications" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user(Preferences.from_json(%({"shorts_threshold":300})))
    user.notifications = ["short", "brief", "regular"]
    Invidious::Database::Users.insert(user)
    PG_DB.exec(<<-SQL)
      INSERT INTO channel_videos VALUES
        ('short', 'Short', now(), now(), 'channel-a', 'Author', 0, false, NULL, 100, true),
        ('brief', 'Brief', now() - interval '1 minute', now(), 'channel-a', 'Author', 300, false, NULL, 100, false),
        ('cached', 'Cached', now() - interval '2 minutes', now(), 'channel-a', 'Author', 0, false, NULL, 100, false),
        ('regular', 'Regular', now() - interval '3 minutes', now(), 'channel-a', 'Author', 301, false, NULL, 100, false),
        ('unknown', 'Unknown', now() - interval '4 minutes', now(), 'channel-b', 'Author', 0, false, NULL, 100, false),
        ('live', 'Live', now() - interval '5 minutes', now(), 'channel-b', 'Author', 0, true, NULL, 100, false),
        ('premiere', 'Premiere', now() - interval '6 minutes', now(), 'channel-b', 'Author', 0, false, now() + interval '1 day', 100, false)
      SQL
    PG_DB.exec(%(INSERT INTO videos VALUES ('cached', '{"lengthSeconds":112}', now())))

    # No materialized view yet, so the feed must use the channel table.
    videos, notifications, count = Invidious::User::Users.get_subscription_feed(user)
    expect(videos.map(&.id)).to eq(["unknown", "live", "premiere"])
    expect(notifications.map(&.id)).to eq(["regular"])
    expect(count).to eq(4)
    first = Invidious::User::Users.get_grouped_subscription_feed(user, ["channel-a"], 1)
    expect(first[1].map(&.id)).to eq(["regular"])
    expect(Invidious::User::Users.get_grouped_subscription_feed(user, ["channel-a"], 1, 2)[2]).to eq(0)

    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT * FROM channel_videos")
    user.preferences = Preferences.from_json(%({"latest_only":true,"unseen_only":true,"shorts_threshold":300}))
    user.watched = ["unknown"]
    videos, notifications, count = Invidious::User::Users.get_subscription_feed(user)
    expect(videos.map(&.id)).to eq(["live"])
    expect(notifications.map(&.id)).to eq(["regular"])
    expect(count).to eq(2)
    expect(Invidious::User::Users.get_grouped_subscription_feed(user, ["channel-a"])[1].map(&.id)).to eq(["regular"])

    user.preferences = Preferences.from_json(%({"notifications_only":true,"shorts_threshold":300}))
    expect(Invidious::User::Users.get_subscription_feed(user)[1].map(&.id)).to eq(["regular"])
    expect(Invidious::User::Users.get_grouped_subscription_feed(user, ["channel-a"])[1].map(&.id)).to eq(["regular"])
  end
end

private def recommendation_test_item(index : Int32, channel_index : Int32 = index)
  Invidious::Recommendations::Video.new(
    id: "v#{index.to_s.rjust(10, '0')}", title: "Video #{index}", author: "Author #{channel_index}",
    ucid: "UC#{channel_index.to_s.rjust(22, '0')}", published_unix: (Time.utc - 1.day).to_unix,
    length_seconds_value: 600)
end

private def recommendation_test_embedding(index : Int32, axis : Int32 = 0)
  vector = Array(Float32).new(384, 0_f32)
  vector[axis] = 1_f32
  Invidious::Database::VideoEmbeddings.upsert(recommendation_test_item(index).id, "test", vector)
end

module Invidious::Recommendations::Discovery
  # Run queued refreshes synchronously so eviction assertions need no sleeps.
  def self.with_full_cache(&)
    entries, queue, started = @@entries, @@queue, @@started
    @@entries = Hash(String, Entry).new
    @@queue = ::Channel(Proc(Nil)).new(1)
    @@started = true
    128.times { |i| @@entries[i.to_s] = Entry.new(Time.utc - 1.hour, Videos.new) }
    begin
      yield @@entries
    ensure
      @@entries, @@queue, @@started = entries, queue, started
    end
  end

  def self.refresh(key)
    cached(key) { Videos.new }
    select
    when task = @@queue.receive
      task.call
    else
      raise "No discovery refresh queued"
    end
  end
end

Spectator.describe "Recommendation discovery persistence" do
  before_each { reset_review_database }

  it "evicts the first entry only when adding a new key at capacity" do
    cache = Invidious::Recommendations::Discovery
    cache.with_full_cache do |entries|
      stale = entries["127"]
      cache.refresh("127")
      expect(entries["127"]).not_to eq(stale)
      expect(entries.has_key?("0")).to be_true
      cache.refresh("new")
      expect(entries.has_key?("0")).to be_false
      expect(entries.has_key?("new")).to be_true
      expect(entries.size).to eq(128)
    end
  end

  it "migrates prior channel-removal choices to hard blocks without affecting boosts" do
    migrator = Invidious::Database::Migrator.new(PG_DB)
    migrator.migrate
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version = 17")
    PG_DB.exec("INSERT INTO recommendation_feedback VALUES ('test', 'demote', 'channel', 'blocked', now()), ('test', 'boost', 'channel', 'boosted', now())")
    migrator.migrate
    feedback = Invidious::Database::RecommendationFeedback.select("test")
    expect(feedback.map(&.action).sort!).to eq(["block", "boost"])
    expect(migrator.pending_migrations?).to be_false
  end

  it "queues cached, related and channel discoveries and preserves better canonical metadata" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    cached = recommendation_test_item(1)
    related = recommendation_test_item(2)
    Invidious::Database::RecommendationCaches.upsert("test", "fingerprint", [cached])
    Invidious::Database::VideoRecommendations.upsert("source", [related])
    channel = recommendation_test_item(3)
    PG_DB.exec("INSERT INTO channel_videos VALUES ($1, $2, now(), now(), $3, $4, 600, false, NULL, 100)", channel.id, channel.title, channel.ucid, channel.author)
    Invidious::Database::RecommendationCandidates.sync_sources
    expect(Invidious::Database::VideoEmbeddings.select_pending(10).map(&.video_id).sort!).to eq([cached.id, related.id, channel.id])
    incomplete = cached
    incomplete.ucid = ""
    incomplete.published_unix = nil
    Invidious::Database::RecommendationCandidates.upsert([incomplete])
    repaired = Invidious::Database::RecommendationCandidates.repair([incomplete]).first
    expect(repaired.ucid).to eq(cached.ucid)
    expect(repaired.published_unix).to eq(cached.published_unix)
    expect(Invidious::Database::RecommendationCandidates.select([cached.id]).first.title).to eq(cached.title)
    pending = Invidious::Database::VideoEmbeddings.select_pending(10).first
    vector = Array(Float32).new(384, 0_f32)
    vector[0] = 1_f32
    Invidious::Database::VideoEmbeddings.upsert(pending.video_id, Digest::MD5.hexdigest(pending.text), vector)
    expect(Invidious::Database::VideoEmbeddings.select_pending(10).map(&.video_id)).not_to contain(pending.video_id)
  end

  it "requeues unchanged text and excludes vectors from an earlier embedding model" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    embeddings = Invidious::Database::VideoEmbeddings
    Invidious::Database::RecommendationCandidates.upsert([recommendation_test_item(1)])
    item = embeddings.select_pending(1).first
    digest = Digest::MD5.hexdigest(item.text)
    embeddings.upsert(item.video_id, digest, Array(Float32).new(384, 1_f32))
    expect(embeddings.select_pending(1)).to be_empty
    model = CONFIG.embedder_model
    begin
      CONFIG.embedder_model = "another-384-dimensional-model"
      expect(embeddings.select_pending(1).map(&.video_id)).to eq([item.video_id])
      expect(embeddings.count).to eq(0_i64)
    ensure
      CONFIG.embedder_model = model
    end
    PG_DB.exec("UPDATE video_embeddings SET text_fingerprint = $1", digest)
    expect(embeddings.select_pending(1).map(&.video_id)).to eq([item.video_id])
    expect(embeddings.count_for_video_ids([item.video_id])).to eq(0_i64)
  end

  it "drops the unused vector index when migrating" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    indexes = PG_DB.query_all("SELECT indexname FROM pg_indexes WHERE tablename = 'video_embeddings'", as: String)
    expect(indexes).to eq(["video_embeddings_pkey"])
  end

  it "retrieves eligible neighbors even when subscriptions, old videos, shorts and blocks dominate similarity" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    seed = recommendation_test_item(100)
    Invidious::Database::RecommendationSeeds.upsert("test", seed.id, seed.title, nil, nil, watched_seconds: 500, completion: 0.9)
    recommendation_test_embedding(100)
    items = (0...85).map { |i| recommendation_test_item(i, i < 70 ? 0 : i) }
    old = items[70]
    old.published_unix = (Time.utc - 100.days).to_unix
    items[70] = old
    short = items[71]
    short.length_seconds_value = 30
    items[71] = short
    unknown = items[72]
    unknown.ucid = ""
    items[72] = unknown
    Invidious::Database::RecommendationCandidates.upsert(items)
    items.each_with_index { |_, i| recommendation_test_embedding(i) }
    excluded = [items[73].id]
    channels = [items[0].ucid, items[74].ucid]
    neighbors = Invidious::Database::VideoEmbeddings.select_nearest("test", excluded, 6, channels, 60)
    expect(neighbors.size).to eq(6)
    expect(neighbors.map(&.video_id).all? { |id| items[75..84].map(&.id).includes?(id) }).to be_true
  end

  it "reserves semantic retrieval capacity for separate watched interests" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    [100, 101].each_with_index do |i, axis|
      seed = recommendation_test_item(i)
      Invidious::Database::RecommendationSeeds.upsert("test", seed.id, seed.title, nil, nil)
      recommendation_test_embedding(i, axis)
    end
    items = (0...10).map { |i| recommendation_test_item(i) }
    Invidious::Database::RecommendationCandidates.upsert(items)
    items.each_with_index { |_, i| recommendation_test_embedding(i, i < 5 ? 0 : 1) }
    neighbors = Invidious::Database::VideoEmbeddings.select_nearest("test", [] of String, 4)
    expect(neighbors.size).to eq(4)
    expect(neighbors.map(&.profile).uniq!.sort!).to eq([0, 1])
  end

  it "stores independent mode generations and keeps older page ordering after refresh" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    items = (0...100).map { |i| recommendation_test_item(i) }
    first = Invidious::Database::RecommendationCaches.upsert("test", "one", items, "balanced", 20)
    explore = Invidious::Database::RecommendationCaches.upsert("test", "two", items.reverse, "explore", 20)
    Invidious::Database::RecommendationCaches.upsert("test", "three", items.reverse, "balanced", 20)
    original = Invidious::Database::RecommendationCaches.select_generation("test", first, "balanced", 20).not_nil!
    expect(paginate_items(original.items, 2, 20).map(&.id)).to eq(items[20...40].map(&.id))
    expect(Invidious::Database::RecommendationCaches.select("test", "explore").not_nil!.generation).to eq(explore)
    expect(Invidious::Database::RecommendationCaches.select_generation("other", first, "balanced", 20)).to be_nil
    expect(Invidious::Database::RecommendationCaches.select_generation("test", first, "explore", 20)).to be_nil
    expect(Invidious::Database::RecommendationCaches.select_generation("test", first, "balanced", 40)).to be_nil
    Invidious::Database::RecommendationImpressions.record("test", items.first(20).map(&.id))
    expect(Invidious::Database::RecommendationImpressions.select_recent("test")).to eq(items.first(20).map(&.id).to_set)
    Invidious::Database::RecommendationCaches.clear("test")
    expect(Invidious::Database::RecommendationCaches.select_generation("test", first, "balanced", 20)).to be_nil
    expect(Invidious::Database::RecommendationImpressions.select_recent("test")).to be_empty
  end

  it "keeps channel preferences mutually exclusive and accumulates completion without losing stronger watches" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    feedback = Invidious::Database::RecommendationFeedback
    feedback.set_channel_preference("test", "channel", "boost")
    feedback.set_channel_preference("test", "channel", "block")
    feedback.set_channel_preference("test", "channel", "demote")
    expect(feedback.select("test").map(&.action)).to eq(["demote"])
    feedback.clear_channel_preference("test", "channel")
    expect(feedback.select("test")).to be_empty
    seeds = Invidious::Database::RecommendationSeeds
    seeds.upsert("test", "video", "Title", nil, nil, watched_seconds: 500, completion: 0.9)
    seeds.upsert("test", "video", "Title", nil, nil, watched_seconds: 20, completion: 0.1)
    expect(seeds.select_recent("test").first.watched_seconds).to eq(500)
    expect(seeds.select_recent("test").first.completion).to eq(0.9)
  end
end

Spectator.describe "Saved recommendation eligibility" do
  before_each { reset_review_database }

  it "filters non-English videos and gaming independently on saved pages, including videos without genre tags" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    items = [
      {"LAAL SENUR | लाल सेनूर | SANJANA PANDEY | NEW BHOJPURI MOVIE 2026", "B4U Bhojpuri", 8313},
      {"Cómo cocinar las mejores patatas", "Creator", 7200},
      {"How I built a house in MINECRAFT", "Creator", 900},
      {"Just getting started", "ExampleGaming", 900},
      {"A day in the sun", "Creator", 7200},
      {"Final round", "Creator", 7200},
      {"A surprise", "Creator", 900},
      {"Film analysis and review", "Movie Club", 4000},
      {"Full movie trailer", "Movie Club", 180},
      {"Game 7 highlights", "Sports", 600},
      {"Mountain hike", "Trails", 9000},
      {"The long road home | Full movie", "Creator", 8313},
      {"Cooking with friends", "Creator", 900},
      {"A new Bhojpuri movie", "Creator", 8313},
      {"How to make bread | 手作りパン", "Creator", 720},
      {"La mejor receta para hacer pan", "Creator", 700},
    ].map_with_index do |(title, author, seconds), i|
      item = recommendation_test_item(i)
      item.title = title
      item.author = author
      item.length_seconds_value = seconds
      item.source = %w[catalog history semantic boosted trending popular explore_search][i % 7]
      item.metadata_source = "youtube_gaming" if i == 4
      item
    end
    Invidious::Database::RecommendationCandidates.upsert(items)
    PG_DB.exec(%(UPDATE recommendation_candidates SET item = item || '{"genre":"Gaming"}' WHERE video_id=$1), items[5].id)
    PG_DB.exec(%(UPDATE recommendation_candidates SET item = item || '{"keywords":"walkthrough, Roblox"}' WHERE video_id=$1), items[6].id)
    # An older saved card can lack the catalog's newer gaming label.
    items[4] = recommendation_test_item(4)
    # Auto captions indicate the language even when a title is translated.
    (2..12).each do |i|
      tracks = [{kind: "asr", languageCode: i == 12 ? "es" : "en-US"}]
      info = {captions: {playerCaptionsTracklistRenderer: {captionTracks: tracks}}}
      PG_DB.exec("INSERT INTO videos VALUES ($1, $2, now())", items[i].id, info.to_json)
    end
    # No captions or category, just an English title.
    english = recommendation_test_item(16)
    english.title = "What is in the box"
    items << english
    {false, true}.each do |gaming|
      {false, true}.each do |english_only|
        user.preferences.for_you_hide_gaming = gaming
        user.preferences.for_you_english_only = english_only
        page = items.dup
        Invidious::Recommendations.filter_eligible!(page, user, [] of Invidious::Database::RecommendationFeedbackRecord)
        expected = items.first(english_only ? 0 : 2)
        expected.concat(items[2..6]) unless gaming
        expected.concat(items[7..11])
        expected.concat(items[12...-1]) unless english_only
        expected << english
        expect(page.map(&.id)).to eq(expected.map(&.id))
      end
    end
  end

  it "hard-blocks channels and enforces history opt-out on saved pages" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    items = (0...6).map { |i| recommendation_test_item(i) }
    user = review_user
    user.subscriptions = [items[1].ucid]
    user.watched = [items[2].id]
    Invidious::Database::RecommendationFeedback.set_channel_preference(user.email, items[3].ucid, "block")
    Invidious::Recommendations.filter_eligible!(items, user, Invidious::Database::RecommendationFeedback.select(user.email))
    expect(items.map(&.id)).to eq([0, 4, 5].map { |i| recommendation_test_item(i).id })
    user.preferences.use_watch_history_for_recommendations = false
    item = items[0]
    item.source = "history"
    items[0] = item
    item = items[1]
    item.source = "semantic"
    items[1] = item
    item = items[2]
    item.source = "trending"
    items[2] = item
    Invidious::Recommendations.filter_eligible!(items, user, [] of Invidious::Database::RecommendationFeedbackRecord)
    expect(items.map(&.source)).to eq(["trending"])
  end
end

Spectator.describe "Semantic creator diversity" do
  before_each { reset_review_database }

  it "selects one neighbor per creator before applying the result limit" do
    Invidious::Database::Migrator.new(PG_DB).migrate
    seed = recommendation_test_item(100)
    Invidious::Database::RecommendationSeeds.upsert("test", seed.id, seed.title, nil, nil)
    recommendation_test_embedding(100)
    items = (0...40).map { |i| recommendation_test_item(i, i < 30 ? 0 : i) }
    Invidious::Database::RecommendationCandidates.upsert(items)
    items.each_with_index { |_, i| recommendation_test_embedding(i) }
    neighbors = Invidious::Database::VideoEmbeddings.select_nearest("test", [] of String, 6)
    expect(neighbors.size).to eq(6)
    expect(neighbors.map(&.channel_id).uniq!.size).to eq(6)
  end
end

module Invidious::Recommendations
  def self.review_discovery_mix(user, cards, mode)
    seeds = Invidious::Database::RecommendationSeeds.select_recent(user.email)
    profiles = Invidious::Database::VideoEmbeddings.taste_profiles(user.email)
    candidates = cards.to_h { |card| {card.item.id, card} }
    score_candidates!(candidates, user, seeds, profiles, [] of String, [] of Invidious::Database::RecommendationFeedbackRecord, mode)
    mix_pages(candidates.values.sort_by! { |c| -c.score }, 10, Hash(String, Bool).new(false), mode)
  end

  def self.review_discovery_queries(user)
    seeds = Invidious::Database::RecommendationSeeds.select_recent(user.email)
    merge_unique_queries(discovery_queries(seeds), subscription_discovery_queries(user, 4))
  end
end

# Stop periodic workers after one pass. Keep actual fibers, queries and writes,
# replacing only upstream calls.
class ReviewCycleDone < Exception
end

module ReviewSingleCycle
  def sleep(interval : Time::Span)
    raise ReviewCycleDone.new
  end
end

class Invidious::Jobs::RefreshFeedsJob
  include ReviewSingleCycle
end

class Invidious::Jobs::RefreshChannelsJob
  include ReviewSingleCycle
end

module Invidious::Channels::Channels
  def self.fetch_channel(ucid : String, pull_all_videos : Bool, stats : FetchChannelStats)
    InvidiousChannel.new({id: ucid, author: "refreshed #{ucid}", updated: Time.utc, deleted: false, subscribed: nil})
  end
end

class Invidious::Jobs::SubscribeToFeedsJob
  include ReviewSingleCycle
  getter requested = [] of String
  getter peak = 0
  @active = 0

  def subscribe_pubsub(topic, key)
    @active += 1
    @peak = {@peak, @active}.max
    Fiber.yield
    @active -= 1
    @requested << topic
    HTTP::Client::Response.new(204)
  end
end

class Invidious::Jobs::PullPopularVideosJob
  include ReviewSingleCycle
end

class Invidious::Jobs::StatisticsRefreshJob
  include ReviewSingleCycle
end

class Invidious::Jobs::RefreshRecentViewsJob
  include ReviewSingleCycle

  def get_video(id, refresh)
    Video.new({id: id, updated: Time.utc, info: JSON.parse(%({"views":123})).as_h})
  end
end

class Invidious::Jobs::NotificationJob
  getter tick = ::Channel(Nil).new
  getter resume = ::Channel(Nil).new

  def sleep(interval : Time::Span)
    tick.send(nil)
    resume.receive
  end

  def wait_for_tick
    select
    when tick.receive
    when timeout(5.seconds)
      raise "Notification worker did not finish a cycle"
    end
  end
end

Spectator.describe "Background refresh workers" do
  it "retries a failed notification batch without repeating successful deliveries or losing later channels" do
    reset_review_database
    Invidious::Database::Migrator.new(PG_DB).migrate
    user = review_user
    user.subscriptions << "channel-c"
    Invidious::Database::Users.insert(user)
    PG_DB.exec("ALTER TABLE users ADD CONSTRAINT fail_once CHECK (NOT ('second' = ANY(notifications)))")
    incoming = Channel(VideoNotification).new
    connections = Channel({Bool, Channel(PQ::Notification)}).new
    job = Invidious::Jobs::NotificationJob.new(incoming, connections, URI.parse(ENV["INVIDIOUS_TEST_DATABASE_URL"]))
    spawn { job.begin }
    job.wait_for_tick
    {"channel-a" => "first", "channel-b" => "second", "channel-c" => "third"}.each do |channel, id|
      incoming.send(VideoNotification.new(id, channel, Time.utc))
    end
    job.resume.send(nil)
    job.wait_for_tick
    PG_DB.exec("ALTER TABLE users DROP CONSTRAINT fail_once")
    incoming.send(VideoNotification.new("new", "channel-b", Time.utc))
    job.resume.send(nil)
    job.wait_for_tick
    expect(Invidious::Database::Users.select_notifications(user).sort).to eq(%w[first new second third])
  end

  it "refreshes statistics, recent views and popular videos using configured job inputs" do
    reset_review_database
    Invidious::Database::Migrator.new(PG_DB).migrate
    Invidious::Database::Users.insert(review_user)
    PG_DB.exec("INSERT INTO channel_videos VALUES ('popular','Clip',now(),now(),'channel-a','Creator',600,false,NULL,0,false)")
    flags = {CONFIG.statistics_enabled, CONFIG.popular_enabled}
    begin
      CONFIG.statistics_enabled = CONFIG.popular_enabled = true
      software = {"name" => "test", "version" => "1", "branch" => "local"}
      expect { Invidious::Jobs::StatisticsRefreshJob.new(software).begin }.to raise_error(ReviewCycleDone)
      stats = Invidious::Jobs::StatisticsRefreshJob::STATISTICS
      expect(stats["software"]).to eq(software)
      expect(stats.dig("usage", "users", "total")).to eq(1_i64)
      expect { Invidious::Jobs::RefreshRecentViewsJob.new(batch_size: 1).begin }.to raise_error(ReviewCycleDone)
      expect { Invidious::Jobs::PullPopularVideosJob.new.begin }.to raise_error(ReviewCycleDone)
      popular = Invidious::Jobs::PullPopularVideosJob::POPULAR_VIDEOS.get
      expect(popular.map(&.id)).to eq(["popular"])
      expect(popular.first.views).to eq(123_i64)

      CONFIG.statistics_enabled = CONFIG.popular_enabled = false
      PG_DB.exec("DELETE FROM users")
      PG_DB.exec("DELETE FROM channel_videos")
      expect { Invidious::Jobs::StatisticsRefreshJob.new(software).begin }.to raise_error(ReviewCycleDone)
      expect { Invidious::Jobs::PullPopularVideosJob.new.begin }.to raise_error(ReviewCycleDone)
      expect(stats.dig("usage", "users", "total")).to eq(1_i64)
      expect(Invidious::Jobs::PullPopularVideosJob::POPULAR_VIDEOS.get.map(&.id)).to eq(["popular"])

      CONFIG.statistics_enabled = CONFIG.popular_enabled = true
      expect { Invidious::Jobs::StatisticsRefreshJob.new(software).begin }.to raise_error(ReviewCycleDone)
      expect { Invidious::Jobs::PullPopularVideosJob.new.begin }.to raise_error(ReviewCycleDone)
      expect(stats.dig("usage", "users", "total")).to eq(0_i64)
      expect(Invidious::Jobs::PullPopularVideosJob::POPULAR_VIDEOS.get).to be_empty
    ensure
      CONFIG.statistics_enabled, CONFIG.popular_enabled = flags
    end
  end

  it "processes more than one slot of channels, subscriptions and user feeds" do
    reset_review_database
    Invidious::Database::Migrator.new(PG_DB).migrate
    previous = {CONFIG.channel_threads, CONFIG.feed_threads, CONFIG.use_pubsub_feeds}
    begin
      CONFIG.channel_threads = 1
      CONFIG.feed_threads = 1
      CONFIG.use_pubsub_feeds = 1
      ids = %w[one two three]
      ids.each do |id|
        PG_DB.exec("INSERT INTO channels (id) VALUES ($1)", id)
        user = review_user
        user.email = "#{id}@example.test"
        user.feed_needs_update = true
        Invidious::Database::Users.insert(user)
      end
      subscriptions = Invidious::Jobs::SubscribeToFeedsJob.new(PG_DB, HMAC_KEY)
      expect { subscriptions.begin }.to raise_error(ReviewCycleDone)
      expect { Invidious::Jobs::RefreshChannelsJob.new.begin }.to raise_error(ReviewCycleDone)
      expect { Invidious::Jobs::RefreshFeedsJob.new(PG_DB).begin }.to raise_error(ReviewCycleDone)
      # Each cycle can still have its final worker running at the sleep boundary.
      deadline = Time.monotonic + 5.seconds
      while Time.monotonic < deadline
        break if subscriptions.requested.size == ids.size &&
                 PG_DB.query_one("SELECT count(*) FROM channels WHERE author IS NULL", as: Int64) == 0 &&
                 PG_DB.query_one("SELECT count(*) FROM users WHERE feed_needs_update", as: Int64) == 0
        sleep 10.milliseconds
      end
      expect(subscriptions.requested.sort).to eq(ids.sort)
      expect(subscriptions.peak).to eq(1)
      expect(PG_DB.query_all("SELECT author FROM channels ORDER BY id", as: String)).to eq(ids.sort.map { |id| "refreshed #{id}" })
      expect(PG_DB.query_one("SELECT count(*) FROM users WHERE NOT feed_needs_update", as: Int64)).to eq(3_i64)
    ensure
      CONFIG.channel_threads, CONFIG.feed_threads, CONFIG.use_pubsub_feeds = previous
    end
  end
end

Spectator.describe "Personalized recommendation data" do
  before_each do
    reset_review_database
    Invidious::Database::Migrator.new(PG_DB).migrate
  end

  it "prefers unfamiliar topics over a semantic match or unembedded repeats from other creators" do
    user = review_user
    seed = recommendation_test_item(100)
    Invidious::Database::RecommendationSeeds.upsert(user.email, seed.id, "Telescope assembly", nil, nil, ["astronomy"])
    recommendation_test_embedding(100)
    recommendation_test_embedding(0)
    recommendation_test_embedding(4, 1)
    titles = ["Observing the stars", "TELESCOPE lenses", "Astronomy tips", "Bread baking", "Ocean currents", "Baking basics"]
    {"balanced", "explore"}.each do |mode|
      cards = titles.map_with_index do |title, i|
        item = recommendation_test_item(i)
        item.title = title
        item.views = 1000000_i64 if i < 3
        item.views = 10000_i64 if i == 3
        Invidious::Recommendations::Candidate.new(item, i == 4 ? "semantic" : "catalog")
      end
      mixed = Invidious::Recommendations.review_discovery_mix(user, cards, mode)
      expect(mixed.first(2).map(&.item.title).sort!).to eq(["Bread baking", "Ocean currents"])
      expect(mixed.size).to eq(6)
      expect(mixed.find! { |card| card.item.title == "Baking basics" }.score_breakdown.diversity_penalty).to be < 0
    end
  end

  it "uses public topics to diversify opaque titles even without embeddings" do
    user = review_user
    Invidious::Database::RecommendationSeeds.upsert(user.email, "seed", "A day of sailing", nil, nil)
    cards = ["sailing", "ceramics", "ceramics", "marine biology"].map_with_index do |topic, i|
      Invidious::Recommendations::Candidate.new(recommendation_test_item(i), "topic", nil, topic)
    end
    mixed = Invidious::Recommendations.review_discovery_mix(user, cards, "explore")
    expect(mixed.first(2).map(&.seed_title.to_s).sort!).to eq(["ceramics", "marine biology"])
    expect(mixed.last.seed_title).to eq("sailing")
  end

  it "rotates catalog creators while honoring video and channel exclusions" do
    catalog = Invidious::Database::RecommendationCandidates
    items = (0...40).map { |i| recommendation_test_item(i) }
    catalog.upsert(items)
    sample = ->(rotation : String) {
      catalog.discover([items[0].id], [items[1].ucid], [] of String, 60, rotation, 12).map(&.id)
    }
    expect(sample.call("today").size).to eq(12)
    expect(sample.call("today")).to eq(sample.call("today"))
    expect(sample.call("today").sort).not_to eq(sample.call("refresh").sort)
    all = catalog.discover([items[0].id], [items[1].ucid], [] of String, 60)
    expect(all.map(&.id).sort!).to eq(items.skip(2).map(&.id))
  end

  it "preserves seed priority and drops duplicate topics when merging subscription searches" do
    user = review_user
    Invidious::Database::RecommendationSeeds.upsert(user.email, "seed", "Ocean currents", nil, nil)
    PG_DB.exec("INSERT INTO channel_videos (id, ucid, title) VALUES ('a','channel-a','Ocean currents'),('b','channel-b','Solar storms')")
    queries = Invidious::Recommendations.review_discovery_queries(user)
    expect(queries.map { |q| {q[:query], q[:seed_video_id], q[:seed_title]} }).to eq([
      {"ocean currents", "seed", "Ocean currents"}, {"solar storms", "", "Solar storms"},
    ])
  end

  it "loads ordered video metadata from both snapshots and saved feeds" do
    items = [recommendation_test_item(2), recommendation_test_item(1)]
    snapshots = Invidious::Database::VideoRecommendations
    feeds = Invidious::Database::RecommendationCaches
    snapshots.upsert("source", items)
    feeds.upsert("viewer", "hash", items)
    expect(snapshots.select(["source"]).first.recommendations.to_json).to eq(items.to_json)
    expect(feeds.select("viewer").not_nil!.items.to_json).to eq(items.to_json)
  end

  it "imports integer watch timestamps and falls back to now for missing or invalid values" do
    user = review_user
    before = Time.utc.to_unix
    Invidious::User::Import.from_invidious(user, <<-JSON)
      {"recommendation_history":[
        {"videoId":"known","watchedAt":1670000000},
        {"videoId":"missing"},{"videoId":"null","watchedAt":null},{"videoId":"invalid","watchedAt":"yesterday"}
      ]}
      JSON
    times = Invidious::Database::RecommendationSeeds.select_recent(user.email).to_h { |seed| {seed.video_id, seed.watched_at.to_unix} }
    expect(times["known"]).to eq(1670000000_i64)
    %w[missing null invalid].each do |id|
      expect((before..Time.utc.to_unix).includes?(times[id])).to be_true
    end
  end

  it "scrubs old catalog rows and prevents watch metadata from returning through any source" do
    card = recommendation_test_item(1)
    card.seed_video_id = "private-seed"
    card.seed_title = "private title"
    card.reason_text = "private explanation"
    card.source = "history"
    card.score_breakdown.seed_recency = 90
    catalog = Invidious::Database::RecommendationCandidates
    catalog.upsert([card])
    saved = catalog.select([card.id]).first
    expect(saved.seed_title).to be_nil
    expect(saved.score_breakdown.total).to eq(0)
    PG_DB.exec("UPDATE recommendation_candidates SET item=$1::jsonb", card.to_json)
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version=20")
    Invidious::Database::Migrator.new(PG_DB).migrate
    Invidious::Database::RecommendationCaches.upsert("z", "hash", [card])
    catalog.sync_sources
    expect(PG_DB.query_one("SELECT count(*) FROM recommendation_candidates WHERE item ?| ARRAY['source','seed_title','seed_video_id','reason_text','score_breakdown']", as: Int64)).to eq(0_i64)
    expect(Invidious::Database::RecommendationCaches.select("z").not_nil!.items.first.seed_title).to eq("private title")
  end

  it "uses enriched public metadata, searches local titles and rewards measured growth" do
    catalog = Invidious::Database::RecommendationCandidates
    items = (1..4).map { |i| recommendation_test_item(i, 1) }
    items.map! do |item|
      item.views = 250_i64
      item.title = "Building a telescope"
      item
    end
    catalog.upsert(items)
    a = items.first
    info = {"title" => a.title, "author" => a.author, "ucid" => a.ucid, "published" => a.published.to_rfc3339, "lengthSeconds" => 600,
            "views" => 3000, "description" => "A mirror", "genre" => "Science", "keywords" => ["astronomy"], "subCountText" => "1.5K"}
    PG_DB.exec("UPDATE recommendation_candidates SET first_observed=now()-interval '4 hours'")
    PG_DB.exec("INSERT INTO videos VALUES ($1, $2, now())", a.id, info.to_json)
    catalog.sync_sources
    pending = Invidious::Database::VideoEmbeddings.select_pending(10).find! { |x| x.video_id == a.id }
    expect(pending.text).to contain("Science")
    expect(pending.text).to contain("astronomy")
    expect(pending.text).to contain("A mirror")
    expect(catalog.creator_signals([a.id])[a.id]).to eq({true, true})
    rows = catalog.search(["telescope"], [a.id], [] of String, 60)
    expect(rows.size).to eq(3)
    expect(rows.first[0]).to eq(0)
    expect(catalog.discover([] of String, [] of String, [a.ucid], 60).size).to eq(2)
    expect(catalog.discover([] of String, [a.ucid], [] of String, 60)).to be_empty
  end

  it "limits inferred disinterest to visible repeats and lets it expire" do
    impressions = Invidious::Database::RecommendationImpressions
    id = recommendation_test_item(1).id
    impressions.visible("test", [id])
    impressions.record("test", [id])
    impressions.visible("test", [id])
    impressions.visible("test", [id])
    expect(impressions.ignored_penalties("test")).to be_empty
    PG_DB.exec("UPDATE recommendation_impressions SET visible_at=now()-interval '2 days'")
    impressions.record("test", [id])
    impressions.visible("test", [id])
    expect(impressions.ignored_penalties("test")[id]).to eq(4)
    expect(impressions.ignored_penalties("another")).to be_empty
    PG_DB.exec("UPDATE recommendation_impressions SET visible_at=now()-interval '8 days'")
    expect(impressions.ignored_penalties("test")).to be_empty
  end

  it "makes skipped interests reversible, excludes ignored watches and separates evergreen retrieval" do
    items = (0..40).map { |i| recommendation_test_item(i) }
    old = items.first
    old.published_unix = (Time.utc - 365.days).to_unix
    items[0] = old
    catalog = Invidious::Database::RecommendationCandidates
    catalog.upsert(items)
    items.each_with_index { |_, i| recommendation_test_embedding(i, i == 20 ? 1 : 0) }
    seeds = Invidious::Database::RecommendationSeeds
    feedback = Invidious::Database::RecommendationFeedback
    embeddings = Invidious::Database::VideoEmbeddings
    seeds.upsert("test", items[5].id, "Seed", nil, nil)
    feedback.set_video_preference("test", items[5].id, "ignore", true)
    expect(seeds.select_recent("test")).to be_empty
    expect(embeddings.taste_profiles("test")).to be_empty
    feedback.set_video_preference("test", items[5].id, "ignore", false)
    profiles = embeddings.taste_profiles("test")
    expect(profiles.size).to eq(1)
    expect(embeddings.calibration(profiles, [] of String, 60).median).to be_close(1.0, 0.01)
    expect(embeddings.select_nearest("test", [] of String, 3, evergreen: true).map(&.video_id)).to eq([old.id])
    ids = [items[1].id, items[20].id]
    feedback.set_video_preference("test", items[5].id, "less", true)
    expect(embeddings.topic_penalties("test", ids, false)).to eq({ids.first => 32})
    feedback.set_video_preference("test", items[5].id, "less", false)
    expect(embeddings.topic_penalties("test", ids, true)).to be_empty
    items[3..4].each { |item| seeds.upsert("test", item.id, item.title, nil, nil, watched_seconds: 60, completion: 0.1) }
    PG_DB.exec("UPDATE recommendation_seeds SET watched_at=now()-interval '2 days'")
    expect(embeddings.topic_penalties("test", ids, true)[ids.first]).to be > 0
    expect(embeddings.topic_penalties("test", ids, false)).to be_empty
  end
end

module Invidious::Database::RecommendationCandidates
  class_property review_fetches = 0

  def self.get_playable_video(id : String) : Video
    self.review_fetches += 1
    raise "Unavailable metadata"
  end
end

class Invidious::Jobs::EmbedVideosJob
  include ReviewSingleCycle

  private def request_embeddings(texts : Array(String)) : Array(Array(Float32))
    texts.map { Array.new(384, 1_f32) }
  end
end

private def await_locks(conn, count)
  deadline = Time.monotonic + 4.seconds
  loop do
    waiting = conn.query_one("SELECT count(*) FROM pg_locks WHERE NOT granted AND (transactionid=txid_current()::text::xid OR database=(SELECT oid FROM pg_database WHERE datname=current_database()) OR locktype='advisory')", as: Int64)
    break if waiting >= count
    raise "Only #{waiting} writers blocked" if Time.monotonic > deadline
    sleep 5.milliseconds
  end
end

# Both clients start against the same committed state.
private def race_writes(lock_sql, &write : Int32 ->)
  done = Channel(Exception?).new(2)
  PG_DB.transaction do |tx|
    tx.connection.exec(lock_sql)
    2.times do |i|
      spawn do
        begin
          write.call(i)
          done.send(nil)
        rescue ex
          done.send(ex)
        end
      end
    end
    await_locks(tx.connection, 2)
  end
  2.times do
    if error = done.receive
      raise error
    end
  end
end

Spectator.describe "Concurrent writes and worker recovery" do
  before_each do
    reset_review_database
    Invidious::Database::Migrator.new(PG_DB).migrate
  end

  it "does not acknowledge a feed update committed during a refresh" do
    user = review_user
    user.feed_needs_update = true
    Invidious::Database::Users.insert(user)
    view = "subscriptions_#{sha256(user.email)}"
    PG_DB.exec("CREATE MATERIALIZED VIEW #{view} AS #{Invidious::User::Users::MATERIALIZED_VIEW_SQL.call(user.email)}")
    PG_DB.transaction do |tx|
      tx.connection.exec("INSERT INTO channel_videos VALUES ('new','Upload',now(),now(),'channel-a','Author',600,false,NULL,1)")
      tx.connection.exec("UPDATE users SET feed_needs_update = true")
      expect { Invidious::Jobs::RefreshFeedsJob.new(PG_DB).begin }.to raise_error(ReviewCycleDone)
      await_locks(tx.connection, 1)
    end
    deadline = Time.monotonic + 3.seconds
    until PG_DB.query_one("SELECT NOT feed_needs_update FROM users", as: Bool)
      raise "refresh did not complete" if Time.monotonic > deadline
      sleep 10.milliseconds
    end
    expect(PG_DB.query_all("SELECT id FROM #{view}", as: String)).to eq(["new"])
  end

  it "keeps concurrent channel preferences exclusive" do
    db = Invidious::Database::RecommendationFeedback
    PG_DB.exec("CREATE FUNCTION hold_choice() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN PERFORM pg_advisory_xact_lock(72501); RETURN NEW; END'")
    PG_DB.exec("CREATE TRIGGER hold_choice BEFORE INSERT ON recommendation_feedback FOR EACH ROW EXECUTE FUNCTION hold_choice()")
    race_writes("SELECT pg_advisory_xact_lock(72501)") do |i|
      db.set_channel_preference("user", "channel", %w[boost block][i])
    end
    expect(db.select("user").size).to eq(1)
  end

  it "does not commit earlier import sections or duplicate lists after a failed playlist write" do
    user = review_user
    Invidious::Database::Users.insert(user)
    body = {subscriptions: ["added"], playlists: ["first", "second"].map { |title|
      {title: title, privacy: "Private", description: "", videos: ["web12345678"]}
    }}.to_json
    PG_DB.exec("ALTER TABLE playlists ADD CONSTRAINT fail_import CHECK (title <> 'second')")
    expect { Invidious::User::Import.from_invidious(user, body) }.to raise_error(PQ::PQError, /fail_import/)
    PG_DB.exec("ALTER TABLE playlists DROP CONSTRAINT fail_import")
    saved = Invidious::Database::Users.select(email: user.email).not_nil!
    Invidious::User::Import.from_invidious(saved, body)
    expect(Invidious::Database::Playlists.select_like_iv(user.email).map(&.title).sort!).to eq(%w[first second])
    expect(saved.subscriptions).to eq(user.subscriptions)
  end

  it "does not stall a healthy notification listener behind a full queue" do
    connections = Channel({Bool, Channel(PQ::Notification)}).new
    job = Invidious::Jobs::NotificationJob.new(Channel(VideoNotification).new, connections, URI.parse(ENV["INVIDIOUS_TEST_DATABASE_URL"]))
    spawn { job.begin }
    slow = Channel(PQ::Notification).new(1)
    fast = Channel(PQ::Notification).new(3)
    connections.send({true, slow})
    connections.send({true, fast})
    2.times { |i| PG_DB.exec("SELECT pg_notify('notifications', $1)", i.to_s) }
    2.times do |i|
      select
      when event = fast.receive
        expect(event.payload).to eq(i.to_s)
      when timeout(2.seconds)
        raise "Healthy reader stalled"
      end
    end
    expect(slow.closed?).to be_true
  end

  it "keeps membership unique when two stale subscription requests overlap" do
    user = review_user
    Invidious::Database::Users.insert(user)
    race_writes("SELECT * FROM users FOR UPDATE") { |_| Invidious::Database::Users.subscribe_channel(user, "added") }
    expect(Invidious::Database::Users.select(email: user.email).not_nil!.subscriptions.count("added")).to eq(1)
  end

  it "keeps Must Watch a subset of current subscriptions on generic and stale writes" do
    user = review_user
    Invidious::Database::Users.insert(user)
    groups = Invidious::Database::SubscriptionGroups
    groups.create(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)
    groups.add_channel(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH, "absent")
    expect(groups.members(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)).to be_empty
    Invidious::Database::Users.unsubscribe_channel(user, "channel-a")
    groups.save_must_watch(user, user.subscriptions)
    expect(groups.members(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)).to eq(["channel-b"])
  end

  it "distinguishes unavailable embedding metrics from an empty table" do
    db = Invidious::Database::VideoEmbeddings
    expect(db.count).to eq(0_i64)
    PG_DB.exec("DROP TABLE video_embeddings")
    expect(db.count).to be_nil
    expect(db.count_for_video_ids(["missing"])).to be_nil
  end

  it "reaches the retry delay after a channel scan error" do
    PG_DB.exec("DROP TABLE channels CASCADE")
    expect { Invidious::Jobs::RefreshChannelsJob.new.begin }.to raise_error(ReviewCycleDone)
  end

  it "reaches the retry delay after a feed scan error" do
    PG_DB.exec("DROP TABLE users CASCADE")
    expect { Invidious::Jobs::RefreshFeedsJob.new(PG_DB).begin }.to raise_error(ReviewCycleDone)
  end

  it "embeds later candidates despite a permanently rejected first item" do
    old = {CONFIG.embedder_batch_size, CONFIG.embedder_job_batch_limit}
    begin
      CONFIG.embedder_batch_size = CONFIG.embedder_job_batch_limit = 1
      first, second = recommendation_test_item(1), recommendation_test_item(2)
      Invidious::Database::RecommendationCandidates.upsert([first, second])
      PG_DB.exec("ALTER TABLE video_embeddings ADD CONSTRAINT reject_first CHECK (video_id <> '#{first.id}')")
      job = Invidious::Jobs::EmbedVideosJob.new
      2.times { expect { job.begin }.to raise_error(ReviewCycleDone) }
      expect(Invidious::Database::VideoEmbeddings.count_for_video_ids([second.id])).to eq(1_i64)
    ensure
      CONFIG.embedder_batch_size, CONFIG.embedder_job_batch_limit = old
    end
  end

  it "applies a pending migration once across explicit runners" do
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version=23")
    race_writes("LOCK TABLE playlists IN SHARE MODE") { |_| Invidious::Database::Migrator.new(PG_DB).migrate }
    expect(PG_DB.query_one("SELECT count(*) FROM invidious_migrations WHERE version=23", as: Int64)).to eq(1_i64)
  end

  it "retries a failed migration without reapplying earlier committed versions" do
    migrator = Invidious::Database::Migrator.new(PG_DB)
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version IN (22,23)")
    PG_DB.exec("ALTER TABLE invidious_migrations ADD CONSTRAINT fail_version CHECK (version <> 23)")
    expect { migrator.migrate }.to raise_error(PQ::PQError, /fail_version/)
    expect(PG_DB.query_all("SELECT version FROM invidious_migrations WHERE version >= 22", as: Int64)).to eq([22_i64])
    PG_DB.exec("ALTER TABLE invidious_migrations DROP CONSTRAINT fail_version")
    migrator.migrate
    expect(PG_DB.query_all("SELECT version FROM invidious_migrations WHERE version >= 22 ORDER BY version", as: Int64)).to eq([22_i64, 23_i64])
  end

  it "claims metadata repair once across replicas" do
    db = Invidious::Database::RecommendationCandidates
    item = recommendation_test_item(1)
    item.ucid = ""
    db.upsert([item])
    db.review_fetches = 0
    race_writes("LOCK TABLE recommendation_candidates IN SHARE MODE") { |_| db.repair_metadata(1) }
    expect(db.review_fetches).to eq(1)
  end

  it "does not search a removed membership still in a populated view" do
    user = review_user
    PG_DB.exec("INSERT INTO channel_videos VALUES ('old','Music',now(),now(),'channel-a','Author',600,false,NULL,1)")
    PG_DB.exec("CREATE MATERIALIZED VIEW subscriptions_#{sha256(user.email)} AS SELECT * FROM channel_videos")
    user.subscriptions = ["channel-b"]
    query = Invidious::Search::Query.new(HTTP::Params.parse("q=Music"), :subscriptions)
    expect(Invidious::Search::Processors.subscriptions(query, user)).to be_empty
  end
end
