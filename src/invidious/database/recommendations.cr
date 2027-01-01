require "../helpers/macros.cr"
require "./base.cr"

module Invidious::Recommendations
  # A reference type is intentional. Crystal discards compound assignments such
  # as `candidate.score_breakdown.cooccurrence += 1` when the nested value is a
  # struct returned through a property getter.
  class ScoreBreakdown
    include JSON::Serializable

    property cooccurrence : Int32 = 0
    property seed_recency : Int32 = 0
    property freshness : Int32 = 0
    property region_match : Int32 = 0
    property locale_match : Int32 = 0
    property subscription_affinity : Int32 = 0
    property popularity : Int32 = 0
    property feedback : Int32 = 0
    property fallback_boost : Int32 = 0
    property diversity_penalty : Int32 = 0
    property jitter : Int32 = 0
    property semantic_affinity : Int32 = 0
    property discovery_boost : Int32 = 0
    property interest_penalty : Int32 = 0

    def initialize(
      @cooccurrence : Int32 = 0,
      @seed_recency : Int32 = 0,
      @freshness : Int32 = 0,
      @region_match : Int32 = 0,
      @locale_match : Int32 = 0,
      @subscription_affinity : Int32 = 0,
      @popularity : Int32 = 0,
      @feedback : Int32 = 0,
      @fallback_boost : Int32 = 0,
      @diversity_penalty : Int32 = 0,
      @jitter : Int32 = 0,
      @semantic_affinity : Int32 = 0,
    )
    end

    def total : Int32
      cooccurrence +
        seed_recency +
        freshness +
        region_match +
        locale_match +
        subscription_affinity +
        popularity +
        feedback +
        fallback_boost +
        diversity_penalty +
        jitter +
        semantic_affinity + discovery_boost + interest_penalty
    end
  end

  struct Video
    include JSON::Serializable

    property id : String
    property title : String
    property author : String
    property ucid : String
    property description_html : String? = nil
    @[JSON::Field(key: "length_seconds")]
    property length_seconds_value : Int32? = nil
    property published_unix : Int64? = nil
    property views : Int64? = nil
    property author_verified : Bool = false
    property author_thumbnail : String? = nil
    property live_now : Bool = false
    property premiere_timestamp_unix : Int64? = nil
    property reason_text : String = ""
    property source : String = ""
    property seed_video_id : String? = nil
    property seed_title : String? = nil
    property score_breakdown : ScoreBreakdown = ScoreBreakdown.new
    property metadata_source : String = ""
    property is_short : Bool = false

    @[JSON::Field(ignore: true)]
    property expose_debug : Bool = false

    def initialize(
      @id : String,
      @title : String,
      @author : String,
      @ucid : String,
      @description_html : String? = nil,
      @length_seconds_value : Int32? = nil,
      @published_unix : Int64? = nil,
      @views : Int64? = nil,
      @author_verified : Bool = false,
      @author_thumbnail : String? = nil,
      @live_now : Bool = false,
      @premiere_timestamp_unix : Int64? = nil,
      @reason_text : String = "",
      @source : String = "",
      @seed_video_id : String? = nil,
      @seed_title : String? = nil,
      @score_breakdown : ScoreBreakdown = ScoreBreakdown.new,
      @metadata_source : String = "",
    )
    end

    def length_seconds : Int32
      @length_seconds_value || 0
    end

    def published_time : Time?
      @published_unix.try { |value| Time.unix(value) }
    end

    def published : Time
      published_time || Time.unix(0)
    end

    def premiere_timestamp : Time?
      @premiere_timestamp_unix.try { |value| Time.unix(value) }
    end

    def metadata_complete? : Bool
      !@published_unix.nil? && (live_now || length_seconds > 0)
    end

    def to_json(locale : String?, json : JSON::Builder)
      json.object do
        json.field "type", "video"
        json.field "title", self.title
        json.field "videoId", self.id

        json.field "author", self.author
        json.field "authorId", self.ucid
        json.field "authorUrl", "/channel/#{self.ucid}"
        json.field "authorVerified", self.author_verified

        if author_thumbnail = self.author_thumbnail
          Invidious::JSONify::APIv1.author_thumbnails(json, author_thumbnail)
        end

        json.field "videoThumbnails" do
          Invidious::JSONify::APIv1.thumbnails(json, self.id)
        end

        json.field "description", Helpers.html_to_content(self.description_html || "")
        json.field "descriptionHtml", self.description_html

        json.field "viewCount", self.views
        json.field "viewCountText", self.views ? I18n.translate_count(locale || "en-US", "generic_views_count", self.views || 0, I18n::NumberFormatting::Short) : ""
        json.field "published", self.published_unix
        json.field "publishedText", self.published_time ? I18n.translate(locale, "`x` ago", recode_date(self.published_time.as(Time), locale)) : ""
        json.field "lengthSeconds", self.length_seconds_value
        json.field "liveNow", self.live_now

        if self.premiere_timestamp_unix
          json.field "premiereTimestamp", self.premiere_timestamp_unix
        end

        json.field "recommendationReason", self.reason_text
        json.field "recommendationSource", self.source
        json.field "recommendationSeedVideoId", self.seed_video_id
        json.field "recommendationSeedTitle", self.seed_title

        if self.expose_debug
          json.field "metadataSource", self.metadata_source
          json.field "metadataComplete", self.metadata_complete?
          json.field "scoreBreakdown" do
            json.object do
              json.field "cooccurrence", self.score_breakdown.cooccurrence
              json.field "seedRecency", self.score_breakdown.seed_recency
              json.field "freshness", self.score_breakdown.freshness
              json.field "regionMatch", self.score_breakdown.region_match
              json.field "localeMatch", self.score_breakdown.locale_match
              json.field "subscriptionAffinity", self.score_breakdown.subscription_affinity
              json.field "popularity", self.score_breakdown.popularity
              json.field "feedback", self.score_breakdown.feedback
              json.field "fallbackBoost", self.score_breakdown.fallback_boost
              json.field "diversityPenalty", self.score_breakdown.diversity_penalty
              json.field "jitter", self.score_breakdown.jitter
              json.field "semanticAffinity", self.score_breakdown.semantic_affinity
              json.field "interestPenalty", self.score_breakdown.interest_penalty
              json.field "discoveryBoost", self.score_breakdown.discovery_boost
              json.field "total", self.score_breakdown.total
            end
          end
        end
      end
    end

    def to_json(locale : String?, _json : Nil)
      JSON.build do |json|
        to_json(locale, json)
      end
    end
  end

  struct Seed
    include JSON::Serializable

    property video_id : String
    property video_title : String
    property watched_at_unix : Int64
    property locale : String?
    property region : String?

    property watched_seconds : Int32 = 0
    property completion : Float64 = 0.0

    def initialize(@video_id : String, @video_title : String, @watched_at_unix : Int64, @locale : String?, @region : String?, @watched_seconds : Int32 = 0, @completion : Float64 = 0.0)
    end
  end

  struct Feedback
    include JSON::Serializable

    property action : String
    property target_type : String
    property target_id : String

    getter updated : Time

    def initialize(@action : String, @target_type : String, @target_id : String, @updated = Time.utc)
    end
  end
end

module Invidious::Database
  struct RecommendationSeedRecord
    include DB::Serializable

    property email : String
    property video_id : String
    property video_title : String
    property watched_at : Time
    property locale : String?
    property region : String?
    property keywords : Array(String) = [] of String
    property watched_seconds : Int32 = 0
    property completion : Float64 = 0.0
  end

  struct RecommendationFeedbackRecord
    include DB::Serializable

    property email : String
    property action : String
    property target_type : String
    property target_id : String
    property updated : Time

    def initialize(@email : String, @action : String, @target_type : String, @target_id : String, @updated : Time)
    end
  end

  struct RecommendationSnapshotRecord
    include DB::Serializable

    property source_video_id : String
    property updated : Time

    @[DB::Field(converter: Invidious::Database::RecommendationSnapshotRecord::VideosConverter)]
    property recommendations : Array(Invidious::Recommendations::Video)

    module VideosConverter
      def self.from_rs(rs) : Array(Invidious::Recommendations::Video)
        JSON.parse(rs.read(String)).as_a.map do |item|
          Invidious::Recommendations::Video.from_json(item.to_json)
        end
      end
    end
  end

  struct RecommendationFeedCacheRecord
    include DB::Serializable

    property email : String
    property fingerprint : String
    property mode : String = "balanced"
    property page_size : Int32 = 40
    property generation : String = ""
    property updated : Time

    @[DB::Field(converter: Invidious::Database::RecommendationSnapshotRecord::VideosConverter)]
    property items : Array(Invidious::Recommendations::Video)
  end
end

module Invidious::Database::RecommendationSeeds
  extend self

  MAX_SEEDS = 200

  def upsert(email : String, video_id : String, video_title : String, locale : String?, region : String?, keywords : Array(String) = [] of String, watched_seconds : Int32 = 0, completion : Float64 = 0.0)
    request = <<-SQL
      INSERT INTO recommendation_seeds (email, video_id, video_title, watched_at, locale, region, keywords, watched_seconds, completion)
      VALUES ($1, $2, $3, now(), $4, $5, $6, $7, $8)
      ON CONFLICT (email, video_id) DO UPDATE
      SET video_title = $3,
          watched_at = now(),
          locale = $4,
          region = $5,
          keywords = $6,
          watched_seconds = GREATEST(recommendation_seeds.watched_seconds, $7),
          completion = GREATEST(recommendation_seeds.completion, $8)
      SQL

    PG_DB.exec(request, email, video_id, video_title, locale, region, keywords, watched_seconds.clamp(0, 604800), completion.clamp(0.0, 1.0))
    prune(email)
  end

  def select_recent(email : String, limit : Int32 = 48, *, include_ignored = false) : Array(Invidious::Database::RecommendationSeedRecord)
    request = <<-SQL
      SELECT #{Invidious::Database::RecommendationSeedRecord::SQL_COLUMNS} FROM recommendation_seeds s
      WHERE email = $1 AND ($3 OR NOT EXISTS (SELECT 1 FROM recommendation_feedback f
        WHERE f.email = s.email AND f.target_id = s.video_id AND f.action = 'ignore' AND f.target_type = 'video'))
      ORDER BY watched_at DESC
      LIMIT $2
      SQL

    PG_DB.query_all(request, email, limit, include_ignored, as: Invidious::Database::RecommendationSeedRecord)
  end

  def select_ids(email : String, limit : Int32 = MAX_SEEDS) : Array(String)
    request = <<-SQL
      SELECT video_id FROM recommendation_seeds
      WHERE email = $1
      ORDER BY watched_at DESC
      LIMIT $2
      SQL

    PG_DB.query_all(request, email, limit, as: String)
  end

  def replace(email : String, seeds : Array(Invidious::Recommendations::Seed), db = PG_DB)
    # Keep the newest watch for duplicate IDs, and never clear existing history
    # unless the entire replacement can be committed.
    seeds = seeds.sort_by(&.watched_at_unix).reverse!.uniq!(&.video_id).first(MAX_SEEDS)
    db.transaction do |txn|
      conn = txn.connection
      conn.exec("DELETE FROM recommendation_seeds WHERE email = $1", email)
      seeds.each do |seed|
        request = <<-SQL
          INSERT INTO recommendation_seeds (email, video_id, video_title, watched_at, locale, region, keywords, watched_seconds, completion)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
          SQL

        conn.exec(request, email, seed.video_id, seed.video_title, Time.unix(seed.watched_at_unix), seed.locale, seed.region, [] of String, seed.watched_seconds.clamp(0, 604800), seed.completion.clamp(0.0, 1.0))
      end
    end
  end

  def clear(email : String, db = PG_DB)
    db.exec("DELETE FROM recommendation_seeds WHERE email = $1", email)
  end

  def prune_orphans
    PG_DB.exec(<<-SQL)
      DELETE FROM recommendation_seeds rs
      WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.email = rs.email)
      SQL
  end

  PRUNE_BUFFER = 20

  private def prune(email : String)
    count = PG_DB.query_one("SELECT COUNT(*) FROM recommendation_seeds WHERE email = $1", email, as: Int64)
    return if count <= MAX_SEEDS + PRUNE_BUFFER

    request = <<-SQL
      DELETE FROM recommendation_seeds
      WHERE email = $1
        AND video_id NOT IN (
          SELECT video_id FROM recommendation_seeds
          WHERE email = $1
          ORDER BY watched_at DESC
          LIMIT $2
        )
      SQL

    PG_DB.exec(request, email, MAX_SEEDS)
  end
end

module Invidious::Database::RecommendationFeedback
  extend self

  def set_hidden_video(email : String, video_id : String)
    upsert(email, "hide", "video", video_id)
  end

  def unset_hidden_video(email : String, video_id : String)
    delete(email, "hide", "video", video_id)
  end

  def set_video_preference(email : String, video_id : String, action : String, enabled : Bool)
    raise "Unsupported video preference" unless {"ignore", "less"}.includes?(action)
    if enabled
      upsert(email, action, "video", video_id)
    else
      delete(email, action, "video", video_id)
    end
  end

  def ignored?(email : String, video_id : String) : Bool
    PG_DB.query_one("SELECT EXISTS(SELECT 1 FROM recommendation_feedback WHERE email = $1 AND action = 'ignore' AND target_type = 'video' AND target_id = $2)", email, video_id, as: Bool)
  end

  # An empty preference set has no row to lock. Imports and individual
  # replacements must serialize even when this is the first choice.
  private def lock_choices(conn, email)
    conn.exec("SELECT pg_advisory_xact_lock(hashtext('channel_preferences'), hashtext($1))", email)
  end

  def set_channel_preference(email : String, ucid : String, action : String)
    raise "Unsupported channel preference" unless {"boost", "demote", "block"}.includes?(action)
    PG_DB.transaction do |txn|
      conn = txn.connection
      lock_choices(conn, email)
      conn.exec("DELETE FROM recommendation_feedback WHERE email = $1 AND target_type = 'channel' AND target_id = $2", email, ucid)
      upsert(email, action, "channel", ucid, conn)
    end
  end

  def clear_channel_preference(email : String, ucid : String)
    PG_DB.transaction do |tx|
      lock_choices(tx.connection, email)
      tx.connection.exec("DELETE FROM recommendation_feedback WHERE email = $1 AND target_type = 'channel' AND target_id = $2", email, ucid)
    end
  end

  def select(email : String) : Array(Invidious::Database::RecommendationFeedbackRecord)
    request = <<-SQL
      SELECT #{Invidious::Database::RecommendationFeedbackRecord::SQL_COLUMNS} FROM recommendation_feedback
      WHERE email = $1
      ORDER BY updated DESC
      SQL

    PG_DB.query_all(request, email, as: Invidious::Database::RecommendationFeedbackRecord)
  end

  def replace(email : String, feedback : Array(Invidious::Recommendations::Feedback), db = PG_DB)
    db.transaction do |txn|
      conn = txn.connection
      lock_choices(conn, email)
      conn.exec("DELETE FROM recommendation_feedback WHERE email = $1", email)
      feedback.each do |entry|
        upsert(email, entry.action, entry.target_type, entry.target_id, conn, entry.updated)
      end
    end
  end

  def clear(email : String, db = PG_DB)
    db.exec("DELETE FROM recommendation_feedback WHERE email = $1", email)
  end

  def prune_orphans
    PG_DB.exec(<<-SQL)
      DELETE FROM recommendation_feedback rf
      WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.email = rf.email)
      SQL
  end

  private def delete(email : String, action : String, target_type : String, target_id : String)
    request = <<-SQL
      DELETE FROM recommendation_feedback
      WHERE email = $1 AND action = $2 AND target_type = $3 AND target_id = $4
      SQL

    PG_DB.exec(request, email, action, target_type, target_id)
  end

  private def upsert(email : String, action : String, target_type : String, target_id : String, db = PG_DB, updated = Time.utc)
    request = <<-SQL
      INSERT INTO recommendation_feedback (email, action, target_type, target_id, updated)
      VALUES ($1, $2, $3, $4, $5)
      ON CONFLICT (email, action, target_type, target_id) DO UPDATE
      SET updated = EXCLUDED.updated
      SQL

    db.exec(request, email, action, target_type, target_id, updated)
  end
end

module Invidious::Database::VideoRecommendations
  extend self

  def fresh?(video_id : String) : Bool
    PG_DB.query_one("SELECT EXISTS(SELECT 1 FROM video_recommendations WHERE source_video_id = $1 AND updated > now() - interval '1 day')", video_id, as: Bool)
  end

  def upsert(source_video_id : String, recommendations : Array(Invidious::Recommendations::Video))
    request = <<-SQL
      INSERT INTO video_recommendations (source_video_id, updated, recommendations)
      VALUES ($1, now(), $2)
      ON CONFLICT (source_video_id) DO UPDATE
      SET updated = now(),
          recommendations = $2
      SQL

    PG_DB.exec(request, source_video_id, recommendations.to_json)
    Invidious::Database::RecommendationCandidates.upsert(recommendations)
  end

  def select(source_ids : Array(String)) : Array(Invidious::Database::RecommendationSnapshotRecord)
    return [] of Invidious::Database::RecommendationSnapshotRecord if source_ids.empty?

    request = <<-SQL
      SELECT #{Invidious::Database::RecommendationSnapshotRecord::SQL_COLUMNS} FROM video_recommendations
      WHERE source_video_id = ANY($1)
      SQL

    PG_DB.query_all(request, source_ids, as: Invidious::Database::RecommendationSnapshotRecord)
  end
end

module Invidious::Database::RecommendationCaches
  extend self

  def select(email : String, mode : String = "balanced") : Invidious::Database::RecommendationFeedCacheRecord?
    PG_DB.query_one?("SELECT #{Invidious::Database::RecommendationFeedCacheRecord::SQL_COLUMNS} FROM recommendation_feeds WHERE email = $1 AND mode = $2", email, mode,
      as: Invidious::Database::RecommendationFeedCacheRecord)
  end

  def select_generation(email : String, generation : String, mode : String, page_size : Int32) : Invidious::Database::RecommendationFeedCacheRecord?
    PG_DB.query_one?(<<-SQL, email, generation, mode, page_size, as: Invidious::Database::RecommendationFeedCacheRecord)
      SELECT #{Invidious::Database::RecommendationFeedCacheRecord::SQL_COLUMNS} FROM recommendation_feed_generations
      WHERE email = $1 AND generation = $2 AND mode = $3 AND page_size = $4
        AND updated >= now() - interval '1 day'
      SQL
  end

  def upsert(email : String, fingerprint : String, items : Array(Invidious::Recommendations::Video), mode : String = "balanced", page_size : Int32 = 40, generation : String = Random::Secure.hex(12))
    PG_DB.transaction do |txn|
      conn = txn.connection
      conn.exec(<<-SQL, email, fingerprint, items.to_json, mode, page_size, generation)
        INSERT INTO recommendation_feeds (email, fingerprint, updated, items, mode, page_size, generation)
        VALUES ($1, $2, now(), $3, $4, $5, $6)
        ON CONFLICT (email, mode) DO UPDATE SET fingerprint = $2,
          updated = now(), items = $3, page_size = $5, generation = $6
        SQL
      conn.exec(<<-SQL, email, fingerprint, items.to_json, mode, page_size, generation)
        INSERT INTO recommendation_feed_generations (email, fingerprint, updated, items, mode, page_size, generation)
        VALUES ($1, $2, now(), $3, $4, $5, $6)
        ON CONFLICT (email, generation) DO NOTHING
        SQL
    end
    generation
  end

  def delete(email : String, db = PG_DB)
    db.exec("DELETE FROM recommendation_feeds WHERE email = $1", email)
  end

  def forget_generations(email : String, db = PG_DB)
    db.exec("DELETE FROM recommendation_feed_generations WHERE email = $1", email)
  end

  def clear(email : String, db = PG_DB)
    delete(email, db)
    forget_generations(email, db)
    db.exec("DELETE FROM recommendation_impressions WHERE email = $1", email)
  end

  def prune_stale(max_age : Time::Span = 30.days)
    PG_DB.exec("DELETE FROM recommendation_feeds WHERE updated < $1", Time.utc - max_age)
    PG_DB.exec("DELETE FROM recommendation_feed_generations WHERE updated < now() - interval '1 day'")
    PG_DB.exec("DELETE FROM recommendation_impressions WHERE shown_at < now() - interval '7 days'")
    {"recommendation_feeds", "recommendation_feed_generations", "recommendation_impressions"}.each do |table|
      PG_DB.exec("DELETE FROM #{table} rf WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.email = rf.email)")
    end
  end
end

module Invidious::Database::RecommendationImpressions
  extend self

  def record(email : String, video_ids : Array(String))
    return if video_ids.empty?
    PG_DB.exec(<<-SQL, email, video_ids)
      INSERT INTO recommendation_impressions (email, video_id, shown_at)
        SELECT $1, unnest($2::text[]), now()
      ON CONFLICT (email, video_id) DO UPDATE SET shown_at = now()
      SQL
  end

  # Page delivery and actual visibility are different signals. No activity
  # is inferred from an API response or a preloaded page.
  def visible(email : String, ids : Array(String))
    return if ids.empty?
    PG_DB.exec(<<-SQL, email, ids)
      UPDATE recommendation_impressions SET
        visible_count = CASE WHEN visible_at > now() - interval '7 days' THEN least(visible_count + 1, 5) ELSE 1 END,
        visible_at = now()
      WHERE email = $1 AND video_id = ANY($2) AND shown_at > now() - interval '1 day'
        AND (visible_at IS NULL OR visible_at < now() - interval '1 day')
      SQL
  end

  def ignored_penalties(email : String) : Hash(String, Int32)
    PG_DB.query_all(<<-SQL, email, as: {String, Int32}).to_h
      SELECT i.video_id, round(least(12, (visible_count - 1) * 4) *
        power(0.5, extract(epoch FROM now() - visible_at) / 259200.0))::integer
      FROM recommendation_impressions i
      WHERE email = $1 AND visible_count >= 2 AND visible_at > now() - interval '7 days'
        AND NOT EXISTS (SELECT 1 FROM recommendation_seeds s WHERE s.email=i.email AND s.video_id=i.video_id)
      SQL
  end

  def select_recent(email : String) : Set(String)
    PG_DB.query_all("SELECT video_id FROM recommendation_impressions WHERE email = $1 AND shown_at >= now() - interval '1 day'", email, as: String).to_set
  end
end
