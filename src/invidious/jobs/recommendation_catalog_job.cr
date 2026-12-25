class Invidious::Jobs::RecommendationCatalogJob < Invidious::Jobs::BaseJob
  # A sync reads every source in full, and most of them only change when
  # channels are refreshed, which happens every 30 minutes by default.
  SYNC_INTERVAL   = 30.minutes
  REPAIR_INTERVAL = 3.minutes

  @last_sync : Time? = nil

  def begin
    loop do
      sync_sources if sync_due?(Time.utc)

      begin
        Invidious::Database::RecommendationCandidates.repair_metadata
      rescue ex
        LOGGER.warn("RecommendationCatalogJob: metadata repair failed: #{ex.message}")
      end

      sleep REPAIR_INTERVAL
    end
  end

  def sync_due?(now : Time) : Bool
    last_sync = @last_sync
    last_sync.nil? || now - last_sync >= SYNC_INTERVAL
  end

  # A failed sync is not recorded, so the next cycle tries it again.
  private def sync_sources
    started = Time.utc
    Invidious::Database::RecommendationCandidates.sync_sources
    @last_sync = started
    LOGGER.debug("RecommendationCatalogJob: synced sources in #{(Time.utc - started).total_seconds.round(1)}s")
  rescue ex
    LOGGER.warn("RecommendationCatalogJob: sync failed: #{ex.message}")
  end
end
