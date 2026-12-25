require "../../spec_helper"
require "http/params"
require "../../../src/invidious/jobs/base_job"
require "../../../src/invidious/jobs.cr"
require "../../../src/invidious/jobs/*"
require "../../../src/invidious/config"
CONFIG             = Config.from_yaml(File.read("config/config.example.yml"))
MAX_ITEMS_PER_PAGE = 1500

require "../../../src/invidious/user/preferences"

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
