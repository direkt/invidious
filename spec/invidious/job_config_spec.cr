require "../config_helper"
require "../../src/invidious/routes/api/v1/authenticated"

module Invidious::Routes::API::V1::Authenticated
  CONNECTION_CHANNEL = nil
end

module Invidious::Helpers
  def self.create_notification_stream(env, topics, connection_channel : Nil)
    "unexpected stream"
  end
end

Spectator.describe Invidious::Jobs do
  it "rejects streams when there is no notification worker to receive them" do
    previous = CONFIG.jobs
    begin
      CONFIG.jobs = Invidious::Jobs::JobsConfig.from_yaml("notification: {enable: false}")
      request = HTTP::Request.new("GET", "/api/v1/auth/notifications")
      env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
      Invidious::Routes::API::V1::Authenticated.notifications(env)
      expect(env.response.status_code).to eq(503)
    ensure
      CONFIG.jobs = previous
    end
  end

  it "binds YAML settings to each registered job and defaults unspecified jobs to enabled" do
    previous = CONFIG.jobs
    cleanup = Invidious::Jobs::ClearExpiredItemsJob.new
    catalog = Invidious::Jobs::RecommendationCatalogJob.new
    begin
      CONFIG.jobs = Config.from_yaml(<<-YAML).jobs
        jobs:
          clear_expired_items:
            enable: false
        YAML
      Invidious::Jobs.register(cleanup)
      Invidious::Jobs.register(catalog)
      expect(cleanup.cfg.enable).to be_false
      expect(catalog.cfg.enable).to be_true
    ensure
      Invidious::Jobs::JOBS.delete(cleanup)
      Invidious::Jobs::JOBS.delete(catalog)
      CONFIG.jobs = previous
    end
  end
end
