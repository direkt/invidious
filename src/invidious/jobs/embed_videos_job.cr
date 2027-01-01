require "digest/md5"

class Invidious::Jobs::EmbedVideosJob < Invidious::Jobs::BaseJob
  # Background worker: embeds the shared discovery catalog and watch seeds,
  # including search/trending candidates outside channel_videos, and pushes them
  # through the embedder sidecar in batches.

  # Finding pending videos scans the whole catalog, so once the queue is empty,
  # wait a while. New uploads only reach the catalog every 30 minutes anyway.
  IDLE_SLEEP_SECONDS  = 600
  ERROR_SLEEP_SECONDS = 120

  private class RejectedBatch < Exception
  end

  @deferred = {} of String => Time

  def begin
    loop do
      cycle_started = Time.utc
      total_embedded = 0
      total_skipped = 0
      embedder_errors = 0
      queue_empty = false
      cycle_target = CONFIG.embedder_job_batch_limit.clamp(1, 10_000)
      batch_size = CONFIG.embedder_batch_size.clamp(1, 64)
      @deferred.reject! { |_, deadline| deadline <= Time.utc }

      begin
        while total_embedded + total_skipped < cycle_target
          remaining = cycle_target - total_embedded - total_skipped
          take = {remaining, batch_size}.min
          pending = Invidious::Database::VideoEmbeddings.select_pending(take, @deferred.keys)
          queue_empty = pending.size < take
          break if pending.empty?

          begin
            embeddings = fetch_batch(pending.map(&.text))
          rescue ex
            embedder_errors += 1
            LOGGER.warn("EmbedVideosJob: embedder call failed: #{ex.message}")
            break
          end

          pending.each_with_index do |entry, index|
            vector = embeddings[index]
            if vector.empty?
              @deferred[entry.video_id] = Time.utc + 1.hour
              total_skipped += 1
              next
            end
            fingerprint = Digest::MD5.hexdigest(entry.text)
            begin
              Invidious::Database::VideoEmbeddings.upsert(entry.video_id, fingerprint, vector)
              total_embedded += 1
            rescue ex
              @deferred[entry.video_id] = Time.utc + 1.hour
              LOGGER.warn("EmbedVideosJob: upsert failed for #{entry.video_id}: #{ex.message}")
              total_skipped += 1
            end
          end

          break if queue_empty
        end
      rescue ex
        LOGGER.warn("EmbedVideosJob: cycle aborted: #{ex.message}")
      end

      if total_embedded > 0 || embedder_errors > 0
        total_count = Invidious::Database::VideoEmbeddings.count || "unavailable"
        elapsed = (Time.utc - cycle_started).total_seconds.round(1)
        LOGGER.info("EmbedVideosJob: embedded=#{total_embedded} skipped=#{total_skipped} errors=#{embedder_errors} total_stored=#{total_count} elapsed=#{elapsed}s")
      end

      sleep_seconds = if embedder_errors > 0
                        ERROR_SLEEP_SECONDS
                      elsif queue_empty || total_embedded == 0
                        IDLE_SLEEP_SECONDS
                      else
                        CONFIG.embedder_job_interval.clamp(5, 3600)
                      end
      sleep sleep_seconds.seconds
    end
  end

  # Only split input-specific failures. Network or model errors still back
  # off the entire worker instead of multiplying calls to an unhealthy service.
  private def fetch_batch(texts : Array(String)) : Array(Array(Float32))
    rows = request_embeddings(texts)
    raise RejectedBatch.new("wrong number of vectors") if rows.size != texts.size
    rows
  rescue ex : RejectedBatch
    if texts.size == 1
      LOGGER.warn("EmbedVideosJob: deferring rejected input: #{ex.message}")
      return [[] of Float32]
    end
    middle = texts.size // 2
    fetch_batch(texts[0, middle]) + fetch_batch(texts[middle..])
  end

  private def request_embeddings(texts : Array(String)) : Array(Array(Float32))
    url = CONFIG.embedder_url.to_s
    raise "embedder_url not configured" if url.empty?

    uri = URI.parse(url)
    client = HTTP::Client.new(uri)
    client.connect_timeout = 5.seconds
    client.read_timeout = 60.seconds

    headers = HTTP::Headers.new
    headers["Content-Type"] = "application/json"
    unless CONFIG.embedder_auth_token.empty?
      headers["Authorization"] = "Bearer #{CONFIG.embedder_auth_token}"
    end

    body = {texts: texts}.to_json
    response = begin
      client.post("/embed", headers: headers, body: body)
    ensure
      client.close
    end

    if {400, 413, 422}.includes?(response.status_code)
      raise RejectedBatch.new("embedder returned #{response.status_code}")
    end
    unless response.status_code == 200
      raise "embedder returned #{response.status_code}: #{response.body[0, 200]}"
    end

    parse_embeddings(response.body)
  end

  private def parse_embeddings(body : String)
    parsed = JSON.parse(body)
    raise "unexpected embedding model" unless parsed["model"]?.try(&.as_s?) == CONFIG.embedder_model
    raise "unexpected embedding dimension" unless parsed["dim"]?.try(&.as_i?) == 384
    embeddings_any = parsed["embeddings"]?
    raise "embedder response missing 'embeddings'" unless embeddings_any

    embeddings_any.as_a.map do |row|
      raise RejectedBatch.new("invalid embedding length") unless row.as_a?.try(&.size) == 384
      row.as_a.map(&.as_f.to_f32)
    end
  end
end
