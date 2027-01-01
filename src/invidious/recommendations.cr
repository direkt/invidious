require "./recommendations/*"

module Invidious::Recommendations
  extend self

  CACHE_TTL                = 15.minutes
  MAX_VIDEO_AGE            = 90.days
  EVERGREEN_AGE            = 730.days
  SNAPSHOT_TTL             = 7.days
  SNAPSHOT_REFRESH_BATCH   =    4
  MAX_CACHE_ITEMS          =  400
  MAX_CANDIDATES           = 1200
  MAX_HISTORY_SEEDS        =   48
  RELATED_PER_SEED         =   15
  DISCOVERY_QUERY_LIMIT    =    8
  FEEDBACK_BOOST           =   35
  FEEDBACK_DEMOTION        =  -28
  DISCOVERY_TRENDING_TYPES = %w[gaming sports podcasts livestreams]
  DISCOVERY_STOP_WORDS     = %w[
    the and for with from that this your into onto over under about after before while where when what why how
    who are was were been being have has had not but you they them their his her our out off too very just more
    less than then new latest official full video videos stream livestream live shorts short clip clips watch
  ]

  record Diagnostics,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    feedback : Array(Invidious::Database::RecommendationFeedbackRecord),
    cached : Invidious::Database::RecommendationFeedCacheRecord?,
    source_counts : Hash(String, Int32),
    embedded_seed_count : Int64?,
    total_embedding_count : Int64?

  def diagnostics(user : Invidious::User) : Diagnostics
    seeds = Invidious::Database::RecommendationSeeds.select_recent(
      user.email,
      Invidious::Database::RecommendationSeeds::MAX_SEEDS
    )
    feedback = Invidious::Database::RecommendationFeedback.select(user.email)
    cached = Invidious::Database::RecommendationCaches.select(user.email)
    cached.try { |entry| filter_eligible!(entry.items, user, feedback) }
    source_counts = recommendation_source_counts(cached.try(&.items) || [] of Invidious::Recommendations::Video)

    Diagnostics.new(
      seeds,
      feedback,
      cached,
      source_counts,
      Invidious::Database::VideoEmbeddings.count_for_video_ids(seeds.map(&.video_id)),
      Invidious::Database::VideoEmbeddings.count
    )
  end

  def recommendation_source_counts(items : Array(Invidious::Recommendations::Video)) : Hash(String, Int32)
    counts = Hash(String, Int32).new(0)
    items.each { |item| counts[item.source.empty? ? "unknown" : item.source] += 1 }
    counts
  end

  struct Candidate
    property item : Invidious::Recommendations::Video
    property source : String
    property seed_video_id : String?
    property seed_title : String?
    property score_breakdown : Invidious::Recommendations::ScoreBreakdown
    property evergreen : Bool = false
    property discovery_terms : Array(String)?
    property primary_seed_weight : Int32 = 0

    def initialize(
      @item,
      @source,
      @seed_video_id = nil,
      @seed_title = nil,
      @score_breakdown = Invidious::Recommendations::ScoreBreakdown.new,
      @primary_seed_weight = 0,
    )
    end

    def score : Int32
      score_breakdown.total
    end
  end

  def record_watch(user : Invidious::User, video : ::Video, preferences : ::Preferences, watched_seconds : Int32 = 0)
    return :skipped unless preferences.use_watch_history_for_recommendations
    return :skipped if Invidious::Database::RecommendationFeedback.ignored?(user.email, video.id)

    keywords = extract_seed_keywords(video)

    Invidious::Database::RecommendationSeeds.upsert(
      user.email,
      video.id,
      video.title,
      preferences.locale,
      preferences.region,
      keywords,
      watched_seconds,
      video.length_seconds > 0 ? watched_seconds.to_f / video.length_seconds : 0.0
    )

    save_watch_snapshot(video)
    :stored
  rescue ex
    LOGGER.warn("recommendations.record_watch failed (#{ex.class})")
    :failed
  end

  private def save_watch_snapshot(video : ::Video)
    return if Invidious::Database::VideoRecommendations.fresh?(video.id)
    snapshot = video.related_videos.first(RELATED_PER_SEED).compact_map do |related_video|
      recommendation_from_related_video(related_video, metadata_source: "stored_related")
    end
    Invidious::Database::VideoRecommendations.upsert(video.id, snapshot)
  rescue ex
    LOGGER.warn("recommendations.watch_snapshot failed (#{ex.class})")
  end

  private def schedule_snapshot_refresh(
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    snapshot_lookup : Hash(String, Invidious::Database::RecommendationSnapshotRecord),
    preferences : ::Preferences,
  )
    stale_ids = [] of String

    seeds.each do |seed|
      break if stale_ids.size >= SNAPSHOT_REFRESH_BATCH

      snapshot = snapshot_lookup[seed.video_id]?
      if snapshot.nil? || (Time.utc - snapshot.updated) >= SNAPSHOT_TTL
        stale_ids << seed.video_id
      end
    end

    return if stale_ids.empty?

    region = preferences.region
    spawn do
      stale_ids.each do |video_id|
        begin
          video = get_playable_video(video_id, region: region)
          snapshot_items = video.related_videos.first(RELATED_PER_SEED).compact_map do |related_video|
            recommendation_from_related_video(related_video, metadata_source: "stored_related")
          end
          Invidious::Database::VideoRecommendations.upsert(video_id, snapshot_items)
        rescue ex
          LOGGER.warn("recommendations.snapshot_refresh failed for #{video_id}: #{ex.message}")
        end
      end
    end
  end

  def clear_user_data(email : String, db = PG_DB)
    Invidious::Database::RecommendationSeeds.clear(email, db)
    Invidious::Database::RecommendationFeedback.clear(email, db)
    Invidious::Database::RecommendationCaches.clear(email, db)
  end

  @@feed_locks = {} of String => {Mutex, Int32}
  @@feed_locks_mutex = Mutex.new

  def get_feed(user : Invidious::User, max_results = 40, page = 1, expose_debug = false,
               force_refresh = false, feed_mode = "balanced", generation : String? = nil)
    feed_mode = normalize_feed_mode(feed_mode)
    with_feed_lock(user.email, feed_mode) do
      get_feed_unlocked(user, max_results, page, expose_debug, force_refresh, feed_mode, generation)
    end
  end

  private def with_feed_lock(email, feed_mode, &)
    key = "#{email}\u0000#{feed_mode}"
    # Count waiters too, so a new caller cannot bypass a queued fiber.
    lock = @@feed_locks_mutex.synchronize do
      mutex, count = @@feed_locks[key]? || {Mutex.new, 0}
      @@feed_locks[key] = {mutex, count + 1}
      mutex
    end
    begin
      lock.synchronize { yield }
    ensure
      @@feed_locks_mutex.synchronize do
        _, remaining = @@feed_locks[key]
        if remaining == 1
          @@feed_locks.delete(key)
        else
          @@feed_locks[key] = {lock, remaining - 1}
        end
      end
    end
  end

  private def get_feed_unlocked(user : Invidious::User, max_results : Int32, page : Int32,
                                expose_debug : Bool, force_refresh : Bool, feed_mode : String, generation : String?)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    maybe_prune_orphans
    feedback = Invidious::Database::RecommendationFeedback.select(user.email)
    fingerprint = cache_fingerprint(user, feedback, feed_mode)
    cached = generation && !force_refresh ? Invidious::Database::RecommendationCaches.select_generation(user.email, generation, feed_mode, limit) : nil
    pinned = !cached.nil?
    cached ||= Invidious::Database::RecommendationCaches.select(user.email, feed_mode)
    continuation = page > 1 && cached && !force_refresh && (Time.utc - cached.updated) < 1.day
    fresh = cached && !cached.items.empty? && !force_refresh && cached.page_size == limit &&
            (pinned || continuation || (cached.fingerprint == fingerprint && (Time.utc - cached.updated) < CACHE_TTL))

    if fresh
      items = cached.not_nil!.items
      generation = cached.not_nil!.generation
    else
      seeds = user.preferences.use_watch_history_for_recommendations ? Invidious::Database::RecommendationSeeds.select_recent(user.email, MAX_HISTORY_SEEDS) : [] of Invidious::Database::RecommendationSeedRecord
      seen = Invidious::Database::RecommendationImpressions.select_recent(user.email)
      # A fresh generation already contains ranked, unseen pages. Reuse them
      # only while the signals and first-page source mix are still current.
      ready = if force_refresh && cached && cached.fingerprint == fingerprint && cached.page_size == limit &&
                 Time.utc - cached.updated < CACHE_TTL && seeds.none? { |seed| seed.watched_at >= cached.updated }
                ready_pages(cached.items, seen, user, feedback, feed_mode, limit)
              end
      seeds.reject! { |seed| Taste.abandoned?(seed.watched_at, seed.watched_seconds, seed.completion) }
      items = ready || build_items(user, seeds, feedback, MAX_CACHE_ITEMS,
        previously_seen: seen, jitter_nonce: force_refresh ? Random::Secure.hex(8) : nil,
        feed_mode: feed_mode, page_size: {limit, 1}.max)
      generation = Invidious::Database::RecommendationCaches.upsert(user.email, fingerprint, items, feed_mode, limit)
    end
    # Filter after slicing so changing a preference/feedback does not move an
    # already displayed video across page boundaries in a saved generation.
    page_items = paginate_items(items, page, limit)
    filter_eligible!(page_items, user, feedback)
    page_items.map! do |item|
      item.expose_debug = expose_debug
      item
    end
    Invidious::Database::RecommendationImpressions.record(user.email, page_items.map(&.id))
    {page_items, items.size, generation.not_nil!}
  end

  private def ready_pages(items, seen, user, feedback, mode, limit)
    return if limit <= 0 || items.size < 2 * limit
    # Only reuse complete pre-ranked pages, never a partial page with holes
    # caused by a block, watch or impression in another mode.
    remaining = [] of Invidious::Recommendations::Video
    items.each_slice(limit) do |page|
      shown = page.count { |item| seen.includes?(item.id) }
      return if shown > 0 && shown < page.size
      remaining.concat(page) if shown == 0
    end
    return if remaining.size < 2 * limit || remaining.size == items.size
    size = remaining.size
    filter_eligible!(remaining, user, feedback)
    return if remaining.size != size
    expected = page_targets(limit, mode)
    first = remaining.first(limit).map { |item| shelf(Candidate.new(item, item.source)) }.tally
    return unless expected.all? { |kind, amount| first.fetch(kind, 0) == amount }
    remaining
  end

  def filter_eligible!(items : Array(Invidious::Recommendations::Video), user : Invidious::User,
                       feedback : Array(Invidious::Database::RecommendationFeedbackRecord))
    subscribed = user.subscriptions.to_set
    watched = user.watched.to_set
    watched.concat(Invidious::Database::RecommendationSeeds.select_ids(user.email)) if user.preferences.use_watch_history_for_recommendations
    ignored = feedback.select { |f| f.action == "ignore" && f.target_type == "video" }.map(&.target_id).to_set
    hidden = feedback.select { |f| f.target_type == "video" && (f.action == "hide" || (f.action == "less" && Time.utc - f.updated < 14.days)) }.map(&.target_id).to_set
    blocked = feedback.select { |f| f.action == "block" && f.target_type == "channel" }.map(&.target_id).to_set
    rules = Invidious::ContentFilters.compile(user.preferences)
    content = ContentFilter.new(user.preferences, items.map(&.id))
    items.reject! do |item|
      history_disabled = !user.preferences.use_watch_history_for_recommendations &&
                         ({"history", "semantic"}.includes?(item.source) || (item.source == "explore_search" && !item.seed_video_id.to_s.empty?))
      history_disabled || ignored.includes?(item.seed_video_id.to_s) || !valid_channel_id?(item.ucid) || subscribed.includes?(item.ucid) || blocked.includes?(item.ucid) ||
        watched.includes?(item.id) || hidden.includes?(item.id) || !eligible_age?(item, item.source) ||
        short?(item, user.preferences.shorts_threshold) || content.blocked?(item) || Invidious::ContentFilters.blocked?(item, rules)
    end
  end

  def valid_channel_id?(id : String) : Bool
    id.matches?(/^UC[A-Za-z0-9_-]{22}$/)
  end

  @@last_orphan_prune = Time.unix(0)
  @@orphan_prune_mutex = Mutex.new

  private def maybe_prune_orphans
    now = Time.utc
    should_run = false
    @@orphan_prune_mutex.synchronize do
      if (now - @@last_orphan_prune) >= 6.hours
        @@last_orphan_prune = now
        should_run = true
      end
    end
    return unless should_run

    spawn do
      begin
        Invidious::Database::RecommendationCaches.prune_stale
        Invidious::Database::RecommendationSeeds.prune_orphans
        Invidious::Database::RecommendationFeedback.prune_orphans
      rescue ex
        LOGGER.warn("recommendations.prune_orphans failed: #{ex.message}")
      end
    end
  end

  private def build_items(
    user : Invidious::User,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    feedback : Array(Invidious::Database::RecommendationFeedbackRecord),
    count_needed : Int32,
    previously_seen : Set(String) = Set(String).new,
    jitter_nonce : String? = nil,
    feed_mode : String = "balanced",
    page_size : Int32 = 40,
  ) : Array(Invidious::Recommendations::Video)
    blocked_rules = Invidious::ContentFilters.compile(user.preferences)
    watched_lookup = Hash(String, Bool).new(false)
    user.watched.each { |video_id| watched_lookup[video_id] = true }
    if user.preferences.use_watch_history_for_recommendations
      Invidious::Database::RecommendationSeeds.select_ids(user.email).each { |video_id| watched_lookup[video_id] = true }
    end
    # Exclude only pages actually served within the cooldown, not unseen cached pages.
    previously_seen.each { |video_id| watched_lookup[video_id] = true }

    hidden_videos = Hash(String, Bool).new(false)
    boosted_channels = Hash(String, Bool).new(false)
    demoted_channels = Hash(String, Bool).new(false)
    blocked_channels = Hash(String, Bool).new(false)

    feedback.each do |entry|
      case {entry.action, entry.target_type}
      when {"hide", "video"}
        hidden_videos[entry.target_id] = true
      when {"less", "video"}
        hidden_videos[entry.target_id] = true if Time.utc - entry.updated < 14.days
      when {"boost", "channel"}
        boosted_channels[entry.target_id] = true
      when {"demote", "channel"}
        demoted_channels[entry.target_id] = true
      when {"block", "channel"}
        blocked_channels[entry.target_id] = true
      end
    end

    subscribed_lookup = Hash(String, Bool).new(false)
    user.subscriptions.each { |ucid| subscribed_lookup[ucid] = true }
    blocked_channels.each_key { |ucid| subscribed_lookup[ucid] = true }

    hidden_videos.each_key { |id| watched_lookup[id] = true }
    candidates = collect_history_candidates(user, seeds, watched_lookup, subscribed_lookup)
    apply_feedback!(candidates, hidden_videos, boosted_channels, demoted_channels)
    # Reserve room for up to 288 neighbors, 192 title matches and 400
    # independent picks even when every watch has a full related list.
    cap_candidate_pool!(candidates, history_pool_limit(feed_mode == "familiar" ? 640 : 880))
    embeddings = Invidious::Database::VideoEmbeddings
    personalize = CONFIG.semantic_recommendations_enabled && user.preferences.use_watch_history_for_recommendations
    profiles = personalize ? embeddings.taste_profiles(user.email) : [] of Taste::Profile
    unless profiles.empty?
      append_semantic!(candidates, user, profiles, watched_lookup, subscribed_lookup)
    end
    append_regional!(candidates, user, watched_lookup, subscribed_lookup)
    rotation = jitter_nonce || (Time.utc.to_unix // 86400).to_s
    append_catalog!(candidates, user, seeds, watched_lookup, subscribed_lookup, boosted_channels, rotation)
    if CONFIG.popular_enabled
      popular_videos.each do |video|
        break if candidates.size >= MAX_CANDIDATES
        next if candidates.has_key?(video.id) || watched_lookup[video.id] || subscribed_lookup[video.ucid]
        item = recommendation_from_channel_video(video, "popular")
        candidates[item.id] = Candidate.new(item, "popular")
      end
    end
    content = ContentFilter.new(user.preferences, candidates.keys)
    candidates.reject! do |_, candidate|
      item = candidate.item
      !eligible_age?(item, candidate.source) || !valid_channel_id?(item.ucid) ||
        subscribed_lookup[item.ucid] || short?(item, user.preferences.shorts_threshold) ||
        content.blocked?(item) || Invidious::ContentFilters.blocked?(item, blocked_rules)
    end
    apply_feedback!(candidates, hidden_videos, boosted_channels, demoted_channels)
    score_candidates!(candidates, user, seeds, profiles, subscribed_lookup.keys, feedback, feed_mode)
    apply_jitter!(candidates, user.email, jitter_nonce)
    ranked = candidates.values.sort_by! do |candidate|
      {candidate.score, candidate.item.published_unix || 0_i64, candidate.item.id}
    end
    ranked.reverse!
    mixed = mix_pages(ranked, page_size, subscribed_lookup, feed_mode, count_needed)

    mixed.first(count_needed).map do |candidate|
      item = candidate.item
      item.reason_text = recommendation_reason(candidate, user.preferences.locale)
      item.source = candidate.source
      item.seed_video_id = candidate.seed_video_id
      item.seed_title = candidate.seed_title if {"history", "explore_search", "topic"}.includes?(candidate.source)
      item.score_breakdown = candidate.score_breakdown
      item
    end
  end

  private def collect_history_candidates(
    user : Invidious::User,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    watched_lookup : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  ) : Hash(String, Candidate)
    candidates = Hash(String, Candidate).new
    return candidates if seeds.empty?

    snapshot_lookup = Hash(String, Invidious::Database::RecommendationSnapshotRecord).new
    Invidious::Database::VideoRecommendations.select(seeds.map(&.video_id)).each do |snapshot|
      snapshot_lookup[snapshot.source_video_id] = snapshot
    end

    schedule_snapshot_refresh(seeds, snapshot_lookup, user.preferences)

    ids = snapshot_lookup.values.flat_map { |s| s.recommendations.first(RELATED_PER_SEED).map(&.id) }.uniq!
    canonical = Invidious::Database::RecommendationCandidates.select(ids).to_h { |item| {item.id, item} }
    seeds.each do |seed|
      snapshot = snapshot_lookup[seed.video_id]?
      next unless snapshot

      strength = Invidious::Recommendations::Taste.watch_weight(seed.watched_at, seed.watched_seconds, seed.completion)
      base_seed_score = {(60 * strength).round.to_i32, 4}.max
      locale_bonus = (seed.locale && seed.locale == user.preferences.locale) ? 8 : 0
      region_bonus = (seed.region && seed.region == user.preferences.region) ? 8 : 0

      Invidious::Database::RecommendationCandidates.repair(snapshot.recommendations.first(RELATED_PER_SEED), canonical).each_with_index do |item, related_index|
        next if watched_lookup[item.id]
        next if !valid_channel_id?(item.ucid) || subscribed_lookup[item.ucid]
        next unless within_feed_age_limit?(item.published_time)
        next if short?(item, user.preferences.shorts_threshold)

        existing = candidates[item.id]?
        candidate = existing || Candidate.new(item, "history", seed.video_id, seed.video_title)

        occurrence_boost = existing ? 14 : 24
        slot_boost = {20 - related_index, 1}.max
        seed_weight = base_seed_score + slot_boost

        candidate.score_breakdown.cooccurrence = {candidate.score_breakdown.cooccurrence + occurrence_boost, 60}.min
        candidate.score_breakdown.seed_recency = {candidate.score_breakdown.seed_recency, seed_weight}.max
        candidate.score_breakdown.freshness = {candidate.score_breakdown.freshness, freshness_score(item)}.max
        candidate.score_breakdown.locale_match = {candidate.score_breakdown.locale_match, locale_bonus}.max
        candidate.score_breakdown.region_match = {candidate.score_breakdown.region_match, region_bonus}.max
        candidate.score_breakdown.popularity = {candidate.score_breakdown.popularity, popularity_score(item)}.max
        if seed_weight > candidate.primary_seed_weight
          candidate.seed_video_id = seed.video_id
          candidate.seed_title = seed.video_title
          candidate.primary_seed_weight = seed_weight
        end

        candidates[item.id] = candidate
      end
    end

    candidates
  end

  private def append_semantic!(candidates, user, profiles, excluded, blocked)
    catalog = Invidious::Database::RecommendationCandidates
    embeddings = Invidious::Database::VideoEmbeddings
    channels = (blocked.keys + candidates.values.map(&.item.ucid)).uniq
    {false, true}.each do |older|
      limit = older ? 24 : 264
      neighbors = embeddings.select_nearest(user.email, (excluded.keys + candidates.keys).uniq,
        limit, channels, user.preferences.shorts_threshold, profiles, older)
      videos = catalog.select(neighbors.map(&.video_id)).to_h { |item| {item.id, item} }
      neighbors.each do |neighbor|
        item = videos[neighbor.video_id]?
        next unless item
        candidate = Candidate.new(item, "semantic", nil, "interest:#{neighbor.profile}")
        candidate.evergreen = older
        candidates[item.id] = candidate
        channels << item.ucid
      end
    end
  end

  private def score_candidates!(candidates, user, seeds, profiles, excluded_channels, feedback, feed_mode)
    return if candidates.empty?
    ids = candidates.keys
    embeddings = Invidious::Database::VideoEmbeddings
    secondary = Hash(String, Float64).new
    similarities = embeddings.compute_similarities(user.email, ids, profiles, secondary)
    calibration = profiles.empty? ? Taste.calibrate([] of Float64) : embeddings.calibration(profiles, excluded_channels, user.preferences.shorts_threshold)
    tracking = user.preferences.use_watch_history_for_recommendations
    ignored = tracking ? Invidious::Database::RecommendationImpressions.ignored_penalties(user.email) : Hash(String, Int32).new
    negatives = if CONFIG.semantic_recommendations_enabled && (tracking || feedback.any? { |f| f.action == "less" })
                  embeddings.topic_penalties(user.email, ids, tracking)
                else
                  Hash(String, Int32).new
                end
    creators = Invidious::Database::RecommendationCandidates.creator_signals(similarities.keys)
    familiar_terms = Set(String).new
    seeds.each do |seed|
      familiar_terms.concat(topic_terms(seed.video_title))
      seed.keywords.each { |keyword| familiar_terms.concat(topic_terms(keyword)) }
    end
    candidates.each do |id, candidate|
      score = candidate.score_breakdown
      score.freshness = freshness_score(candidate.item)
      score.popularity = popularity_score(candidate.item)
      score.interest_penalty = -(ignored.fetch(id, 0) + negatives.fetch(id, 0))
      similarity = similarities[id]?
      if feed_mode != "familiar"
        # A small catalog can fit entirely in the nearest-neighbor query.
        # Keep distant recent videos available for independent discovery.
        if candidate.source == "semantic" && !candidate.evergreen && similarity && calibration.bonus(similarity) == 0
          candidate.source = "catalog"
          candidate.seed_title = nil
        end
        if shelf(candidate).general?
          candidates[id] = score_discovery(candidate, familiar_terms, similarity, calibration)
          next
        end
      end
      if similarity
        score.semantic_affinity = calibration.bonus(similarity)
        if score.semantic_affinity >= 16
          small, rising = creators.fetch(id, {false, false})
          score.discovery_boost += 8 if small
          score.discovery_boost += 12 if rising
          if secondary.fetch(id, 0.0) > calibration.median + 0.03
            score.discovery_boost += feed_mode == "explore" ? 12 : 6
          end
        end
      end
    end
    candidates.reject! do |_, candidate|
      # A weak nearest neighbor is still a weak match, even on a small index.
      candidate.source == "semantic" && candidate.score_breakdown.semantic_affinity < (candidate.evergreen ? 36 : 1)
    end
  end

  private def apply_feedback!(
    candidates : Hash(String, Candidate),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
  )
    hidden_videos.each_key do |video_id|
      candidates.delete(video_id)
    end

    candidates.each do |candidate_id, candidate|
      candidates[candidate_id] = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
    end
  end

  private def apply_jitter!(candidates : Hash(String, Candidate), email : String, nonce : String? = nil)
    bucket = nonce || (Time.utc.to_unix // 86400).to_s
    range = nonce ? 10 : 5
    candidates.each do |id, candidate|
      digest = sha256("#{email}\u0000#{id}\u0000#{bucket}")
      slice = digest[0, 4].to_i64(base: 16)
      candidate.score_breakdown.jitter = (slice % range).to_i32
    end
  end

  private def apply_channel_feedback(
    candidate : Candidate,
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
  ) : Candidate
    if boosted_channels[candidate.item.ucid]
      candidate.score_breakdown.feedback = FEEDBACK_BOOST
    elsif demoted_channels[candidate.item.ucid]
      candidate.score_breakdown.feedback = FEEDBACK_DEMOTION
    end

    candidate
  end

  private def recommendation_reason(candidate : Candidate, locale : String?) : String
    case candidate.source
    when "history"
      if seed_title = candidate.seed_title
        if !seed_title.empty?
          return I18n.translate(locale, "recommendation_reason_because_watched", {"title" => seed_title})
        end
      end

      return I18n.translate(locale, "recommendation_reason_from_recent_watches")
    when "boosted"
      return I18n.translate(locale, "recommendation_reason_boosted")
    when "catalog"
      return I18n.translate(locale, "recommendation_reason_catalog")
    when "explore_search"
      if seed_title = candidate.seed_title
        if !seed_title.empty?
          return I18n.translate(locale, "recommendation_reason_from_discovery_search", {"title" => seed_title})
        end
      end

      return I18n.translate(locale, "recommendation_reason_from_discovery_search_generic")
    when "semantic"
      return I18n.translate(locale, "recommendation_reason_evergreen") if candidate.evergreen
      return I18n.translate(locale, "recommendation_reason_from_semantic")
    when "trending"
      return I18n.translate(locale, "recommendation_reason_from_trending")
    when "topic"
      return I18n.translate(locale, "recommendation_reason_topic", {"topic" => candidate.seed_title.to_s})
    when "popular"
      return I18n.translate(locale, "recommendation_reason_from_popular")
    else
      return ""
    end
  end

  private def freshness_score(item : Invidious::Recommendations::Video) : Int32
    published = item.published_time
    return 0 unless published

    age_days = (Time.utc - published).total_days
    return 0 if age_days < 0

    (24 * (0.5 ** (age_days / 14.0))).round.to_i
  end

  private def popularity_score(item : Invidious::Recommendations::Video) : Int32
    views = item.views || 0_i64
    return 0 if views <= 0

    score = ((Math.log10(views.to_f) * 3) - 9).round.to_i32
    score = 0 if score < 0
    score > 16 ? 16 : score
  end

  # Settings that change which videos are eligible or how they rank. Watch
  # history and new uploads are deliberately absent: watching a video must not
  # invalidate the page the viewer is about to return to (watched videos are
  # filtered at serve time), and history is picked up when CACHE_TTL expires.
  # Public so this contract can be covered without database fixtures.
  def cache_fingerprint(
    user : Invidious::User,
    feedback : Array(Invidious::Database::RecommendationFeedbackRecord),
    feed_mode : String,
  ) : String
    parts = [] of String
    parts << "alg:personalized_v12"
    parts << CONFIG.semantic_recommendations_enabled.to_s
    parts << Invidious::Database::VideoEmbeddings.fingerprint_prefix if CONFIG.semantic_recommendations_enabled
    parts << feed_mode
    parts << page_targets(100, feed_mode).values.join(",") if feed_mode == "explore"
    parts << (Time.utc.to_unix // 86400).to_s
    parts << user.preferences.locale
    parts << user.preferences.region.to_s
    parts << user.preferences.shorts_threshold.to_s
    parts << user.preferences.use_watch_history_for_recommendations.to_s
    parts << user.preferences.for_you_english_only.to_s
    parts << user.preferences.for_you_hide_gaming.to_s
    parts << sha256(user.preferences.blocked_channels.map(&.downcase).sort!.join("\u0000"))
    parts << sha256(user.preferences.blocked_phrases.map(&.downcase).sort!.join("\u0000"))
    parts << sha256(user.subscriptions.sort.join("\u0000"))
    parts << feedback.map { |entry| "#{entry.action}:#{entry.target_type}:#{entry.target_id}:#{entry.updated.to_unix}" }.join("\u0000")

    sha256(parts.join("\u0001"))
  end

  private def normalize_feed_mode(mode : String) : String
    {"familiar", "balanced", "explore"}.includes?(mode) ? mode : "balanced"
  end

  # Public so the feed-wide age contract can be covered without database fixtures.
  def within_feed_age_limit?(published_time : Time?, now : Time = Time.utc) : Bool
    return false unless published_time

    published_time >= now - MAX_VIDEO_AGE && published_time <= now
  end

  # Enforce the discovery-feed contract on persisted cache entries as well as
  # newly built feeds. This protects users immediately after subscribing even
  # when an older recommendation cache still contains that channel.
  def reject_subscribed!(items : Array(Invidious::Recommendations::Video), subscriptions : Array(String))
    return if items.empty? || subscriptions.empty?

    subscribed = subscriptions.to_set
    items.reject! { |item| subscribed.includes?(item.ucid) }
  end

  def eligible_age?(item, source)
    published = item.published_time
    return false unless published
    return true if within_feed_age_limit?(published)
    source == "semantic" && !item.live_now && (Time.utc - published).in?(MAX_VIDEO_AGE..EVERGREEN_AGE)
  end

  private def short?(item, threshold)
    (threshold > 0 && item.is_short) || short_form_video?(item, threshold)
  end

  # Public so the capacity invariant can be covered without database fixtures.
  def history_pool_limit(discovery_target : Int32) : Int32
    MAX_CANDIDATES - discovery_target.clamp(0, MAX_CANDIDATES)
  end

  private def cap_candidate_pool!(candidates : Hash(String, Candidate), limit : Int32)
    return if candidates.size <= limit

    retained = candidates.values
    retained.sort_by! do |candidate|
      {candidate.score, candidate.item.published_unix || 0_i64, candidate.item.id}
    end
    retained = retained.last(limit)
    candidates.clear
    retained.each { |candidate| candidates[candidate.item.id] = candidate }
  end

  private alias DiscoveryQuery = NamedTuple(query: String, seed_video_id: String, seed_title: String)

  private def merge_unique_queries(
    existing : Array(DiscoveryQuery),
    extra : Array(DiscoveryQuery),
  )
    seen = Hash(String, Bool).new(false)
    existing.each { |q| seen[q[:query]] = true }

    merged = existing.dup
    extra.each do |q|
      next if seen[q[:query]]
      merged << q
      seen[q[:query]] = true
    end

    merged
  end

  private def extract_search_videos(items : Array(SearchItem)) : Array(SearchVideo)
    videos = [] of SearchVideo
    items.each do |item|
      case item
      when SearchVideo
        videos << item
      when Category
        videos.concat(item.contents.select(SearchVideo))
      end
    end

    videos
  end

  private def subscription_discovery_queries(user : Invidious::User, limit : Int32)
    queries = [] of DiscoveryQuery
    return queries if limit <= 0 || user.subscriptions.empty?

    titles = PG_DB.query_all(
      "SELECT DISTINCT ON (ucid) title FROM channel_videos WHERE ucid = ANY($1) ORDER BY ucid, published DESC LIMIT $2",
      user.subscriptions, limit * 4, as: String
    )

    seen = Hash(String, Bool).new(false)
    titles.each do |title|
      next if title.empty?
      topic_query = discovery_query_from_title(title)
      next unless topic_query
      next if seen[topic_query]

      queries << {
        query:         topic_query,
        seed_video_id: "",
        seed_title:    title,
      }
      seen[topic_query] = true

      break if queries.size >= limit
    end

    queries
  rescue ex
    LOGGER.warn("recommendations.subscription_discovery_queries failed (#{ex.class})")
    [] of DiscoveryQuery
  end

  private def discovery_queries(seeds : Array(Invidious::Database::RecommendationSeedRecord))
    queries = [] of DiscoveryQuery
    seen = Hash(String, Bool).new(false)

    seeds.each do |seed|
      topic_query = discovery_query_from_seed(seed)
      next unless topic_query
      next if seen[topic_query]

      queries << {
        query:         topic_query,
        seed_video_id: seed.video_id,
        seed_title:    seed.video_title,
      }
      seen[topic_query] = true

      break if queries.size >= DISCOVERY_QUERY_LIMIT
    end

    queries
  end

  private def extract_seed_keywords(video : ::Video) : Array(String)
    raw_keywords = [] of String
    video.keywords.each do |kw|
      raw_keywords << kw.to_s if !kw.to_s.empty?
    end

    genre = video.genre.to_s
    raw_keywords << genre unless genre.empty?

    cleaned = [] of String
    seen = Hash(String, Bool).new(false)

    raw_keywords.each do |kw|
      normalized = kw.strip
      next if normalized.empty? || normalized.size > 60
      key = normalized.downcase
      next if seen[key]

      cleaned << normalized
      seen[key] = true
      break if cleaned.size >= 12
    end

    cleaned
  rescue
    [] of String
  end

  private def discovery_query_from_seed(seed : Invidious::Database::RecommendationSeedRecord) : String?
    seed.keywords.each do |kw|
      query = discovery_query_from_keyword(kw)
      return query if query
    end

    discovery_query_from_title(seed.video_title)
  end

  private def discovery_query_from_keyword(keyword : String) : String?
    cleaned = keyword.downcase.strip
    return if cleaned.empty? || cleaned.size < 3

    tokens = cleaned.split(/\s+/).reject do |token|
      token.empty? || DISCOVERY_STOP_WORDS.includes?(token) || token.size < 2 || !!token.match(/^\d+$/)
    end

    return if tokens.empty?
    query = tokens.first(4).join(" ")
    query.empty? ? nil : query
  end

  private def discovery_query_from_title(title : String) : String?
    cleaned = title.downcase
      .gsub(/\[[^\]]*\]|\([^\)]*\)/, " ")
      .gsub(/[^\p{L}\p{N}\s#+]/, " ")
      .gsub(/\s+/, " ")
      .strip

    return if cleaned.empty?

    tokens = cleaned.split(' ').reject do |token|
      DISCOVERY_STOP_WORDS.includes?(token) ||
        token.size < 2 ||
        !!token.match(/^\d+$/)
    end

    tokens = tokens.uniq
    return if tokens.empty?

    query = tokens.first(4).join(" ")

    query
  end

  private def recommendation_from_related_video(related_video : Hash(String, String), metadata_source : String) : Invidious::Recommendations::Video?
    video_id = related_video["id"]?
    return if video_id.nil? || video_id.empty?

    published_unix = nil
    if raw_value = related_video["published"]?
      unless raw_value.empty?
        begin
          published_unix = Time.parse_rfc3339(raw_value).to_unix
        rescue
          begin
            published_unix = decode_date(raw_value).to_unix
          rescue
            published_unix = nil
          end
        end
      end
    end

    views = nil
    if raw_value = related_video["short_view_count"]?
      views = short_text_to_number(raw_value) unless raw_value.empty?
    end

    length_seconds = nil
    if raw_value = related_video["length_seconds"]?
      length_seconds = raw_value.to_i? unless raw_value.empty?
    end

    Invidious::Recommendations::Video.new(
      id: video_id,
      title: related_video["title"]? || "",
      author: related_video["author"]? || "",
      ucid: related_video["ucid"]? || "",
      length_seconds_value: length_seconds,
      published_unix: published_unix,
      views: views,
      author_verified: related_video["author_verified"]? == "true",
      metadata_source: metadata_source,
    )
  end

  private def recommendation_from_search_video(video : SearchVideo, metadata_source : String) : Invidious::Recommendations::Video
    Invidious::Recommendations::Video.new(
      id: video.id,
      title: video.title,
      author: video.author,
      ucid: video.ucid,
      description_html: video.description_html,
      length_seconds_value: video.length_seconds,
      published_unix: video.published.to_unix,
      views: video.views,
      author_verified: video.author_verified,
      author_thumbnail: video.author_thumbnail,
      live_now: video.badges.live_now?,
      premiere_timestamp_unix: video.premiere_timestamp.try &.to_unix,
      metadata_source: metadata_source,
    )
  end

  private def recommendation_from_channel_video(video : ChannelVideo, metadata_source : String) : Invidious::Recommendations::Video
    item = Invidious::Recommendations::Video.new(
      id: video.id,
      title: video.title,
      author: video.author,
      ucid: video.ucid,
      length_seconds_value: video.length_seconds,
      published_unix: video.published.to_unix,
      views: video.views,
      live_now: video.live_now,
      premiere_timestamp_unix: video.premiere_timestamp.try &.to_unix,
      metadata_source: metadata_source,
    )
    item.is_short = video.is_short
    item
  end
end
