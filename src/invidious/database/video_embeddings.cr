require "./base.cr"

module Invidious::Database::VideoEmbeddings
  extend self

  record PendingEmbedding, video_id : String, text : String
  record SemanticNeighbor, video_id : String, similarity : Float64, profile : Int32 = 0, channel_id : String = ""

  # Bump the version when input preprocessing changes. Legacy bare hashes
  # remain pending and cannot participate in similarity comparisons.
  def fingerprint_prefix : String
    "v1:#{sha256(CONFIG.embedder_model)}:"
  end

  def upsert(video_id : String, text_fingerprint : String, embedding : Array(Float32))
    return if embedding.empty?

    vector_literal = String.build do |io|
      io << "["
      embedding.each_with_index do |value, index|
        io << "," unless index == 0
        io << value
      end
      io << "]"
    end

    PG_DB.exec(<<-SQL, video_id, fingerprint_prefix + text_fingerprint, vector_literal)
      INSERT INTO video_embeddings (video_id, text_fingerprint, embedding, updated)
      VALUES ($1, $2, $3::vector, NOW())
      ON CONFLICT (video_id) DO UPDATE
      SET text_fingerprint = EXCLUDED.text_fingerprint,
          embedding = EXCLUDED.embedding,
          updated = EXCLUDED.updated
      SQL
  end

  def count : Int64?
    PG_DB.query_one("SELECT COUNT(*) FROM video_embeddings WHERE starts_with(text_fingerprint, $1)", fingerprint_prefix, as: Int64)
  rescue ex
    LOGGER.warn("video_embeddings.count failed: #{ex.message}")
    nil
  end

  def count_for_video_ids(video_ids : Array(String)) : Int64?
    return 0_i64 if video_ids.empty?

    PG_DB.query_one(
      "SELECT COUNT(*) FROM video_embeddings WHERE video_id = ANY($1) AND starts_with(text_fingerprint, $2)",
      video_ids, fingerprint_prefix,
      as: Int64
    )
  rescue ex
    LOGGER.warn("video_embeddings.count_for_video_ids failed: #{ex.message}")
    nil
  end

  # Queue all catalog discoveries, including search/trending videos that never
  # entered channel_videos. Prefer canonical title+author text deterministically.
  # Reference catalog_text only once: a second use makes Postgres write the
  # text of the whole catalog to a temp file on every call.
  def select_pending(limit : Int32, deferred = [] of String) : Array(PendingEmbedding)
    return [] of PendingEmbedding if limit <= 0
    request = <<-SQL
      WITH catalog_text AS (
        SELECT video_id, concat_ws(' — ', TRIM(COALESCE(item->>'title', '') || ' — ' || COALESCE(item->>'author', '')),
          nullif(item->>'genre', ''), nullif(left(item->>'keywords', 160), ''),
          nullif(left(regexp_replace(coalesce(item->>'description', item->>'description_html', ''), '<[^>]*>', ' ', 'g'), 320), '')) AS text,
          CASE WHEN EXISTS (SELECT 1 FROM recommendation_seeds rs WHERE rs.video_id = rc.video_id) THEN 30 ELSE 20 END AS priority
        FROM recommendation_candidates rc
        WHERE COALESCE(item->>'title', '') <> ''
      ), seed_text AS (
        SELECT DISTINCT ON (video_id) video_id, video_title AS text, 30 AS priority
        FROM recommendation_seeds rs
        WHERE video_title <> '' AND NOT EXISTS (
          SELECT 1 FROM recommendation_candidates rc WHERE rc.video_id = rs.video_id AND COALESCE(rc.item->>'title', '') <> '')
        ORDER BY video_id, watched_at DESC, video_title
      ), texts AS (
        SELECT * FROM catalog_text UNION ALL SELECT * FROM seed_text
      )
      SELECT t.video_id, t.text FROM texts t
      LEFT JOIN video_embeddings ve USING (video_id)
      WHERE NOT (t.video_id = ANY($3::text[]))
        AND (ve.video_id IS NULL OR ve.text_fingerprint <> ($2 || md5(t.text)))
      ORDER BY t.priority DESC, t.video_id LIMIT $1
      SQL
    pending = [] of PendingEmbedding
    PG_DB.query(request, limit, fingerprint_prefix, deferred) do |rs|
      rs.each { pending << PendingEmbedding.new(rs.read(String), rs.read(String)) }
    end
    pending
  end

  def taste_profiles(email : String, limit = Invidious::Database::RecommendationSeeds::MAX_SEEDS) : Array(Invidious::Recommendations::Taste::Profile)
    samples = [] of Invidious::Recommendations::Taste::Sample
    PG_DB.query(<<-SQL, email, limit, fingerprint_prefix) do |rs|
      SELECT ve.embedding::text, rs.watched_at, rs.watched_seconds, rs.completion
      FROM (SELECT * FROM recommendation_seeds s WHERE s.email = $1 AND NOT EXISTS
        (SELECT 1 FROM recommendation_feedback f WHERE f.email=s.email AND target_type='video'
         AND target_id=s.video_id AND action='ignore')
        ORDER BY watched_at DESC LIMIT $2) rs
      JOIN video_embeddings ve ON ve.video_id = rs.video_id
      WHERE starts_with(ve.text_fingerprint, $3)
      ORDER BY rs.watched_at DESC
      SQL
      rs.each do
        samples << Invidious::Recommendations::Taste::Sample.new(
          JSON.parse(rs.read(String)).as_a.map { |v| v.as_f? || v.as_i.to_f }, rs.read(Time), rs.read(Int32), rs.read(Float64))
      end
    end
    Invidious::Recommendations::Taste.profiles(samples)
  end

  # Apply eligibility before ranking. An exact scan of the small eligible pool
  # avoids ANN recall starvation when most indexed videos are subscriptions.
  # Each taste profile gets retrieval capacity so a smaller interest survives.
  def select_nearest(
    email : String, excluded_ids : Array(String), limit : Int32,
    excluded_channels : Array(String) = [] of String, shorts_threshold : Int32 = 0,
    profiles : Array(Invidious::Recommendations::Taste::Profile) = taste_profiles(email),
    evergreen : Bool = false,
  ) : Array(SemanticNeighbor)
    return [] of SemanticNeighbor if limit <= 0 || profiles.empty?
    vectors = profiles.map(&.vector.to_json)
    per_profile = (limit + profiles.size - 1) // profiles.size
    result = [] of SemanticNeighbor
    PG_DB.query(<<-SQL, excluded_ids, excluded_channels, shorts_threshold, vectors, per_profile, Invidious::Recommendations::Taste.scoring_factors(profiles), evergreen, fingerprint_prefix) do |rs|
      WITH eligible AS MATERIALIZED (
        SELECT ve.video_id, ve.embedding, rc.ucid
        FROM recommendation_candidates rc JOIN video_embeddings ve ON ve.video_id = rc.video_id
        WHERE starts_with(ve.text_fingerprint, $8) AND rc.ucid ~ '^UC[A-Za-z0-9_-]{22}$'
          AND rc.published BETWEEN now() - (CASE WHEN $7 THEN interval '730 days' ELSE interval '90 days' END) AND now()
          AND (NOT $7 OR (rc.published < now() - interval '90 days' AND NOT rc.live_now))
          AND ($3::integer <= 0 OR NOT coalesce((rc.item->>'is_short')::boolean,false))
          AND NOT (rc.ucid = ANY($2)) AND NOT (rc.video_id = ANY($1))
          AND (rc.live_now OR rc.length_seconds > $3)
      ), profiles AS (
        SELECT v::vector AS embedding, (ordinality - 1)::integer AS profile, factor
        FROM unnest($4::text[], $6::double precision[]) WITH ORDINALITY AS p(v, factor, ordinality)
      ), distances AS (
        SELECT e.video_id, e.ucid, p.profile, (1 - (e.embedding <=> p.embedding)) * p.factor AS similarity,
          row_number() OVER (PARTITION BY p.profile, e.ucid ORDER BY e.embedding <=> p.embedding, e.video_id) AS channel_rank
        FROM eligible e CROSS JOIN profiles p
      ), ranked AS (
        SELECT video_id, ucid, profile, similarity,
          row_number() OVER (PARTITION BY profile ORDER BY similarity DESC, video_id) AS rank
        FROM distances WHERE channel_rank = 1
      )
      SELECT video_id, similarity, profile, ucid FROM ranked WHERE rank <= $5 * 2
      ORDER BY rank, similarity DESC, video_id, profile
      SQL
      rs.each { result << SemanticNeighbor.new(rs.read(String), rs.read(Float64), rs.read(Int32), rs.read(String)) }
    end
    result.uniq(&.channel_id).first(limit)
  rescue ex
    LOGGER.warn("video_embeddings.select_nearest failed: #{ex.message}")
    [] of SemanticNeighbor
  end

  def calibration(profiles, excluded_channels, threshold)
    sample = PG_DB.query_all(<<-SQL, excluded_channels, threshold, as: String)
      SELECT video_id FROM recommendation_candidates
      WHERE published BETWEEN now() - interval '90 days' AND now()
        AND NOT (ucid = ANY($1)) AND length_seconds > $2 AND quality = 7
      ORDER BY hashtext(video_id) LIMIT 256
      SQL
    values = compute_similarities("", sample, profiles)
    Invidious::Recommendations::Taste.calibrate(values.values)
  end

  # Explicit topic requests fade with a two-week half-life. Require two
  # distinct abandoned videos near a candidate before inferring disinterest.
  def topic_penalties(email : String, ids : Array(String), use_history : Bool) : Hash(String, Int32)
    PG_DB.query_all(<<-SQL, email, ids, use_history, fingerprint_prefix, as: {String, Int32}).to_h
      WITH anchors AS MATERIALIZED (
        (SELECT target_id AS id, updated AS stamp, true AS explicit FROM recommendation_feedback
          WHERE email=$1 AND action='less' AND target_type='video' AND updated > now()-interval '90 days'
          ORDER BY updated DESC LIMIT 24)
        UNION ALL
        (SELECT video_id, watched_at, false FROM recommendation_seeds s WHERE $3 AND email=$1
          AND watched_seconds BETWEEN 1 AND 90 AND completion<0.15
          AND watched_at BETWEEN now()-interval '30 days' AND now()-interval '1 day'
          AND NOT EXISTS(SELECT 1 FROM recommendation_feedback WHERE email=$1 AND action='ignore'
            AND target_type='video' AND target_id=s.video_id)
          ORDER BY watched_at DESC LIMIT 24)
      ), matches AS (
        SELECT c.video_id, a.explicit, a.stamp, 1-(c.embedding <=> seed.embedding) AS sim
        FROM anchors a JOIN video_embeddings seed ON seed.video_id=a.id
        CROSS JOIN video_embeddings c WHERE c.video_id=ANY($2)
          AND starts_with(seed.text_fingerprint, $4) AND starts_with(c.text_fingerprint, $4)
      )
      SELECT video_id, round(coalesce(max(32 * least(1, (sim-0.74)/0.12) *
          power(0.5, extract(epoch FROM now()-stamp)/1209600.0)) FILTER (WHERE explicit), 0)
        + CASE WHEN count(*) FILTER (WHERE NOT explicit) >= 2 THEN
          least(14, sum(6 * power(0.5, extract(epoch FROM now()-stamp)/604800.0)) FILTER (WHERE NOT explicit))
          ELSE 0 END)::integer
      FROM matches WHERE sim > 0.74 GROUP BY video_id
      SQL
  end

  def compute_similarities(email : String, candidate_ids : Array(String), profiles : Array(Invidious::Recommendations::Taste::Profile) = taste_profiles(email), secondary : Hash(String, Float64)? = nil) : Hash(String, Float64)
    result = Hash(String, Float64).new
    return result if candidate_ids.empty? || profiles.empty?
    PG_DB.query(<<-SQL, candidate_ids, profiles.map(&.vector.to_json), Invidious::Recommendations::Taste.scoring_factors(profiles), fingerprint_prefix) do |rs|
      SELECT ve.video_id, MAX((1 - (ve.embedding <=> p.v::vector)) * p.factor) AS similarity,
        (array_agg(1 - (ve.embedding <=> p.v::vector) ORDER BY ve.embedding <=> p.v::vector))[2] AS second_match
      FROM video_embeddings ve CROSS JOIN unnest($2::text[], $3::double precision[]) AS p(v, factor)
      WHERE ve.video_id = ANY($1) AND starts_with(ve.text_fingerprint, $4) GROUP BY ve.video_id
      SQL
      rs.each do
        id = rs.read(String)
        result[id] = rs.read(Float64)
        second = rs.read(Float64?)
        secondary[id] = second if secondary && second
      end
    end
    result
  rescue ex
    LOGGER.warn("video_embeddings.compute_similarities failed: #{ex.message}")
    Hash(String, Float64).new
  end
end
