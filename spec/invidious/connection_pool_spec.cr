require "../config_helper"
require "http_proxy"
require "../../src/invidious/yt_backend/socks_proxy"
require "../../src/invidious/yt_backend/connection_pool"

Spectator.describe "HTTP pool retries" do
  it "keeps the retried YouTube client under pool ownership" do
    youtube = YoutubeConnectionPool.new(URI.parse("http://localhost"), capacity: 1)
    attempts = 0
    retried = youtube.client do |client|
      attempts += 1
      raise IO::Error.new if attempts == 1
      client
    end

    expect(youtube.pool.is_available?(retried)).to be_true
    youtube.pool.delete(retried)
    expect(youtube.pool.stats.open_connections).to eq(0)
  end

  it "keeps the retried companion under pool ownership" do
    previous = CONFIG.invidious_companion
    CONFIG.invidious_companion = [Config::CompanionConfig.from_yaml("private_url: http://localhost")]
    companions = CompanionConnectionPool.new(capacity: 1)
    attempts = 0
    retried = companions.client do |wrapper|
      attempts += 1
      raise IO::Error.new if attempts == 1
      wrapper
    end

    expect(companions.pool.is_available?(retried)).to be_true
    companions.pool.delete(retried)
    expect(companions.pool.stats.open_connections).to eq(0)
  ensure
    CONFIG.invidious_companion = previous if previous
  end

  it "returns the slot if installing a proxy on a reused client fails" do
    youtube = YoutubeConnectionPool.new(URI.parse("http://localhost"), capacity: 1)
    youtube.client { |_| nil }
    previous = CONFIG.http_proxy
    begin
      CONFIG.http_proxy = HTTPProxyConfig.from_yaml("type: invalid\nhost: localhost\nport: 80")
      expect { youtube.client { |_| nil } }.to raise_error(Exception, /Invalid http_proxy.type/)
    ensure
      CONFIG.http_proxy = previous
    end
    expect(youtube.pool.stats.idle_connections).to eq(1)
  end
end
