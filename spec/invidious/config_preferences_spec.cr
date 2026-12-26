require "../config_helper"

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

Spectator.describe Config do
  it "distinguishes a proxy blocklist from the global switch" do
    previous = CONFIG.disable_proxy
    begin
      CONFIG.disable_proxy = ["livestreams"]
      expect(CONFIG.disabled?("livestreams")).to be_true
      expect(CONFIG.disabled?("dash")).to be_false
      CONFIG.disable_proxy = true
      expect(CONFIG.disabled?("dash")).to be_true
    ensure
      CONFIG.disable_proxy = previous
    end
  end
end
