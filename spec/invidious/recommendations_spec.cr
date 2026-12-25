require "../spec_helper"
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
  it "preserves 65% exploration on each full page after diversity" do
    history = (0...60).map do |i|
      Invidious::Recommendations::Candidate.new(Invidious::Recommendations::Video.new("history-#{i}", "History", "Author", "history-channel-#{i}"), "history")
    end
    discovery = (0...80).map do |i|
      Invidious::Recommendations::Candidate.new(Invidious::Recommendations::Video.new("discovery-#{i}", "Discovery", "Author", "discovery-channel-#{i}"), "semantic")
    end
    mixed = Invidious::Recommendations.mix_pages(history + discovery, 20, Hash(String, Bool).new(false), "explore")
    mixed.first(100).each_slice(20) do |page|
      expect(page.count { |candidate| candidate.source == "semantic" }).to eq(13)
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
