require "../spec_helper"
require "../../src/invidious/jobs/base_job"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config"

TEST_CONFIG = Config.from_yaml(<<-YAML)
  default_user_preferences:
    sponsor_block_categories:
      - sponsor
      - intro
      - poi_highlight
  YAML

EXAMPLE_CONFIG = Config.from_yaml(File.read("config/config.example.yml"))

Spectator.describe "Config default sponsor block settings" do
  it "sets sponsor_block_categories in default preferences" do
    expect(TEST_CONFIG.default_user_preferences.sponsor_block_categories).to eq([
      "sponsor",
      "intro",
      "poi_highlight",
    ])
  end

  it "defaults to documented sponsor block categories" do
    expect(EXAMPLE_CONFIG.default_user_preferences.sponsor_block_categories).to eq([
      "sponsor",
      "intro",
      "outro",
      "interaction",
      "selfpromo",
      "music_offtopic",
      "preview",
    ])
  end
end
