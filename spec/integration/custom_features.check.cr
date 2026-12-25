# Run explicitly against a disposable pgvector database named invidious_review:
# INVIDIOUS_TEST_DATABASE_URL=postgres://.../invidious_review crystal spec spec/integration/custom_features.check.cr
require "digest/md5"
require "../parsers_helper"
require "athena-negotiation"
require "../invidious/user/preferences_spec"
require "../../src/invidious/user/user"
require "../../src/invidious/user/converters"
require "../../src/invidious/user/users"
require "../../src/invidious/database/users"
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
    versions = Invidious::Database::Migrator.migrations.map { |migration| migration.new(PG_DB).version }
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
    expect(csp.split(';').find(&.strip.starts_with?("connect-src")).not_nil!).to contain("https://sponsor.ajay.app")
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

Spectator.describe "Recommendation discovery persistence" do
  before_each { reset_review_database }

  it "migrates prior channel-removal choices to hard blocks without affecting boosts" do
    migrator = Invidious::Database::Migrator.new(PG_DB)
    migrator.migrate
    PG_DB.exec("DELETE FROM invidious_migrations WHERE version = 17")
    PG_DB.exec("INSERT INTO recommendation_feedback VALUES ('test', 'demote', 'channel', 'blocked', now()), ('test', 'boost', 'channel', 'boosted', now())")
    migrator.migrate
    feedback = Invidious::Database::RecommendationFeedback.select("test")
    expect(feedback.map(&.action).sort).to eq(["block", "boost"])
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
    expect(Invidious::Database::VideoEmbeddings.select_pending(10).map(&.video_id).sort).to eq([cached.id, related.id, channel.id])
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
    expect(neighbors.map(&.profile).uniq.sort).to eq([0, 1])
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
    expect(neighbors.map(&.channel_id).uniq.size).to eq(6)
  end
end
