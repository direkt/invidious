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
    # Casting videos.info is expensive, so do it once per row, not per field.
    ingest_sql(<<-SQL)
      WITH parsed_videos AS MATERIALIZED (
        SELECT id, info::jsonb AS info FROM videos
      )
      SELECT jsonb_build_object(
        'id', id, 'title', title, 'author', author, 'ucid', ucid,
        'published_unix', EXTRACT(EPOCH FROM published)::bigint,
        'length_seconds', length_seconds, 'live_now', live_now, 'views', views,
        'metadata_source', 'channel_catalog', 'is_short', is_short
      ) AS item FROM channel_videos
      UNION ALL
      SELECT jsonb_build_object(
        'id', id, 'title', info->>'title', 'author', info->>'author', 'ucid', info->>'ucid',
        'published_unix', EXTRACT(EPOCH FROM (info->>'published')::timestamptz)::bigint,
        'length_seconds', (info->>'lengthSeconds')::integer,
        'live_now', info->>'videoType' = 'Livestream', 'views', (info->>'views')::bigint,
        'metadata_source', 'video_catalog',
        'description', left(coalesce(nullif(info->>'description',''),info->>'shortDescription'),320),
        'genre', info->>'genre', 'keywords', left(array_to_string(ARRAY(
          SELECT jsonb_array_elements_text(info->'keywords') LIMIT 8), ', '), 160),
        'subscriber_count', info->>'subCountText'
      ) AS item FROM parsed_videos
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
        ORDER BY video_id, quality DESC, coalesce((item->>'is_short')::boolean,false) DESC, (item ? 'genre') DESC,
          coalesce(item->>'metadata_source'='channel_catalog',false) DESC,
          (item->>'views')::bigint DESC NULLS LAST, hydration_priority DESC, published DESC NULLS LAST, item::text
      )
      INSERT INTO recommendation_candidates (video_id, item, ucid, published, length_seconds, live_now, quality, hydration_priority, first_views, first_observed)
        SELECT video_id, recommendation_public_item(item), ucid, published, length_seconds, live_now, quality, hydration_priority,
          (item->>'views')::bigint, CASE WHEN item->>'views' IS NOT NULL THEN now() END FROM best
      ON CONFLICT (video_id) DO UPDATE SET
        item = recommendation_candidates.item || jsonb_strip_nulls(EXCLUDED.item) ||
          CASE WHEN recommendation_candidates.item->>'is_short'='true' THEN '{"is_short":true}'::jsonb ELSE '{}'::jsonb END ||
          jsonb_strip_nulls(jsonb_build_object('views', greatest((recommendation_candidates.item->>'views')::bigint,
            (EXCLUDED.item->>'views')::bigint))),
        first_views = coalesce(recommendation_candidates.first_views, EXCLUDED.first_views),
        first_observed = coalesce(recommendation_candidates.first_observed, EXCLUDED.first_observed),
        ucid = EXCLUDED.ucid, published = EXCLUDED.published,
        length_seconds = EXCLUDED.length_seconds, live_now = EXCLUDED.live_now,
        quality = EXCLUDED.quality, updated = now(),
        hydration_priority = GREATEST(recommendation_candidates.hydration_priority, EXCLUDED.hydration_priority)
      WHERE EXCLUDED.quality >= recommendation_candidates.quality
        AND (coalesce((EXCLUDED.item->>'views')::bigint, -1) > coalesce((recommendation_candidates.item->>'views')::bigint, -1)
          OR (EXCLUDED.first_views IS NOT NULL AND recommendation_candidates.first_views IS NULL)
          OR (EXCLUDED.item->>'is_short'='true' AND recommendation_candidates.item->>'is_short' IS DISTINCT FROM 'true')
          OR (EXCLUDED.item ? 'genre' AND (EXCLUDED.item->>'genre', EXCLUDED.item->>'description', EXCLUDED.item->>'keywords')
            IS DISTINCT FROM (recommendation_candidates.item->>'genre', recommendation_candidates.item->>'description', recommendation_candidates.item->>'keywords'))
          OR EXCLUDED.hydration_priority > recommendation_candidates.hydration_priority OR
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

  record ContentLabels, genre : String = "", keywords : String = "", language : String? = nil

  # Prefer the language of automatic captions over translated titles or
  # manually supplied subtitles. Only use metadata already cached locally.
  def content_labels(ids : Array(String))
    labels = Hash(String, ContentLabels).new
    return labels if ids.empty?
    PG_DB.query(<<-SQL, ids) do |rs|
      SELECT ids.id, CASE WHEN c.item->>'metadata_source' = 'youtube_gaming' THEN 'Gaming'
                          ELSE coalesce(nullif(v.info::jsonb->>'genre', ''), c.item->>'genre') END,
             c.item->>'keywords',
             jsonb_path_query_first(v.info::jsonb,
               '$.captions.playerCaptionsTracklistRenderer.captionTracks[*] ? (@.kind == "asr").languageCode') #>> '{}'
      FROM unnest($1::text[]) ids(id)
      LEFT JOIN recommendation_candidates c ON c.video_id = ids.id
      LEFT JOIN videos v ON v.id = ids.id
      WHERE c.item ? 'genre' OR c.item ? 'keywords' OR v.id IS NOT NULL
         OR c.item->>'metadata_source' = 'youtube_gaming'
      SQL
      rs.each do
        id = rs.read(String)
        labels[id] = ContentLabels.new(rs.read(String?) || "", rs.read(String?) || "", rs.read(String?))
      end
    end
    labels
  end

  def repair_metadata(limit = 4)
    ids = PG_DB.query_all(<<-SQL, limit, as: String)
      WITH due AS (
        SELECT video_id FROM recommendation_candidates
        WHERE quality < 7 AND next_hydration <= now()
        ORDER BY hydration_priority DESC, updated DESC, video_id LIMIT $1
        FOR UPDATE SKIP LOCKED
      )
      UPDATE recommendation_candidates rc SET next_hydration = now() + interval '1 day'
      FROM due WHERE rc.video_id = due.video_id RETURNING rc.video_id
      SQL
    ids.each do |video_id|
      begin
        video = get_playable_video(video_id)
        item = Invidious::Recommendations::Video.new(
          id: video.id, title: video.title, author: video.author, ucid: video.ucid,
          published_unix: video.published.to_unix, length_seconds_value: video.length_seconds,
          views: video.views, live_now: video.live_now, metadata_source: "repaired_metadata")
        upsert([item])
        PG_DB.exec("UPDATE recommendation_candidates SET hydration_failures = 0 WHERE video_id = $1", video_id)
      rescue ex
        # Private/deleted/members-only videos fail every time. Back off
        # exponentially so they stop costing a YouTube request per day.
        failures = PG_DB.query_one?(<<-SQL, video_id, as: Int32) || 1
          UPDATE recommendation_candidates SET hydration_failures = hydration_failures + 1
          WHERE video_id = $1 RETURNING hydration_failures
          SQL
        delay = hydration_backoff(failures)
        PG_DB.exec("UPDATE recommendation_candidates SET next_hydration = now() + $2 * interval '1 second' WHERE video_id = $1",
          video_id, delay.total_seconds.to_i64)
        message = "recommendation_candidates.metadata_repair failed for #{video_id} (#{failures}x, retry in #{delay.days}d): #{ex.message}"
        failures == 1 ? LOGGER.warn(message) : LOGGER.debug(message)
      end
    end
  end

  MAX_HYDRATION_BACKOFF = 30.days

  # 1, 2, 4, 8, 16, then 30 days between attempts after consecutive failures.
  def hydration_backoff(failures : Int32) : Time::Span
    return 1.day if failures <= 1
    return MAX_HYDRATION_BACKOFF if failures > 6
    {(2 ** (failures - 1)).days, MAX_HYDRATION_BACKOFF}.min
  end

  # Canonical metadata takes precedence over incomplete related-video snapshots.
  def repair(items : Array(Invidious::Recommendations::Video)) : Array(Invidious::Recommendations::Video)
    repair(items, self.select(items.map(&.id)).to_h { |item| {item.id, item} })
  end

  def repair(items, lookup)
    items.map do |item|
      canonical = lookup[item.id]?
      if canonical
        item.is_short ||= canonical.is_short
        item.views = canonical.views || item.views
      end
      if canonical && (item.ucid.empty? || !item.ucid.matches?(/^UC[A-Za-z0-9_-]{22}$/) || !item.metadata_complete?) && canonical.metadata_complete?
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

  alias CatalogVideo = Invidious::Recommendations::Video

  def search(queries, excluded_ids, excluded_channels, threshold)
    rows = PG_DB.query_all(<<-SQL, queries, excluded_ids, excluded_channels, threshold, as: {Int32, String})
      SELECT (q.n - 1)::integer, matched.item::text
      FROM unnest($1::text[]) WITH ORDINALITY q(term, n)
      CROSS JOIN LATERAL (
        SELECT item FROM recommendation_candidates
        WHERE to_tsvector('simple', coalesce(item->>'title','')) @@ plainto_tsquery('simple', q.term)
          AND quality = 7 AND published BETWEEN now() - interval '90 days' AND now()
          AND NOT (video_id=ANY($2)) AND NOT (ucid=ANY($3))
          AND (live_now OR length_seconds > $4) AND ($4 <= 0 OR NOT coalesce((item->>'is_short')::boolean,false))
        ORDER BY published DESC, video_id LIMIT 24
      ) matched ORDER BY q.n
      SQL
    rows.map { |i, item| {i, CatalogVideo.from_json(item)} }
  end

  # Use a representative per creator for local fallback. A boosted creator
  # can supply a second candidate even when absent from related results.
  def discover(excluded_ids, excluded_channels, boosted, threshold, rotation = "", limit = 96)
    PG_DB.query_all(<<-SQL, excluded_ids, excluded_channels, boosted, threshold, rotation, limit, as: String).map { |item| CatalogVideo.from_json(item) }
      WITH recent AS (
        SELECT item, ucid, published, video_id, ucid=ANY($3) AS boosted,
          row_number() OVER (PARTITION BY ucid ORDER BY published DESC, video_id) AS rn
        FROM recommendation_candidates
        WHERE quality=7 AND published BETWEEN now()-interval '90 days' AND now()
          AND NOT (video_id=ANY($1)) AND NOT (ucid=ANY($2))
          AND (live_now OR length_seconds > $4) AND ($4 <= 0 OR NOT coalesce((item->>'is_short')::boolean,false))
      )
      SELECT item::text FROM recent WHERE rn=1 OR (boosted AND rn=2)
      ORDER BY boosted DESC, hashtext(ucid || $5), published DESC, video_id LIMIT $6
      SQL
  end

  # Compare actual observed growth with typical daily views for that
  # creator's recent uploads. Without two observations there is no growth bonus.
  def creator_signals(ids : Array(String))
    result = Hash(String, Tuple(Bool, Bool)).new
    return result if ids.empty?
    PG_DB.query(<<-SQL, ids) do |rs|
      WITH stats AS (
        SELECT ucid, count(*) AS samples,
          percentile_cont(0.5) WITHIN GROUP (ORDER BY (item->>'views')::bigint /
            greatest(1, extract(epoch FROM now()-published)/86400.0)) AS typical_daily,
          percentile_cont(0.5) WITHIN GROUP (ORDER BY (item->>'views')::bigint) AS typical_views
        FROM recommendation_candidates
        WHERE published BETWEEN now()-interval '90 days' AND now() AND item->>'views' IS NOT NULL
          AND ucid IN (SELECT ucid FROM recommendation_candidates WHERE video_id=ANY($1))
        GROUP BY ucid HAVING count(*) >= 3
      )
      SELECT rc.video_id, rc.item->>'subscriber_count', coalesce(s.typical_views < 10000, false),
        coalesce(rc.first_observed < now()-interval '1 hour'
          AND rc.published >= now()-interval '14 days'
          AND (rc.item->>'views')::bigint - rc.first_views >
            greatest(100, 2*s.typical_daily*extract(epoch FROM now()-rc.first_observed)/86400.0)
          AND s.samples IS NOT NULL, false)
      FROM recommendation_candidates rc LEFT JOIN stats s USING(ucid) WHERE rc.video_id=ANY($1)
      SQL
      rs.each do
        id = rs.read(String)
        subscribers = short_text_to_number(rs.read(String?) || "")
        small = rs.read(Bool)
        rising = rs.read(Bool)
        result[id] = {subscribers > 0 ? subscribers < 50000 : small, rising}
      end
    end
    result
  end
end
