require "../../config_helper"
require "../../../src/invidious/database/recommendations"

USER_PREFERENCES_CONFIG = Config.from_yaml(File.read("config/config.example.yml"))

Spectator.describe "Preferences sponsor block settings" do
  it "preserves selected sponsor block categories when parsing JSON" do
    payload = {
      "sponsor_block"            => true,
      "sponsor_block_auto_skip"  => true,
      "sponsor_block_categories" => ["sponsor", "intro", "preview"],
    }.to_json

    preferences = Preferences.from_json(payload)

    expect(preferences.sponsor_block).to be_true
    expect(preferences.sponsor_block_auto_skip).to be_true
    expect(preferences.sponsor_block_categories).to eq(["sponsor", "intro", "preview"])
  end

  it "uses configured defaults when sponsor block categories are omitted" do
    payload = {
      "sponsor_block"           => true,
      "sponsor_block_auto_skip" => true,
    }.to_json

    preferences = Preferences.from_json(payload)
    expect(preferences.sponsor_block_categories).to eq(USER_PREFERENCES_CONFIG.default_user_preferences.sponsor_block_categories)
  end

  it "round-trips sponsor block category selections through JSON" do
    payload = {
      "sponsor_block"            => true,
      "sponsor_block_auto_skip"  => true,
      "sponsor_block_categories" => ["sponsor", "outro", "selfpromo", "filler"],
    }.to_json

    preferences = Preferences.from_json(payload)

    serialized = preferences.to_json
    restored = Preferences.from_json(serialized)

    expect(restored.sponsor_block_categories).to eq(["sponsor", "outro", "selfpromo", "filler"])
  end
end

Spectator.describe "Content filter preferences" do
  it "writes channel and phrase lists as ordered string sequences in YAML and JSON" do
    preferences = Preferences.from_json(%({"blocked_channels":["Tom & Jerry","123"],"blocked_phrases":["true","A: B"]}))
    [Preferences.from_yaml(preferences.to_yaml), Preferences.from_json(preferences.to_json)].each do |restored|
      expect(restored.blocked_channels).to eq(["Tom & Jerry", "123"])
      expect(restored.blocked_phrases).to eq(["true", "A: B"])
    end
  end

  it "matches channel IDs, names and phrases across video and playlist results" do
    filters = Invidious::ContentFilters
    common = {id: "id", title: "Ocean tides", author: "Science", ucid: "UCchannel", length_seconds: 120, published: Time.utc}
    items = [
      ChannelVideo.new(common.merge(updated: Time.utc, live_now: false, premiere_timestamp: nil, views: nil, is_short: false)),
      SearchVideo.new(common.merge(views: 0_i64, description_html: "", premiere_timestamp: nil, author_verified: false, author_thumbnail: nil, badges: VideoBadges::None)),
      Invidious::Recommendations::Video.new(common[:id], common[:title], common[:author], common[:ucid]),
      SearchPlaylist.new(common.merge(video_count: 0, videos: [] of SearchPlaylistVideo, thumbnail: nil, author_verified: false)),
      PlaylistVideo.new(common.merge(plid: "PL", index: 0_i64, live_now: false)),
      MixVideo.new(common.merge(rdid: "RD", index: 0)),
    ]
    %w[ucchannel SCIENCE].each do |channel|
      rules = filters.compile(Preferences.from_json({blocked_channels: [channel]}.to_json))
      expect(filters.filter(items, rules)).to be_empty
    end
    expect(filters.filter(items, filters.compile(Preferences.from_json(%({"blocked_phrases":["TIDE"]}))))).to be_empty
    expect(filters.filter(items, filters.compile(Preferences.from_json(%({"blocked_channels":["Ocean"]}))))).to eq(items)
  end

  it "preserves literal punctuation through repeated JSON round trips" do
    preferences = Preferences.from_json({
      "blocked_channels" => ["Tom & Jerry", "<Channel>"],
      "blocked_phrases"  => ["A & B", "</textarea><script>"],
    }.to_json)

    3.times { preferences = Preferences.from_json(preferences.to_json) }

    expect(preferences.blocked_channels).to eq(["Tom & Jerry", "<Channel>"])
    expect(preferences.blocked_phrases).to eq(["A & B", "</textarea><script>"])
    rules = Invidious::ContentFilters.compile(preferences)
    expect(Invidious::ContentFilters.blocked?({"author" => "Tom & Jerry"}, rules)).to be_true
    expect(Invidious::ContentFilters.blocked?({"title" => "News about A & B"}, rules)).to be_true
  end

  it "truncates at a complete Unicode character within the byte limit" do
    value = "a" * 99 + "🎬"
    preferences = Preferences.from_json({"blocked_phrases" => [value]}.to_json)

    expect(preferences.blocked_phrases).to eq(["a" * 99])
    expect(preferences.blocked_phrases.first.valid_encoding?).to be_true
    expect(Preferences.from_json(preferences.to_json).blocked_phrases).to eq(preferences.blocked_phrases)
  end

  it "accepts newline-delimited JSON strings and YAML sequences" do
    preferences = Preferences.from_json({"blocked_phrases" => " A & B\nA & B\nC "}.to_json)
    expect(preferences.blocked_phrases).to eq(["A & B", "C"])
    expect(Preferences.from_yaml("blocked_channels: ['Tom & Jerry']").blocked_channels).to eq(["Tom & Jerry"])
  end
end
