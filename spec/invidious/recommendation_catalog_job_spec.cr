require "../parsers_helper"
require "yaml"
require "../../src/invidious/jobs/base_job"
require "../../src/invidious/jobs/recommendation_catalog_job"

# Stands in for the database calls the job makes.
module Invidious::Database::RecommendationCandidates
  class_property job_spec_syncs = 0
  class_property job_spec_repairs = 0
  class_property job_spec_sync_failures = 0

  def self.sync_sources
    self.job_spec_syncs += 1
    raise "sync failed" if job_spec_syncs <= job_spec_sync_failures
  end

  def self.repair_metadata
    self.job_spec_repairs += 1
  end
end

class CatalogJobSpecDone < Exception
end

# Replaces the wait, and moves the last sync into the past instead.
class Invidious::Jobs::RecommendationCatalogJob
  property spec_cycles = 0
  property spec_elapsed = Time::Span.zero

  def sleep(interval : Time::Span)
    @spec_cycles -= 1
    raise CatalogJobSpecDone.new if @spec_cycles == 0
    @last_sync = @last_sync.try(&.-(@spec_elapsed))
  end
end

private def run_catalog_job(cycles, elapsed, failures = 0)
  db = Invidious::Database::RecommendationCandidates
  db.job_spec_syncs = db.job_spec_repairs = 0
  db.job_spec_sync_failures = failures
  job = Invidious::Jobs::RecommendationCatalogJob.new
  job.spec_cycles = cycles
  job.spec_elapsed = elapsed
  begin
    job.begin
  rescue CatalogJobSpecDone
  end
  {db.job_spec_syncs, db.job_spec_repairs}
end

Spectator.describe Invidious::Jobs::RecommendationCatalogJob do
  it "syncs once per half hour while repairing every cycle" do
    expect(run_catalog_job(10, 3.minutes)).to eq({1, 10})
    expect(run_catalog_job(12, 3.minutes)).to eq({2, 12})
  end

  it "retries a failed sync on the next cycle without skipping repairs" do
    expect(run_catalog_job(3, 3.minutes, failures: 1)).to eq({2, 3})
  end
end
