class Invidious::Jobs::RecommendationCatalogJob < Invidious::Jobs::BaseJob
  def begin
    loop do
      begin
        Invidious::Database::RecommendationCandidates.sync_sources
        Invidious::Database::RecommendationCandidates.repair_metadata
      rescue ex
        LOGGER.warn("RecommendationCatalogJob: #{ex.message}")
      end
      sleep 3.minutes
    end
  end
end
