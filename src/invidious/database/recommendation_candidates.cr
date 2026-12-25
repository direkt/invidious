require "./recommendations"

module Invidious::Database::RecommendationCandidates
  extend self

  # Keep metadata from every discovery source, even when a video is not selected
  # for today's feed. Incomplete entries are repaired by the background worker.
  def upsert(items : Array(Invidious::Recommendations::Video))
    return if items.empty?
    ingest_sql("SELECT value AS item FROM jsonb_array_elements($1::jsonb)", items.to_json)
  end

  def sync_sources
    ingest_sql(<<-SQL)
      SELECT jsonb_build_object(
        'id', id, 'title', title, 'author', author, 'ucid', ucid,
        'published_unix', EXTRACT(EPOCH FROM published)::bigint,
        'length_seconds', length_seconds, 'live_now', live_now, 'views', views,
        'metadata_source', 'channel_catalog'
      ) AS item FROM channel_videos
      UNION ALL
      SELECT jsonb_build_object(
        'id', id, 'title', info::jsonb->>'title', 'author', info::jsonb->>'author', 'ucid', info::jsonb->>'ucid',
        'published_unix', EXTRACT(EPOCH FROM (info::jsonb->>'published')::timestamptz)::bigint,
        'length_seconds', (info::jsonb->>'lengthSeconds')::integer,
        'live_now', info::jsonb->>'videoType' = 'Livestream', 'views', (info::jsonb->>'views')::bigint,
        'metadata_source', 'video_catalog'
      ) AS item FROM videos
      UNION ALL
      SELECT item FROM video_recommendations,
        LATERAL jsonb_array_elements(recommendations::jsonb) AS item
      UNION ALL
      SELECT item || jsonb_build_object('_catalog_priority', 20) FROM recommendation_feeds,
        LATERAL jsonb_array_elements(items::jsonb) AS item
      SQL
  end

  private def ingest_sql(source : String, *args)
    PG_DB.exec(<<-SQL, *args)
      WITH sources AS (#{source}),
      normalized AS (
        SELECT item, item->>'id' AS video_id,
          COALESCE(item->>'ucid', '') AS ucid,
          to_timestamp((item->>'published_unix')::bigint) AS published,
          COALESCE((item->>'length_seconds')::integer, 0) AS length_seconds,
          COALESCE((item->>'live_now')::boolean, false) AS live_now,
          COALESCE((item->>'_catalog_priority')::integer, 0) AS hydration_priority,
          (CASE WHEN item->>'ucid' ~ '^UC[A-Za-z0-9_-]{22}$' THEN 4 ELSE 0 END +
           CASE WHEN item->>'published_unix' IS NOT NULL THEN 2 ELSE 0 END +
           CASE WHEN (item->>'length_seconds')::integer > 0 OR (item->>'live_now')::boolean THEN 1 ELSE 0 END) AS quality
        FROM sources
        WHERE item->>'id' ~ '^[A-Za-z0-9_-]{11}$' AND COALESCE(item->>'title', '') <> ''
      ), best AS (
        SELECT DISTINCT ON (video_id) * FROM normalized
        ORDER BY video_id, quality DESC, hydration_priority DESC, published DESC NULLS LAST, item::text
      )
      INSERT INTO recommendation_candidates (video_id, item, ucid, published, length_seconds, live_now, quality, hydration_priority)
        SELECT video_id, item, ucid, published, length_seconds, live_now, quality, hydration_priority FROM best
      ON CONFLICT (video_id) DO UPDATE SET
        item = EXCLUDED.item, ucid = EXCLUDED.ucid, published = EXCLUDED.published,
        length_seconds = EXCLUDED.length_seconds, live_now = EXCLUDED.live_now,
        quality = EXCLUDED.quality, updated = now(),
        hydration_priority = GREATEST(recommendation_candidates.hydration_priority, EXCLUDED.hydration_priority)
      WHERE EXCLUDED.quality >= recommendation_candidates.quality
        AND (EXCLUDED.hydration_priority > recommendation_candidates.hydration_priority OR
          (recommendation_candidates.ucid, recommendation_candidates.published,
           recommendation_candidates.length_seconds, recommendation_candidates.live_now,
           recommendation_candidates.item->>'title', recommendation_candidates.item->>'author')
          IS DISTINCT FROM (EXCLUDED.ucid, EXCLUDED.published, EXCLUDED.length_seconds,
           EXCLUDED.live_now, EXCLUDED.item->>'title', EXCLUDED.item->>'author'))
      SQL
  end

  def select(video_ids : Array(String)) : Array(Invidious::Recommendations::Video)
    return [] of Invidious::Recommendations::Video if video_ids.empty?
    PG_DB.query_all("SELECT item::text FROM recommendation_candidates WHERE video_id = ANY($1)", video_ids, as: String)
      .map { |item| Invidious::Recommendations::Video.from_json(item) }
  end

  def repair_metadata(limit = 4)
    ids = PG_DB.query_all(<<-SQL, limit, as: String)
      SELECT video_id FROM recommendation_candidates rc
      WHERE quality < 7 AND next_hydration <= now()
      ORDER BY hydration_priority DESC, updated DESC, video_id LIMIT $1
      SQL
    ids.each do |video_id|
      # Back off unavailable/deleted videos; a broken upload must not monopolize
      # every worker cycle or hold up a page request.
      PG_DB.exec("UPDATE recommendation_candidates SET next_hydration = now() + interval '1 day' WHERE video_id = $1", video_id)
      begin
        video = get_video(video_id)
        item = Invidious::Recommendations::Video.new(
          id: video.id, title: video.title, author: video.author, ucid: video.ucid,
          published_unix: video.published.to_unix, length_seconds_value: video.length_seconds,
          views: video.views, live_now: video.live_now, metadata_source: "repaired_metadata")
        upsert([item])
      rescue ex
        LOGGER.warn("recommendation_candidates.metadata_repair failed for #{video_id}: #{ex.message}")
      end
    end
  end

  # Canonical metadata takes precedence over incomplete related-video snapshots.
  def repair(items : Array(Invidious::Recommendations::Video)) : Array(Invidious::Recommendations::Video)
    lookup = self.select(items.map(&.id)).to_h { |item| {item.id, item} }
    items.map do |item|
      canonical = lookup[item.id]?
      if canonical && (item.ucid.empty? || !item.ucid.matches?(/^UC[A-Za-z0-9_-]{22}$/) || !item.metadata_complete?)
        item.ucid = canonical.ucid
        item.author = canonical.author
        item.published_unix = canonical.published_unix
        item.length_seconds_value = canonical.length_seconds_value
        item.live_now = canonical.live_now
        item.metadata_source = canonical.metadata_source
      end
      item
    end
  end
end
