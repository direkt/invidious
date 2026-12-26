require "../../config_helper"

# Configure HTTPS before the cookie module reads its startup settings.
initial_https = CONFIG.https_only
CONFIG.https_only = true
require "../../../src/invidious/user/cookies"
CONFIG.https_only = initial_https

Spectator.describe Invidious::User::Cookies do
  it "keeps Secure for HTTPS sessions and preferences after requests to an I2P alias" do
    previous = CONFIG.https_only
    begin
      CONFIG.https_only = true
      cookies = Invidious::User::Cookies
      prefs = Preferences.from_json("{}")
      expect(cookies.sid("example.org", "sid").secure).to be_true
      expect(cookies.prefs("alias.i2p", prefs).secure).to be_false
      expect(cookies.sid("example.org", "sid").secure).to be_true
      expect(cookies.sid("alias.i2p", "sid").secure).to be_false
      expect(cookies.prefs("example.org", prefs).secure).to be_true
    ensure
      CONFIG.https_only = previous
    end
  end
end
