require "../parsers_helper"
require "../config_helper"
require "../../src/invidious/user/user"
require "../../src/invidious/user/converters"
require "../../src/invidious/database/recommendations"
require "../../src/invidious/database/recommendation_candidates"
require "../../src/invidious/database/video_embeddings"
require "../../src/invidious/recommendations"
require "../../src/invidious/jobs/embed_videos_job"

# Stands in for the database calls the job makes.
module Invidious::Database::VideoEmbeddings
  class_property job_spec_fingerprint = ""
  class_property job_spec_queue = 0
  class_property job_spec_scans = 0

  def self.select_pending(limit : Int32) : Array(PendingEmbedding)
    self.job_spec_scans += 1
    Array.new({limit, job_spec_queue}.min) { |i| PendingEmbedding.new("video-#{i}", "text") }
  end

  def self.upsert(video_id : String, text_fingerprint : String, embedding : Array(Float32))
    self.job_spec_fingerprint = text_fingerprint
    self.job_spec_queue -= 1
  end

  def self.count : Int64
    0_i64
  end
end

class EmbedJobSpecDone < Exception
end

# Replaces the wait and the HTTP call.
class Invidious::Jobs::EmbedVideosJob
  property spec_embedder_down = false
  getter spec_waited = Time::Span.zero

  def sleep(interval : Time::Span)
    @spec_waited = interval
    raise EmbedJobSpecDone.new
  end

  private def request_embeddings(texts : Array(String)) : Array(Array(Float32))
    raise "embedder down" if @spec_embedder_down
    texts.map { [1_f32] }
  end
end

# Runs one cycle. Returns the wait, the queue scans and the videos left.
private def run_embed_job(queue, embedder_down = false)
  db = Invidious::Database::VideoEmbeddings
  db.job_spec_fingerprint = ""
  db.job_spec_queue = queue
  db.job_spec_scans = 0
  CONFIG.embedder_job_batch_limit = 4
  CONFIG.embedder_batch_size = 2
  job = Invidious::Jobs::EmbedVideosJob.new
  job.spec_embedder_down = embedder_down
  begin
    job.begin
  rescue EmbedJobSpecDone
  end
  {job.spec_waited, db.job_spec_scans, db.job_spec_queue}
end

Spectator.describe Invidious::Jobs::EmbedVideosJob do
  it "stores the same MD5 fingerprint as the database pending query" do
    run_embed_job(1)
    expect(Invidious::Database::VideoEmbeddings.job_spec_fingerprint).to eq("1cb251ec0d568de6a929b520c4aed8d1")
  end

  it "waits ten minutes when the queue is empty" do
    expect(run_embed_job(0)).to eq({10.minutes, 1, 0})
  end

  it "does not scan again once a short batch has emptied the queue" do
    expect(run_embed_job(1)).to eq({10.minutes, 1, 0})
    expect(run_embed_job(3)).to eq({10.minutes, 2, 0})
  end

  it "continues soon when a backlog remains" do
    expect(run_embed_job(9)).to eq({30.seconds, 2, 5})
  end

  it "retries after two minutes when the embedder is down" do
    expect(run_embed_job(1, embedder_down: true)).to eq({2.minutes, 1, 1})
  end
end
