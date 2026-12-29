require "../spec_helper"
require "../config_helper"
require "../../src/invidious/user/user"
require "../../src/invidious/user/converters"
require "../../src/invidious/database/recommendations"
require "../../src/invidious/database/recommendation_candidates"
require "../../src/invidious/database/video_embeddings"
require "../../src/invidious/recommendations"

Spectator.describe Invidious::Recommendations do
  describe Invidious::Recommendations::ScoreBreakdown do
    it "persists compound score updates" do
      breakdown = Invidious::Recommendations::ScoreBreakdown.new

      breakdown.cooccurrence += 24
      breakdown.seed_recency += 80

      expect(breakdown.cooccurrence).to eq(24)
      expect(breakdown.seed_recency).to eq(80)
      expect(breakdown.total).to eq(104)
    end
  end

  describe ".history_pool_limit" do
    it "always reserves the requested discovery capacity" do
      expect(Invidious::Recommendations.history_pool_limit(72)).to eq(1128)
      expect(Invidious::Recommendations.history_pool_limit(400)).to eq(800)
      expect(Invidious::Recommendations.history_pool_limit(500)).to eq(700)
      expect(Invidious::Recommendations.history_pool_limit(1500)).to eq(0)
    end
  end

  describe ".within_feed_age_limit?" do
    it "accepts only videos published within the last 90 days" do
      now = Time.utc(2026, 7, 12)

      expect(Invidious::Recommendations.within_feed_age_limit?(now - 89.days, now)).to be_true
      expect(Invidious::Recommendations.within_feed_age_limit?(now - 90.days, now)).to be_true
      expect(Invidious::Recommendations.within_feed_age_limit?(now - 91.days, now)).to be_false
      expect(Invidious::Recommendations.within_feed_age_limit?(nil, now)).to be_false
    end
  end

  describe ".reject_subscribed!" do
    it "removes every video from a subscribed channel" do
      items = [
        Invidious::Recommendations::Video.new("video-a", "A", "Subscribed", "channel-a"),
        Invidious::Recommendations::Video.new("video-b", "B", "New creator", "channel-b"),
        Invidious::Recommendations::Video.new("video-c", "C", "Subscribed", "channel-a"),
      ]

      Invidious::Recommendations.reject_subscribed!(items, ["channel-a"])

      expect(items.map(&.id)).to eq(["video-b"])
    end
  end

  describe ".recommendation_source_counts" do
    it "groups cached recommendations by source and labels missing sources" do
      items = [
        Invidious::Recommendations::Video.new("video-a", "A", "One", "channel-a", source: "semantic"),
        Invidious::Recommendations::Video.new("video-b", "B", "Two", "channel-b", source: "semantic"),
        Invidious::Recommendations::Video.new("video-c", "C", "Three", "channel-c"),
      ]

      counts = Invidious::Recommendations.recommendation_source_counts(items)

      expect(counts).to eq({"semantic" => 2, "unknown" => 1})
    end
  end
end

Spectator.describe "Recommendation page mixing and taste profiles" do
  it "falls back to interest matches when no independent picks or searches are available" do
    history = (0...60).map do |i|
      Invidious::Recommendations::Candidate.new(Invidious::Recommendations::Video.new("history-#{i}", "History", "Author", "history-channel-#{i}"), "history")
    end
    discovery = (0...80).map do |i|
      Invidious::Recommendations::Candidate.new(Invidious::Recommendations::Video.new("discovery-#{i}", "Discovery", "Author", "discovery-channel-#{i}"), "semantic")
    end
    mixed = Invidious::Recommendations.mix_pages(history + discovery, 20, Hash(String, Bool).new(false), "explore")
    mixed.first(80).each_slice(20) do |page|
      expect(page.count { |candidate| candidate.source == "semantic" }).to eq(19)
    end
    expect(mixed.map(&.item.id).uniq!.size).to eq(140)
  end

  it "fills scarce-source and partial pages without duplicates or lost candidates" do
    {"familiar", "balanced", "explore"}.each do |mode|
      (0..15).each do |history_count|
        (0..15).each do |discovery_count|
          candidates = (0...history_count + discovery_count).map do |i|
            Invidious::Recommendations::Candidate.new(
              Invidious::Recommendations::Video.new("video-#{i}", "Title", "Author", "channel-#{i}"), i < history_count ? "history" : "semantic")
          end
          mixed = Invidious::Recommendations.mix_pages(candidates, 7, Hash(String, Bool).new(false), mode)
          expect(mixed.map(&.item.id).sort!).to eq(candidates.map(&.item.id).sort!)
        end
      end
    end
  end

  it "keeps unrelated interests in separate vectors rather than their midpoint" do
    now = Time.utc
    samples = [
      Invidious::Recommendations::Taste::Sample.new([1.0, 0.0], now, 300, 1.0),
      Invidious::Recommendations::Taste::Sample.new([0.0, 1.0], now - 1.hour, 60, 0.2),
      Invidious::Recommendations::Taste::Sample.new([0.98, 0.02], now - 2.hours, 200, 0.8),
    ]
    profiles = Invidious::Recommendations::Taste.profiles(samples, now)
    expect(profiles.size).to eq(2)
    expect(profiles.any? { |profile| profile.vector[0] > 0.99 }).to be_true
    expect(profiles.any? { |profile| profile.vector[1] > 0.99 }).to be_true
  end

  it "weights completed and recent watches more strongly and ignores zero vectors" do
    now = Time.utc
    taste = Invidious::Recommendations::Taste
    expect(taste.watch_weight(now, 300, 1.0, now)).to be > taste.watch_weight(now, 20, 0.05, now)
    expect(taste.watch_weight(now, 300, 1.0, now)).to be > taste.watch_weight(now - 28.days, 300, 1.0, now)
    expect(taste.profiles([Invidious::Recommendations::Taste::Sample.new([0.0, 0.0], now, 60, 1.0)], now)).to be_empty
  end
end

private def fingerprint_user(subscriptions = ["UCaaaaaaaaaaaaaaaaaaaaaa"])
  Invidious::User.new({
    updated:           Time.utc,
    notifications:     [] of String,
    subscriptions:     subscriptions,
    email:             "fingerprint@example.test",
    preferences:       Preferences.from_json("{}"),
    password:          nil,
    token:             "test-token",
    watched:           [] of String,
    feed_needs_update: false,
  })
end

Spectator.describe "Recommendation cache freshness" do
  it "keys the cache on settings and feedback, not on watch history" do
    user = fingerprint_user
    feedback = [] of Invidious::Database::RecommendationFeedbackRecord
    base = Invidious::Recommendations.cache_fingerprint(user, feedback, "balanced")

    # Pure: no database access, identical inputs give identical keys. Watch
    # history is not an input, so recording a watch can't invalidate the page
    # the viewer returns to.
    expect(Invidious::Recommendations.cache_fingerprint(user, feedback, "balanced")).to eq(base)
    user.watched << "dQw4w9WgXcQ"
    expect(Invidious::Recommendations.cache_fingerprint(user, feedback, "balanced")).to eq(base)
    expect(Invidious::Recommendations.cache_fingerprint(user, feedback, "explore")).not_to eq(base)
    expect(Invidious::Recommendations.cache_fingerprint(fingerprint_user(["UCbbbbbbbbbbbbbbbbbbbbbb"]), feedback, "balanced")).not_to eq(base)

    hidden = Invidious::Database::RecommendationFeedbackRecord.new(
      "fingerprint@example.test", "hide", "video", "dQw4w9WgXcQ", Time.utc)
    expect(Invidious::Recommendations.cache_fingerprint(user, [hidden], "balanced")).not_to eq(base)
  end

  it "rebuilds the feed when a For You filter changes" do
    user = fingerprint_user
    feedback = [] of Invidious::Database::RecommendationFeedbackRecord
    fingerprints = [false, true].flat_map do |english_only|
      [false, true].map do |gaming|
        user.preferences.for_you_hide_gaming = gaming
        user.preferences.for_you_english_only = english_only
        Invidious::Recommendations.cache_fingerprint(user, feedback, "explore")
      end
    end
    expect(fingerprints.uniq.size).to eq(4)
  end

  it "backs off failed metadata repairs exponentially up to 30 days" do
    backoff = ->(n : Int32) { Invidious::Database::RecommendationCandidates.hydration_backoff(n) }
    expect([0, 1, 2, 3, 4, 5, 6, 7, 1000].map { |n| backoff.call(n).days }).to eq([1, 1, 2, 4, 8, 16, 30, 30, 30])
  end
end

private def ranked_cards(source : String, size : Int32, score = 40)
  Array.new(size) do |i|
    item = Invidious::Recommendations::Video.new("#{source}#{i}", "Title", "Creator", "#{source}-creator#{i}")
    candidate = Invidious::Recommendations::Candidate.new(item, source, nil, "topic-#{i % 4}")
    candidate.score_breakdown.freshness = score
    candidate
  end
end

Spectator.describe "Personalized page selection" do
  it "applies the requested four-way split on every full page even if regional cards score higher" do
    {
      "familiar" => [70, 20, 7, 3],
      "balanced" => [35, 20, 5, 40],
      "explore"  => [4, 4, 2, 90],
    }.each do |mode, expected|
      sources = ["history", "semantic", "explore_search", "trending"]
      cards = sources.reverse.flat_map { |source| ranked_cards(source, 180, source == "trending" ? 90 : 45) }
      mixed = Invidious::Recommendations.mix_pages(cards, 100, Hash(String, Bool).new(false), mode, 200)
      expect(mixed.size).to eq(200)
      mixed.each_slice(100) do |page|
        expect(sources.map { |source| page.count { |c| c.source == source } }).to eq(expected)
      end
    end
  end

  it "reserves space for independent picks even when history scores much higher" do
    sources = ["history", "semantic", "explore_search", "trending"]
    cards = sources.flat_map { |source| ranked_cards(source, 65, source == "trending" ? 50 : 90) }
    mixed = Invidious::Recommendations.mix_pages(cards, 72, Hash(String, Bool).new(false), "balanced", 72)
    expect(sources.map { |source| mixed.count { |c| c.source == source } }).to eq([25, 14, 4, 29])
  end

  it "rotates public topics across the day and at the same time tomorrow" do
    now = Time.utc(2026, 7, 12, 12)
    queries = Invidious::Recommendations.exploration_queries(now)
    expect(queries.uniq.size).to eq(8)
    expect(Invidious::Recommendations.exploration_queries(now + 15.minutes)).to eq(queries)
    expect(queries & Invidious::Recommendations.exploration_queries(now + 6.hours)).to be_empty
    expect(queries & Invidious::Recommendations.exploration_queries(now + 1.day)).to be_empty
  end

  it "reserves 65 discovery slots on a 72-video Explore page and rounds up on short pages" do
    general = Invidious::Recommendations::Shelf::General
    expect(Invidious::Recommendations.page_targets(72, "explore")[general]).to eq(65)
    (1..100).each do |size|
      targets = Invidious::Recommendations.page_targets(size, "explore")
      expect(targets[general]).to eq((size * 9 + 9) // 10)
      expect(targets.values.sum).to eq(size)
    end
  end

  it "leads Explore with independent picks and spreads them through the page" do
    cards = ranked_cards("history", 40, 100) + ranked_cards("catalog", 40, 20)
    mixed = Invidious::Recommendations.mix_pages(cards, 20, Hash(String, Bool).new(false), "explore", 40)
    expect(mixed.first.source).to eq("catalog")
    mixed.each_slice(10) do |group|
      expect(group.count { |card| card.source == "catalog" }).to eq(9)
    end
  end

  it "relaxes a repeated topic on the next page and admits boosted creators only once per page" do
    cards = ranked_cards("history", 12)
    cards.each_with_index do |c, i|
      item = c.item
      item.ucid = "repeat" if i < 3
      c.item = item
      c.seed_video_id = "one-seed"
      c.score_breakdown.feedback = 35 if i < 3
      cards[i] = c
    end
    mixed = Invidious::Recommendations.mix_pages(cards, 5, Hash(String, Bool).new(false), "balanced")
    expect(mixed.count { |c| c.item.ucid == "repeat" }).to eq(2)
    mixed.first(10).each_slice(5) do |page|
      expect(page.map(&.item.ucid).uniq!.size).to eq(5)
      expect(page.first.score_breakdown.diversity_penalty).to eq(0)
      expect(page.last.score_breakdown.diversity_penalty).to be < 0
    end
  end

  it "weights time windows separately and keeps a binge from burying a long-term interest" do
    now = Time.utc
    watches = Array.new(48) { Invidious::Recommendations::Taste::Sample.new([1.0, 0.0, 0.0], now, 300, 1.0) }
    watches << Invidious::Recommendations::Taste::Sample.new([0.0, 1.0, 0.0], now - 15.days, 300, 1.0)
    watches << Invidious::Recommendations::Taste::Sample.new([0.0, 0.0, 1.0], now - 60.days, 300, 1.0)
    profiles = Invidious::Recommendations::Taste.profiles(watches, now)
    expect(profiles.map(&.weight.round(2))).to eq([0.35, 0.35, 0.2])
  end

  it "centers the semantic bonus on ordinary catalog scores, caps outliers and ignores recent partial plays as negatives" do
    taste = Invidious::Recommendations::Taste
    calibration = taste.calibrate(Array.new(94, 0.65) + Array.new(6, 0.72))
    expect(calibration.bonus(0.65)).to eq(0)
    expect(calibration.bonus(0.72)).to eq(40)
    expect(calibration.bonus(0.95)).to eq(60)
    expect(taste.abandoned?(Time.utc - 10.minutes, 60, 0.08)).to be_false
    expect(taste.abandoned?(Time.utc - 2.days, 60, 0.08)).to be_true
    expect(taste.abandoned?(Time.utc - 2.days, 0, 0.0)).to be_false
  end
end

module Invidious::Recommendations
  def self.probe_feed_lock(email, &)
    with_feed_lock(email, "balanced") { yield }
  end

  def self.retained_locks
    @@feed_locks.size
  end
end

Spectator.describe "Feed generation locks" do
  it "serializes waiters and releases the final user's key even on error" do
    feeds = Invidious::Recommendations
    entered = false
    finished = Channel(Nil).new
    before = feeds.retained_locks
    feeds.probe_feed_lock("viewer") do
      spawn do
        feeds.probe_feed_lock("viewer") { entered = true }
        finished.send(nil)
      end
      Fiber.yield
      expect(entered).to be_false
    end
    finished.receive
    expect(entered).to be_true
    expect { feeds.probe_feed_lock("failed") { raise "failed" } }.to raise_error(Exception, "failed")
    expect(feeds.retained_locks).to eq(before)
  end
end
