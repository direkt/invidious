require "./base.cr"

module Invidious::Database::VideoEmbeddings
  extend self

  record PendingEmbedding, video_id : String, text : String
  record SemanticNeighbor, video_id : String, similarity : Float64, profile : Int32 = 0, channel_id : String = ""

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

    PG_DB.exec(<<-SQL, video_id, text_fingerprint, vector_literal)
      INSERT INTO video_embeddings (video_id, text_fingerprint, embedding, updated)
      VALUES ($1, $2, $3::vector, NOW())
      ON CONFLICT (video_id) DO UPDATE
      SET text_fingerprint = EXCLUDED.text_fingerprint,
          embedding = EXCLUDED.embedding,
          updated = EXCLUDED.updated
      SQL
  end

  def upsert_many(entries : Array(Tuple(String, String, Array(Float32))))
    entries.each do |(video_id, fingerprint, embedding)|
      upsert(video_id, fingerprint, embedding)
    end
  end

  def count : Int64
    PG_DB.query_one("SELECT COUNT(*) FROM video_embeddings", as: Int64)
  rescue
    0_i64
  end

  def count_for_video_ids(video_ids : Array(String)) : Int64
    return 0_i64 if video_ids.empty?

    PG_DB.query_one(
      "SELECT COUNT(*) FROM video_embeddings WHERE video_id = ANY($1)",
      video_ids,
      as: Int64
    )
  rescue ex
    LOGGER.warn("video_embeddings.count_for_video_ids failed: #{ex.message}")
    0_i64
  end

  # Queue all catalog discoveries, including search/trending videos that never
  # entered channel_videos. Prefer canonical title+author text deterministically.
  def select_pending(limit : Int32) : Array(PendingEmbedding)
    return [] of PendingEmbedding if limit <= 0
    request = <<-SQL
      WITH catalog_text AS (
        SELECT video_id, TRIM(COALESCE(item->>'title', '') || ' — ' || COALESCE(item->>'author', '')) AS text,
          CASE WHEN EXISTS (SELECT 1 FROM recommendation_seeds rs WHERE rs.video_id = rc.video_id) THEN 30 ELSE 20 END AS priority
        FROM recommendation_candidates rc
        WHERE COALESCE(item->>'title', '') <> ''
      ), seed_text AS (
        SELECT DISTINCT ON (video_id) video_id, video_title AS text, 30 AS priority
        FROM recommendation_seeds rs
        WHERE video_title <> '' AND NOT EXISTS (SELECT 1 FROM catalog_text ct WHERE ct.video_id = rs.video_id)
        ORDER BY video_id, watched_at DESC, video_title
      ), texts AS (
        SELECT * FROM catalog_text UNION ALL SELECT * FROM seed_text
      )
      SELECT t.video_id, t.text FROM texts t
      LEFT JOIN video_embeddings ve USING (video_id)
      WHERE ve.video_id IS NULL OR ve.text_fingerprint <> md5(t.text)
      ORDER BY t.priority DESC, t.video_id LIMIT $1
      SQL
    pending = [] of PendingEmbedding
    PG_DB.query(request, limit) do |rs|
      rs.each { pending << PendingEmbedding.new(rs.read(String), rs.read(String)) }
    end
    pending
  end

  def taste_profiles(email : String, limit = 48) : Array(Invidious::Recommendations::Taste::Profile)
    samples = [] of Invidious::Recommendations::Taste::Sample
    PG_DB.query(<<-SQL, email, limit) do |rs|
      SELECT ve.embedding::text, rs.watched_at, rs.watched_seconds, rs.completion
      FROM (SELECT * FROM recommendation_seeds WHERE email = $1 ORDER BY watched_at DESC LIMIT $2) rs
      JOIN video_embeddings ve ON ve.video_id = rs.video_id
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
  ) : Array(SemanticNeighbor)
    return [] of SemanticNeighbor if limit <= 0 || profiles.empty?
    vectors = profiles.map(&.vector.to_json)
    per_profile = (limit + profiles.size - 1) // profiles.size
    result = [] of SemanticNeighbor
    PG_DB.query(<<-SQL, excluded_ids, excluded_channels, shorts_threshold, vectors, per_profile, Invidious::Recommendations::Taste.scoring_factors(profiles)) do |rs|
      WITH eligible AS MATERIALIZED (
        SELECT ve.video_id, ve.embedding, rc.ucid
        FROM recommendation_candidates rc JOIN video_embeddings ve ON ve.video_id = rc.video_id
        WHERE rc.ucid ~ '^UC[A-Za-z0-9_-]{22}$'
          AND rc.published BETWEEN now() - interval '90 days' AND now()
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

  def compute_similarities(email : String, candidate_ids : Array(String), profiles : Array(Invidious::Recommendations::Taste::Profile) = taste_profiles(email)) : Hash(String, Float64)
    result = Hash(String, Float64).new
    return result if candidate_ids.empty? || profiles.empty?
    PG_DB.query(<<-SQL, candidate_ids, profiles.map(&.vector.to_json), Invidious::Recommendations::Taste.scoring_factors(profiles)) do |rs|
      SELECT ve.video_id, MAX((1 - (ve.embedding <=> p.v::vector)) * p.factor) AS similarity
      FROM video_embeddings ve CROSS JOIN unnest($2::text[], $3::double precision[]) AS p(v, factor)
      WHERE ve.video_id = ANY($1) GROUP BY ve.video_id
      SQL
      rs.each { result[rs.read(String)] = rs.read(Float64) }
    end
    result
  rescue ex
    LOGGER.warn("video_embeddings.compute_similarities failed: #{ex.message}")
    Hash(String, Float64).new
  end
end
