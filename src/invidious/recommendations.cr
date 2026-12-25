module Invidious::Recommendations
  extend self

  CACHE_TTL                           = 15.minutes
  MAX_VIDEO_AGE                       = 90.days
  SNAPSHOT_TTL                        = 7.days
  SNAPSHOT_REFRESH_BATCH              =    4
  MAX_CACHE_ITEMS                     =  400
  MAX_CANDIDATES                      = 1200
  MAX_HISTORY_SEEDS                   =   48
  RELATED_PER_SEED                    =   15
  PER_CHANNEL_LIMIT                   =    1
  PER_SEED_LIMIT                      =    3
  DISCOVERY_QUERY_LIMIT               =    5
  DISCOVERY_RESULTS_PER_QUERY         =    6
  DISCOVERY_TRENDING_RESULTS_PER_TYPE =    8
  DISCOVERY_POPULAR_QUERY_LIMIT       =    4
  DISCOVERY_POPULAR_RESULTS_PER_QUERY =    8
  SEMANTIC_DISCOVERY_PERCENT          =   70
  FEEDBACK_BOOST                      =   35
  FEEDBACK_DEMOTION                   =  -28
  DISCOVERY_TRENDING_TYPES            = %w(gaming sports podcasts livestreams)
  YOUTUBE_POPULAR_QUERIES             = %w(
    music gaming sports comedy technology science film travel food education documentary news
  )
  DISCOVERY_STOP_WORDS = %w(
    the and for with from that this your into onto over under about after before while where when what why how
    who are was were been being have has had not but you they them their his her our out off too very just more
    less than then new latest official full video videos stream livestream live shorts short clip clips watch
  )

  record Diagnostics,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    feedback : Array(Invidious::Database::RecommendationFeedbackRecord),
    cached : Invidious::Database::RecommendationFeedCacheRecord?,
    source_counts : Hash(String, Int32),
    embedded_seed_count : Int64,
    total_embedding_count : Int64

  def diagnostics(user : Invidious::User) : Diagnostics
    seeds = Invidious::Database::RecommendationSeeds.select_recent(
      user.email,
      Invidious::Database::RecommendationSeeds::MAX_SEEDS
    )
    feedback = Invidious::Database::RecommendationFeedback.select(user.email)
    cached = Invidious::Database::RecommendationCaches.select(user.email)
    cached.try { |entry| reject_subscribed!(entry.items, user.subscriptions) }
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
    return unless preferences.use_watch_history_for_recommendations

    snapshot = video.related_videos.first(RELATED_PER_SEED).compact_map do |related_video|
      recommendation_from_related_video(related_video, metadata_source: "stored_related")
    end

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

    Invidious::Database::VideoRecommendations.upsert(video.id, snapshot)
  rescue ex
    LOGGER.warn("recommendations.record_watch failed for #{user.email}: #{ex.message}")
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
          video = get_video(video_id, region: region)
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

  def clear_user_data(email : String)
    Invidious::Database::RecommendationSeeds.clear(email)
    Invidious::Database::RecommendationFeedback.clear(email)
    Invidious::Database::RecommendationCaches.clear(email)
  end

  @@feed_locks = Hash(String, Mutex).new
  @@feed_locks_mutex = Mutex.new

  def get_feed(user : Invidious::User, max_results = 40, page = 1, expose_debug = false,
               force_refresh = false, feed_mode = "balanced", generation : String? = nil)
    feed_mode = normalize_feed_mode(feed_mode)
    lock = @@feed_locks_mutex.synchronize do
      @@feed_locks["#{user.email}\u0000#{feed_mode}"] ||= Mutex.new
    end
    lock.synchronize do
      get_feed_unlocked(user, max_results, page, expose_debug, force_refresh, feed_mode, generation)
    end
  end

  private def get_feed_unlocked(user : Invidious::User, max_results : Int32, page : Int32,
                                expose_debug : Bool, force_refresh : Bool, feed_mode : String, generation : String?)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    maybe_prune_orphans
    seeds = user.preferences.use_watch_history_for_recommendations ? Invidious::Database::RecommendationSeeds.select_recent(user.email, MAX_HISTORY_SEEDS) : [] of Invidious::Database::RecommendationSeedRecord
    feedback = Invidious::Database::RecommendationFeedback.select(user.email)
    fingerprint = cache_fingerprint(user, seeds, feedback, feed_mode)
    cached = generation && !force_refresh ? Invidious::Database::RecommendationCaches.select_generation(user.email, generation, feed_mode, limit) : nil
    cached ||= Invidious::Database::RecommendationCaches.select(user.email, feed_mode)
    pinned = !force_refresh && generation && cached && cached.generation == generation
    continuation = page > 1 && cached && !force_refresh && (Time.utc - cached.updated) < 1.day
    fresh = cached && !force_refresh && cached.page_size == limit &&
            (pinned || continuation || (cached.fingerprint == fingerprint && (Time.utc - cached.updated) < CACHE_TTL))

    unless fresh
      seen = Invidious::Database::RecommendationImpressions.select_recent(user.email)
      # Build the generation once. Page 2 never enlarges and reranks page 1.
      items = build_items(user, seeds, feedback, MAX_CACHE_ITEMS,
        previously_seen: seen, jitter_nonce: force_refresh ? Random::Secure.hex(8) : nil,
        force_snapshot_refresh: force_refresh, feed_mode: feed_mode, page_size: {limit, 1}.max)
      generation = Invidious::Database::RecommendationCaches.upsert(user.email, fingerprint, items, feed_mode, limit)
      cached = Invidious::Database::RecommendationCaches.select(user.email, feed_mode)
    end
    entry = cached.not_nil!
    # Filter after slicing so changing a preference/feedback does not move an
    # already displayed video across page boundaries in a saved generation.
    page_items = paginate_items(entry.items, page, limit)
    filter_eligible!(page_items, user, feedback)
    page_items.map! do |item|
      item.expose_debug = expose_debug
      item
    end
    Invidious::Database::RecommendationImpressions.record(user.email, page_items.map(&.id))
    {page_items, entry.items.size, entry.generation}
  end

  def filter_eligible!(items : Array(Invidious::Recommendations::Video), user : Invidious::User,
                       feedback : Array(Invidious::Database::RecommendationFeedbackRecord))
    subscribed = user.subscriptions.to_set
    watched = user.watched.to_set
    watched.concat(Invidious::Database::RecommendationSeeds.select_ids(user.email))
    hidden = feedback.select { |f| f.action == "hide" && f.target_type == "video" }.map(&.target_id).to_set
    blocked = feedback.select { |f| f.action == "block" && f.target_type == "channel" }.map(&.target_id).to_set
    rules = Invidious::ContentFilters.compile(user.preferences)
    items.reject! do |item|
      history_disabled = !user.preferences.use_watch_history_for_recommendations &&
                         ({"history", "semantic"}.includes?(item.source) || (item.source == "explore_search" && !item.seed_video_id.to_s.empty?))
      history_disabled || !valid_channel_id?(item.ucid) || subscribed.includes?(item.ucid) || blocked.includes?(item.ucid) ||
        watched.includes?(item.id) || hidden.includes?(item.id) || !within_feed_age_limit?(item.published_time) ||
        short_form_video?(item, user.preferences.shorts_threshold) || Invidious::ContentFilters.blocked?(item, rules)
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
    force_snapshot_refresh : Bool = false,
    feed_mode : String = "balanced",
    page_size : Int32 = 40,
  ) : Array(Invidious::Recommendations::Video)
    blocked_rules = Invidious::ContentFilters.compile(user.preferences)
    watched_lookup = Hash(String, Bool).new(false)
    user.watched.each { |video_id| watched_lookup[video_id] = true }
    Invidious::Database::RecommendationSeeds.select_ids(user.email).each { |video_id| watched_lookup[video_id] = true }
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

    desired_candidates = (count_needed * 3).clamp(30, MAX_CANDIDATES)
    discovery_target = discovery_pool_target(count_needed, feed_mode)
    refresh_snapshots_synchronously(seeds, user.preferences) if force_snapshot_refresh
    candidates = collect_history_candidates(user, seeds, watched_lookup, subscribed_lookup)

    apply_feedback!(candidates, hidden_videos, boosted_channels, demoted_channels)
    cap_candidate_pool!(candidates, history_pool_limit(discovery_target))
    append_discovery_candidates!(
      candidates,
      user,
      seeds,
      discovery_target,
      watched_lookup,
      hidden_videos,
      boosted_channels,
      demoted_channels,
      subscribed_lookup
    )
    append_popular_fallbacks!(candidates, desired_candidates, watched_lookup, hidden_videos, boosted_channels, demoted_channels, subscribed_lookup)

    if CONFIG.semantic_recommendations_enabled && user.preferences.use_watch_history_for_recommendations
      apply_semantic_affinity!(candidates, user.email)
    end
    apply_jitter!(candidates, user.email, jitter_nonce)

    ranked = candidates.values.sort_by do |candidate|
      {candidate.score, candidate.item.published_unix || 0_i64, candidate.item.id}
    end
    ranked.reverse!
    ranked.reject! { |candidate| !within_feed_age_limit?(candidate.item.published_time) }
    ranked.reject! { |candidate| !valid_channel_id?(candidate.item.ucid) || subscribed_lookup[candidate.item.ucid] }
    ranked.reject! { |candidate| short_form_video?(candidate.item, user.preferences.shorts_threshold) }

    if blocked_rules.active?
      ranked.reject! { |candidate| Invidious::ContentFilters.blocked?(candidate.item, blocked_rules) }
    end

    diversified = diversify(ranked, desired_candidates)
    mixed = mix_pages(diversified, page_size, subscribed_lookup, feed_mode)

    mixed.first(count_needed).map do |candidate|
      item = candidate.item
      item.reason_text = recommendation_reason(candidate, user.preferences.locale)
      item.source = candidate.source
      item.seed_video_id = candidate.seed_video_id
      item.seed_title = candidate.seed_title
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

    seeds.each do |seed|
      snapshot = snapshot_lookup[seed.video_id]?
      next unless snapshot

      strength = Invidious::Recommendations::Taste.watch_weight(seed.watched_at, seed.watched_seconds, seed.completion)
      base_seed_score = {(60 * strength).round.to_i32, 4}.max
      locale_bonus = (seed.locale && seed.locale == user.preferences.locale) ? 8 : 0
      region_bonus = (seed.region && seed.region == user.preferences.region) ? 8 : 0

      Invidious::Database::RecommendationCandidates.repair(snapshot.recommendations.first(RELATED_PER_SEED)).each_with_index do |item, related_index|
        next if watched_lookup[item.id]
        next if !valid_channel_id?(item.ucid) || subscribed_lookup[item.ucid]
        next unless within_feed_age_limit?(item.published_time)
        next if short_form_video?(item, user.preferences.shorts_threshold)

        existing = candidates[item.id]?
        candidate = existing || Candidate.new(item, "history", seed.video_id, seed.video_title)

        occurrence_boost = existing ? 14 : 24
        slot_boost = {20 - related_index, 1}.max
        seed_weight = base_seed_score + slot_boost

        candidate.score_breakdown.cooccurrence += occurrence_boost
        candidate.score_breakdown.seed_recency += seed_weight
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

  private def append_discovery_candidates!(
    candidates : Hash(String, Candidate),
    user : Invidious::User,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    discovery_target : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  )
    return if discovery_target <= 0

    semantic_budget = (discovery_target * SEMANTIC_DISCOVERY_PERCENT) // 100
    semantic_budget = 1 if discovery_target > 0 && semantic_budget < 1
    added = append_semantic_discovery_candidates!(
      candidates,
      user,
      semantic_budget,
      watched_lookup,
      hidden_videos,
      boosted_channels,
      demoted_channels,
      subscribed_lookup
    )

    remaining = discovery_target - added
    return if remaining <= 0

    popular_budget = {remaining, youtube_popular_slots_target(discovery_target)}.min
    added += append_youtube_popular_discovery!(
      candidates,
      user,
      popular_budget,
      watched_lookup,
      hidden_videos,
      boosted_channels,
      demoted_channels,
      subscribed_lookup
    )

    remaining = discovery_target - added
    return if remaining <= 0

    trending_budget = {remaining, trending_slots_target(discovery_target)}.min
    added += append_trending_discovery!(
      candidates,
      user,
      trending_budget,
      watched_lookup,
      hidden_videos,
      boosted_channels,
      demoted_channels,
      subscribed_lookup
    )

    remaining = discovery_target - added
    return if remaining <= 0

    append_search_discovery!(
      candidates,
      user,
      seeds,
      remaining,
      watched_lookup,
      hidden_videos,
      boosted_channels,
      demoted_channels,
      subscribed_lookup
    )
  end

  private def append_semantic_discovery_candidates!(
    candidates : Hash(String, Candidate),
    user : Invidious::User,
    discovery_target : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  ) : Int32
    return 0 unless CONFIG.semantic_recommendations_enabled
    return 0 unless user.preferences.use_watch_history_for_recommendations
    return 0 if discovery_target <= 0

    excluded_ids = candidates.keys
    excluded_ids.concat(watched_lookup.keys)
    excluded_ids.concat(hidden_videos.keys)
    neighbors = Invidious::Database::VideoEmbeddings.select_nearest(
      user.email,
      excluded_ids.uniq,
      discovery_target * 3,
      (subscribed_lookup.keys + candidates.values.map(&.item.ucid)).uniq,
      user.preferences.shorts_threshold
    )
    return 0 if neighbors.empty?

    videos = Invidious::Database::RecommendationCandidates.select(neighbors.map(&.video_id))
    video_lookup = videos.to_h { |video| {video.id, video} }
    added = 0

    neighbors.each do |neighbor|
      break if added >= discovery_target || candidates.size >= MAX_CANDIDATES
      video = video_lookup[neighbor.video_id]?
      next unless video
      next if watched_lookup[video.id] || hidden_videos[video.id] || candidates.has_key?(video.id)
      next if subscribed_lookup[video.ucid]
      next if short_form_video?(video, user.preferences.shorts_threshold)

      item = video
      item.metadata_source = "semantic_index"
      candidate = Candidate.new(item, "semantic", nil, "interest:#{neighbor.profile}")
      candidate.score_breakdown.semantic_affinity = {(neighbor.similarity * SEMANTIC_AFFINITY_WEIGHT).round.to_i32, 0}.max
      candidate.score_breakdown.freshness = freshness_score(item)
      candidate.score_breakdown.popularity = popularity_score(item)
      candidate = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
      candidates[item.id] = candidate
      added += 1
    end

    added
  rescue ex
    LOGGER.warn("recommendations.semantic_discovery failed for #{user.email}: #{ex.message}")
    0
  end

  private def append_youtube_popular_discovery!(
    candidates : Hash(String, Candidate),
    user : Invidious::User,
    discovery_target : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  ) : Int32
    return 0 if discovery_target <= 0

    search_filters = Invidious::Search::Filters.new(
      type: Invidious::Search::Filters::Type::Video,
      date: Invidious::Search::Filters::Date::Week,
      sort: Invidious::Search::Filters::Sort::Views,
    )
    search_params = search_filters.to_yt_params(page: 1)
    client_config = YoutubeAPI::ClientConfig.new(region: user.preferences.region || "US")
    added = 0

    youtube_popular_queries(user.email).each_with_index do |query, query_index|
      break if added >= discovery_target || candidates.size >= MAX_CANDIDATES

      begin
        initial_data = YoutubeAPI.search(query, search_params, client_config: client_config)
        items, _ = extract_items(initial_data)
        Invidious::Database::RecommendationCandidates.upsert(extract_search_videos(items).map { |item| recommendation_from_search_video(item, "discovery_catalog") })
      rescue ex
        LOGGER.warn("recommendations.youtube_popular_discovery failed for #{user.email} query=#{query}: #{ex.message}")
        next
      end

      query_added = 0
      extract_search_videos(items).each_with_index do |item, index|
        break if added >= discovery_target || candidates.size >= MAX_CANDIDATES
        break if query_added >= DISCOVERY_POPULAR_RESULTS_PER_QUERY
        next if short_form_video?(item, user.preferences.shorts_threshold)
        next if watched_lookup[item.id] || hidden_videos[item.id] || candidates.has_key?(item.id)
        next if !valid_channel_id?(item.ucid) || subscribed_lookup[item.ucid]

        recommendation = recommendation_from_search_video(item, metadata_source: "youtube_popular")
        candidate = Candidate.new(recommendation, "youtube_popular", nil, query)
        candidate.score_breakdown.fallback_boost = {30 - query_index * 2 - index, 12}.max
        candidate.score_breakdown.freshness = freshness_score(recommendation)
        candidate.score_breakdown.popularity = popularity_score(recommendation)
        candidate.score_breakdown.region_match = 10
        candidate = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
        candidates[recommendation.id] = candidate
        added += 1
        query_added += 1
      end
    end

    added
  end

  private def append_trending_discovery!(
    candidates : Hash(String, Candidate),
    user : Invidious::User,
    discovery_target : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  ) : Int32
    return 0 if discovery_target <= 0

    added = 0

    DISCOVERY_TRENDING_TYPES.each_with_index do |trending_type, type_index|
      break if added >= discovery_target || candidates.size >= MAX_CANDIDATES

      begin
        trending, _ = Invidious::Feeds::Trending.fetch(trending_type, user.preferences.region, user.preferences.locale)
        Invidious::Database::RecommendationCandidates.upsert(trending.select(SearchVideo).map { |item| recommendation_from_search_video(item, "trending_catalog") })
      rescue ex
        LOGGER.warn("recommendations.trending_discovery failed for #{user.email} type=#{trending_type}: #{ex.message}")
        next
      end

      type_added = 0
      trending.each_with_index do |item, index|
        break if added >= discovery_target || candidates.size >= MAX_CANDIDATES
        break if type_added >= DISCOVERY_TRENDING_RESULTS_PER_TYPE
        next unless item.is_a?(SearchVideo)
        next if short_form_video?(item, user.preferences.shorts_threshold)
        next if watched_lookup[item.id] || hidden_videos[item.id] || candidates.has_key?(item.id)
        next if !valid_channel_id?(item.ucid) || subscribed_lookup[item.ucid]

        recommendation = recommendation_from_search_video(item, metadata_source: "youtube_trending")
        candidate = Candidate.new(recommendation, "trending")
        candidate.score_breakdown.fallback_boost = {28 - index - type_index * 2, 10}.max
        candidate.score_breakdown.freshness = freshness_score(recommendation)
        candidate.score_breakdown.popularity = popularity_score(recommendation)
        candidate.score_breakdown.region_match = 12
        candidate = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
        candidates[recommendation.id] = candidate
        added += 1
        type_added += 1
      end
    end

    added
  end

  private def append_search_discovery!(
    candidates : Hash(String, Candidate),
    user : Invidious::User,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    discovery_target : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  )
    return if discovery_target <= 0

    queries = discovery_queries(seeds)
    if queries.size < DISCOVERY_QUERY_LIMIT
      queries = merge_unique_queries(queries, subscription_discovery_queries(user, DISCOVERY_QUERY_LIMIT - queries.size))
    end
    return if queries.empty?

    search_filters = Invidious::Search::Filters.new(
      type: Invidious::Search::Filters::Type::Video,
      date: Invidious::Search::Filters::Date::Week,
      sort: Invidious::Search::Filters::Sort::Views,
    )
    search_params = search_filters.to_yt_params(page: 1)
    client_config = YoutubeAPI::ClientConfig.new(region: user.preferences.region || "US")

    added = 0

    queries.each do |query_seed|
      break if added >= discovery_target || candidates.size >= MAX_CANDIDATES

      begin
        initial_data = YoutubeAPI.search(query_seed[:query], search_params, client_config: client_config)
        items, _ = extract_items(initial_data)
        Invidious::Database::RecommendationCandidates.upsert(extract_search_videos(items).map { |item| recommendation_from_search_video(item, "discovery_catalog") })
      rescue ex
        LOGGER.warn("recommendations.search_discovery failed for #{user.email} query=#{query_seed[:query]}: #{ex.message}")
        next
      end

      query_added = 0
      extract_search_videos(items).each_with_index do |item, index|
        break if added >= discovery_target || candidates.size >= MAX_CANDIDATES
        break if query_added >= DISCOVERY_RESULTS_PER_QUERY
        next if short_form_video?(item, user.preferences.shorts_threshold)
        next if watched_lookup[item.id] || hidden_videos[item.id] || candidates.has_key?(item.id)
        next if !valid_channel_id?(item.ucid) || subscribed_lookup[item.ucid]

        recommendation = recommendation_from_search_video(item, metadata_source: "youtube_search")
        candidate = Candidate.new(recommendation, "explore_search", query_seed[:seed_video_id], query_seed[:seed_title])
        candidate.score_breakdown.seed_recency = {30 - query_seed[:seed_index] * 5, 10}.max
        candidate.score_breakdown.fallback_boost = {24 - index * 2, 8}.max
        candidate.score_breakdown.freshness = freshness_score(recommendation)
        candidate.score_breakdown.popularity = popularity_score(recommendation)
        candidate.score_breakdown.region_match = 8
        candidate.primary_seed_weight = candidate.score_breakdown.seed_recency
        candidate = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
        candidates[recommendation.id] = candidate
        added += 1
        query_added += 1
      end
    end
  end

  private def append_popular_fallbacks!(
    candidates : Hash(String, Candidate),
    desired_candidates : Int32,
    watched_lookup : Hash(String, Bool),
    hidden_videos : Hash(String, Bool),
    boosted_channels : Hash(String, Bool),
    demoted_channels : Hash(String, Bool),
    subscribed_lookup : Hash(String, Bool),
  )
    return if candidates.size >= desired_candidates
    return unless CONFIG.popular_enabled

    popular_videos.each do |video|
      break if candidates.size >= desired_candidates
      next if watched_lookup[video.id] || hidden_videos[video.id] || candidates.has_key?(video.id)
      next if subscribed_lookup[video.ucid]

      item = recommendation_from_channel_video(video, metadata_source: "popular")
      candidate = Candidate.new(item, "popular")
      candidate.score_breakdown.fallback_boost = 12
      candidate.score_breakdown.freshness = freshness_score(item)
      candidate.score_breakdown.popularity = popularity_score(item)
      candidate = apply_channel_feedback(candidate, boosted_channels, demoted_channels)
      candidates[item.id] = candidate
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
    range = nonce ? 25 : 7
    candidates.each do |id, candidate|
      digest = sha256("#{email}\u0000#{id}\u0000#{bucket}")
      slice = digest[0, 4].to_i64(base: 16)
      candidate.score_breakdown.jitter = (slice % range).to_i32
      candidates[id] = candidate
    end
  end

  # Maximum positive semantic-affinity bonus awarded to a candidate (corresponds
  # to cosine similarity == 1). Negative similarities are ignored so the
  # semantic signal acts as a booster rather than a demoter.
  SEMANTIC_AFFINITY_WEIGHT = 60

  private def apply_semantic_affinity!(candidates : Hash(String, Candidate), email : String)
    return if candidates.empty?

    candidate_ids = candidates.keys
    similarities = Invidious::Database::VideoEmbeddings.compute_similarities(email, candidate_ids)
    return if similarities.empty?

    candidates.each do |id, candidate|
      similarity = similarities[id]?
      next if similarity.nil?

      bonus = (similarity * SEMANTIC_AFFINITY_WEIGHT).round.to_i32
      bonus = 0 if bonus < 0
      next if bonus == 0

      candidate.score_breakdown.semantic_affinity = bonus
      candidates[id] = candidate
    end
  end

  private def refresh_snapshots_synchronously(
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    preferences : ::Preferences,
  )
    region = preferences.region
    seeds.first(SNAPSHOT_REFRESH_BATCH).each do |seed|
      begin
        video = get_video(seed.video_id, region: region)
        snapshot_items = video.related_videos.first(RELATED_PER_SEED).compact_map do |related_video|
          recommendation_from_related_video(related_video, metadata_source: "stored_related")
        end
        Invidious::Database::VideoRecommendations.upsert(seed.video_id, snapshot_items)
      rescue ex
        LOGGER.warn("recommendations.sync_snapshot_refresh failed for #{seed.video_id}: #{ex.message}")
      end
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

  # Apply quotas after channel/seed diversity, separately for each displayed page.
  def mix_pages(candidates : Array(Candidate), page_size : Int32, subscribed_lookup : Hash(String, Bool), feed_mode : String) : Array(Candidate)
    return candidates if page_size <= 0
    discovery, primary = candidates.partition { |candidate| discovery_candidate?(candidate, subscribed_lookup) }
    result = [] of Candidate
    di = 0
    pi = 0
    while di < discovery.size || pi < primary.size
      size = {page_size, discovery.size - di + primary.size - pi}.min
      need = {discovery_slots_target(size, feed_mode), discovery.size - di}.min
      need = {need, size - (primary.size - pi)}.max
      size.times do |slot|
        take_discovery = ((slot + 1) * need) // size > (slot * need) // size
        if take_discovery
          result << discovery[di]
          di += 1
        else
          result << primary[pi]
          pi += 1
        end
      end
    end
    result
  end

  private def diversify(candidates : Array(Candidate), limit : Int32) : Array(Candidate)
    selected = [] of Candidate
    deferred = [] of Candidate
    channel_counts = Hash(String, Int32).new(0)
    seed_counts = Hash(String, Int32).new(0)

    candidates.each do |candidate|
      break if selected.size >= limit

      channel_id = candidate.item.ucid
      seed_key = diversify_seed_key(candidate)

      if !channel_id.empty? && channel_counts[channel_id] >= PER_CHANNEL_LIMIT
        next
      end

      if !seed_key.empty? && seed_counts[seed_key] >= PER_SEED_LIMIT
        deferred << candidate
        next
      end

      if !selected.empty? && !channel_id.empty? && selected.last.item.ucid == channel_id
        candidate.score_breakdown.diversity_penalty -= 10
        deferred << candidate
        next
      end

      selected << candidate
      channel_counts[channel_id] += 1 unless channel_id.empty?
      seed_counts[seed_key] += 1 unless seed_key.empty?
    end

    deferred.each do |candidate|
      break if selected.size >= limit

      channel_id = candidate.item.ucid
      seed_key = diversify_seed_key(candidate)
      next if !channel_id.empty? && channel_counts[channel_id] >= PER_CHANNEL_LIMIT

      selected << candidate
      channel_counts[channel_id] += 1 unless channel_id.empty?
      seed_counts[seed_key] += 1 unless seed_key.empty?
    end

    selected
  end

  private def diversify_seed_key(candidate : Candidate) : String
    seed_id = candidate.seed_video_id || ""
    return seed_id unless seed_id.empty?

    case candidate.source
    when "youtube_popular"
      seed_title = candidate.seed_title || ""
      seed_title.empty? ? "youtube_popular:#{candidate.item.ucid}" : "youtube_popular:#{seed_title}"
    when "semantic"
      "semantic:#{candidate.seed_title}"
    when "trending"
      "trending:#{candidate.item.ucid}"
    else
      candidate.source
    end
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
    when "subscriptions"
      return I18n.translate(locale, "recommendation_reason_from_subscriptions")
    when "explore_search"
      if seed_title = candidate.seed_title
        if !seed_title.empty?
          return I18n.translate(locale, "recommendation_reason_from_discovery_search", {"title" => seed_title})
        end
      end

      return I18n.translate(locale, "recommendation_reason_from_discovery_search_generic")
    when "semantic"
      return I18n.translate(locale, "recommendation_reason_from_semantic")
    when "trending"
      return I18n.translate(locale, "recommendation_reason_from_trending")
    when "youtube_popular"
      return I18n.translate(locale, "recommendation_reason_from_youtube_popular")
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

    if age_days < 30
      {30 - age_days.to_i, 1}.max
    elsif age_days < 365
      # Decay from 8 down to 2 over ~11 months
      ratio = (age_days - 30) / 335.0
      {(8 - (6 * ratio).to_i), 2}.max
    else
      1
    end
  end

  private def popularity_score(item : Invidious::Recommendations::Video) : Int32
    views = item.views || 0_i64
    return 0 if views <= 0

    score = ((Math.log10(views.to_f) * 6) - 18).round.to_i32
    score = 0 if score < 0
    score > 32 ? 32 : score
  end

  private def cache_fingerprint(
    user : Invidious::User,
    seeds : Array(Invidious::Database::RecommendationSeedRecord),
    feedback : Array(Invidious::Database::RecommendationFeedbackRecord),
    feed_mode : String,
  ) : String
    parts = [] of String
    parts << "alg:discovery_v9_catalog_profiles_generations"
    parts << feed_mode
    parts << (Time.utc.to_unix // 86400).to_s
    parts << user.preferences.locale
    parts << user.preferences.region.to_s
    parts << user.preferences.shorts_threshold.to_s
    parts << user.preferences.use_watch_history_for_recommendations.to_s
    parts << sha256(user.preferences.blocked_channels.map(&.downcase).sort.join("\u0000"))
    parts << sha256(user.preferences.blocked_phrases.map(&.downcase).sort.join("\u0000"))
    parts << sha256(user.subscriptions.sort.join("\u0000"))
    parts << latest_subscription_publish_marker(user.subscriptions)
    parts << seeds.map { |seed| "#{seed.video_id}:#{seed.watched_at.to_unix}" }.join("\u0000")
    parts << feedback.map { |entry| "#{entry.action}:#{entry.target_type}:#{entry.target_id}:#{entry.updated.to_unix}" }.join("\u0000")

    sha256(parts.join("\u0001"))
  end

  private def latest_subscription_publish_marker(subscriptions : Array(String)) : String
    return "0" if subscriptions.empty?

    latest = PG_DB.query_one?(
      "SELECT MAX(published) FROM channel_videos WHERE ucid = ANY($1)",
      subscriptions, as: Time?
    )

    latest.try(&.to_unix.to_s) || "0"
  rescue ex
    LOGGER.warn("recommendations.latest_subscription_publish_marker failed: #{ex.message}")
    "0"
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

  private def discovery_slots_target(limit : Int32, feed_mode : String) : Int32
    return 0 if limit <= 0
    return 1 if limit <= 4

    percent = case normalize_feed_mode(feed_mode)
              when "familiar" then 25
              when "explore"  then 65
              else                 45
              end
    target = (limit * percent) // 100
    target = 2 if limit >= 6 && target < 2
    target = limit if target > limit
    target
  end

  private def discovery_pool_target(limit : Int32, feed_mode : String) : Int32
    return 0 if limit <= 0

    target = discovery_slots_target(limit, feed_mode) * 2
    target = 12 if limit >= 12 && target < 12
    target = (MAX_CANDIDATES * 2 // 3) if target > (MAX_CANDIDATES * 2 // 3)
    target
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

  private def youtube_popular_slots_target(limit : Int32) : Int32
    return 0 if limit <= 0

    target = (limit * 45) // 100
    target = 4 if limit >= 8 && target < 4
    target = limit if target > limit
    target
  end

  private def trending_slots_target(limit : Int32) : Int32
    return 0 if limit <= 0

    target = (limit * 30) // 100
    target = 3 if limit >= 8 && target < 3
    target = limit if target > limit
    target
  end

  private def discovery_candidate?(candidate : Candidate, subscribed_lookup : Hash(String, Bool)) : Bool
    return false unless {"semantic", "youtube_popular", "trending", "explore_search"}.includes?(candidate.source)
    return true if candidate.source == "semantic"
    return false if subscribed_lookup[candidate.item.ucid]

    true
  end

  private def merge_unique_queries(
    existing : Array(NamedTuple(query: String, seed_video_id: String, seed_title: String, seed_index: Int32)),
    extra : Array(NamedTuple(query: String, seed_video_id: String, seed_title: String, seed_index: Int32)),
  )
    seen = Hash(String, Bool).new(false)
    existing.each { |q| seen[q[:query]] = true }

    merged = existing.dup
    extra.each do |q|
      next if seen[q[:query]]
      merged << q
      seen[q[:query]] = true
      break if merged.size >= DISCOVERY_QUERY_LIMIT
    end

    merged
  end

  private def youtube_popular_queries(email : String) : Array(String)
    return [] of String if YOUTUBE_POPULAR_QUERIES.empty?

    bucket = Time.utc.to_unix // 86400
    digest = sha256("#{email}\u0000youtube_popular\u0000#{bucket}")
    offset = (digest[0, 4].to_i64(base: 16) % YOUTUBE_POPULAR_QUERIES.size).to_i

    queries = [] of String
    YOUTUBE_POPULAR_QUERIES.size.times do |index|
      queries << YOUTUBE_POPULAR_QUERIES[(offset + index) % YOUTUBE_POPULAR_QUERIES.size]
      break if queries.size >= DISCOVERY_POPULAR_QUERY_LIMIT
    end

    queries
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
    queries = [] of NamedTuple(query: String, seed_video_id: String, seed_title: String, seed_index: Int32)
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
        seed_index:    queries.size,
      }
      seen[topic_query] = true

      break if queries.size >= limit
    end

    queries
  rescue ex
    LOGGER.warn("recommendations.subscription_discovery_queries failed for #{user.email}: #{ex.message}")
    [] of NamedTuple(query: String, seed_video_id: String, seed_title: String, seed_index: Int32)
  end

  private def discovery_queries(seeds : Array(Invidious::Database::RecommendationSeedRecord))
    queries = [] of NamedTuple(query: String, seed_video_id: String, seed_title: String, seed_index: Int32)
    seen = Hash(String, Bool).new(false)

    seeds.each_with_index do |seed, seed_index|
      topic_query = discovery_query_from_seed(seed)
      next unless topic_query
      next if seen[topic_query]

      queries << {
        query:         topic_query,
        seed_video_id: seed.video_id,
        seed_title:    seed.video_title,
        seed_index:    seed_index,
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
    return nil if cleaned.empty? || cleaned.size < 3

    tokens = cleaned.split(/\s+/).reject do |token|
      token.empty? || DISCOVERY_STOP_WORDS.includes?(token) || token.size < 2 || !!token.match(/^\d+$/)
    end

    return nil if tokens.empty?
    query = tokens.first(4).join(" ")
    query.empty? ? nil : query
  end

  private def discovery_query_from_title(title : String) : String?
    cleaned = title.downcase
      .gsub(/\[[^\]]*\]|\([^\)]*\)/, " ")
      .gsub(/[^\p{L}\p{N}\s#+]/, " ")
      .gsub(/\s+/, " ")
      .strip

    return nil if cleaned.empty?

    tokens = cleaned.split(' ').reject do |token|
      token.empty? ||
        DISCOVERY_STOP_WORDS.includes?(token) ||
        token.size < 2 ||
        !!token.match(/^\d+$/)
    end

    tokens = tokens.uniq
    return nil if tokens.empty?

    query = tokens.first(4).join(" ")
    return nil if query.empty?

    query
  end

  private def recommendation_from_related_video(related_video : Hash(String, String), metadata_source : String) : Invidious::Recommendations::Video?
    video_id = related_video["id"]?
    return nil if video_id.nil? || video_id.empty?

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
      description_html: nil,
      length_seconds_value: length_seconds,
      published_unix: published_unix,
      views: views,
      author_verified: related_video["author_verified"]? == "true",
      author_thumbnail: nil,
      live_now: false,
      premiere_timestamp_unix: nil,
      reason_text: "",
      source: "",
      seed_video_id: nil,
      seed_title: nil,
      score_breakdown: Invidious::Recommendations::ScoreBreakdown.new,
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
      reason_text: "",
      source: "",
      seed_video_id: nil,
      seed_title: nil,
      score_breakdown: Invidious::Recommendations::ScoreBreakdown.new,
      metadata_source: metadata_source,
    )
  end

  private def recommendation_from_channel_video(video : ChannelVideo, metadata_source : String) : Invidious::Recommendations::Video
    Invidious::Recommendations::Video.new(
      id: video.id,
      title: video.title,
      author: video.author,
      ucid: video.ucid,
      description_html: nil,
      length_seconds_value: video.length_seconds,
      published_unix: video.published.to_unix,
      views: video.views,
      author_verified: false,
      author_thumbnail: nil,
      live_now: video.live_now,
      premiere_timestamp_unix: video.premiere_timestamp.try &.to_unix,
      reason_text: "",
      source: "",
      seed_video_id: nil,
      seed_title: nil,
      score_breakdown: Invidious::Recommendations::ScoreBreakdown.new,
      metadata_source: metadata_source,
    )
  end
end
