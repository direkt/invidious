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

  def self.select_pending(limit : Int32, deferred = [] of String) : Array(PendingEmbedding)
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
  def parse_test_response(body)
    parse_embeddings(body)
  end

  property spec_embedder_down = false
  property spec_reject_batch = false
  getter spec_waited = Time::Span.zero

  def sleep(interval : Time::Span)
    @spec_waited = interval
    raise EmbedJobSpecDone.new
  end

  private def request_embeddings(texts : Array(String)) : Array(Array(Float32))
    raise "embedder down" if @spec_embedder_down
    if @spec_reject_batch && texts.size > 1
      return parse_embeddings({model: CONFIG.embedder_model, dim: 384, embeddings: [[1.0]]}.to_json)
    end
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
  it "rejects a different model even with the same vector dimension" do
    job = Invidious::Jobs::EmbedVideosJob.new
    vector = Array.new(384, 1.0)
    response = {model: CONFIG.embedder_model, dim: 384, embeddings: [vector]}
    expect(job.parse_test_response(response.to_json).first.size).to eq(384)
    expect { job.parse_test_response(response.merge({model: "other"}).to_json) }.to raise_error(Exception, /unexpected embedding model/)
    expect { job.parse_test_response(response.merge({dim: 128}).to_json) }.to raise_error(Exception, /unexpected embedding dimension/)
    expect { job.parse_test_response(response.merge({embeddings: [[1.0]]}).to_json) }.to raise_error(Exception, /invalid embedding length/)
  end

  it "isolates rejected batches instead of retrying the same head indefinitely" do
    db = Invidious::Database::VideoEmbeddings
    db.job_spec_queue = 2
    CONFIG.embedder_batch_size = 2
    job = Invidious::Jobs::EmbedVideosJob.new
    job.spec_reject_batch = true
    expect { job.begin }.to raise_error(EmbedJobSpecDone)
    expect(db.job_spec_queue).to eq(0)
  end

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
