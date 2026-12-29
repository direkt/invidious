module Invidious::Recommendations
  # Only public, regional queries go upstream. Personalized searches use the
  # local catalog. Two workers refresh stale results while requests read the
  # last good ranking, or fall back to the local catalog on a cold start.
  module Discovery
    extend self

    alias Videos = Array(Invidious::Recommendations::Video)
    record Entry, at : Time, videos : Videos

    @@entries = Hash(String, Entry).new
    @@pending = Set(String).new
    @@queue = ::Channel(Proc(Nil)).new(32)
    @@mutex = Mutex.new
    @@started = false

    def cached(key : String, &fetch : -> Videos) : Videos
      @@mutex.synchronize do
        unless @@started
          @@started = true
          2.times do
            spawn do
              loop { @@queue.receive.call }
            end
          end
        end
        entry = @@entries[key]?
        if (!entry || Time.utc - entry.at >= 30.minutes) && @@pending.add?(key)
          task = -> {
            begin
              videos = fetch.call
              Invidious::Database::RecommendationCandidates.upsert(videos)
              @@mutex.synchronize do
                @@entries.shift if @@entries.size >= 128 && !@@entries.has_key?(key)
                @@entries[key] = Entry.new(Time.utc, videos)
              end
            rescue ex
              LOGGER.warn("recommendations.discovery refresh failed (#{ex.class})")
            ensure
              @@mutex.synchronize { @@pending.delete(key) }
            end
            nil
          }
          select
          when @@queue.send(task)
          else
            @@pending.delete(key)
          end
        end
        entry.try(&.videos) || Videos.new
      end
    end
  end

  # One public search from each area. Rotate for the entire region so
  # viewers share the background requests and no watch terms go upstream.
  TOPIC_SEARCHES = [
    ["wildlife photography", "marine biology", "birdwatching", "geology", "botany"],
    ["woodworking", "ceramics", "bookbinding", "watch restoration", "metalworking"],
    ["archaeology", "urban planning", "architecture", "ancient history", "railway history"],
    ["astronomy", "engineering experiments", "mathematics", "physics experiments", "robotics"],
    ["street food", "bread baking", "fermentation", "regional cooking", "food history"],
    ["jazz performance", "film analysis", "music theory", "animation techniques", "instrument making"],
    ["rock climbing", "bikepacking", "sailing", "hiking trails", "kayaking"],
    ["linguistics", "art history", "cartography", "traditional crafts", "fashion history"],
  ]

  def exploration_queries(now = Time.utc)
    period = now.to_unix // 6.hours.total_seconds.to_i
    TOPIC_SEARCHES.map { |area| area[period % area.size] }
  end

  private def topic_terms(text)
    text.downcase.split(/[^\p{L}\p{N}#+]+/).select do |term|
      term.size >= 3 && !DISCOVERY_STOP_WORDS.includes?(term) && term.matches?(/\p{L}/)
    end.uniq!
  end

  # Do not reward similarity to the viewer on the independent shelf.
  # A title or public topic can still reveal overlap before embedding.
  private def score_discovery(candidate, familiar_terms, similarity, calibration)
    terms = topic_terms(candidate.item.title)
    if topic = candidate.seed_title
      terms.concat(topic_terms(topic)).uniq!
    end
    candidate.discovery_terms = terms
    score = candidate.score_breakdown
    # Give a monthly topic result a chance against today's trending videos.
    # The first repeated topic on the page cancels this advantage.
    score.fallback_boost += 12 if candidate.source == "topic"
    score.interest_penalty -= 24 if terms.any? { |term| familiar_terms.includes?(term) }
    if similarity
      # An unusually homogeneous catalog can put near duplicates at the median.
      score.semantic_affinity = -{calibration.bonus(similarity), similarity >= Taste::CLUSTER_SIMILARITY ? 40 : 0}.max
    end
    candidate
  end

  private def append_regional!(candidates, user, excluded, blocked)
    region = user.preferences.region || "US"
    locale = user.preferences.locale
    filters = Invidious::Search::Filters.new(type: Invidious::Search::Filters::Type::Video,
      date: Invidious::Search::Filters::Date::Month)
    params = filters.to_yt_params(page: 1)
    exploration_queries.each do |query|
      videos = Discovery.cached("topic:#{region}:#{query}") do
        data = YoutubeAPI.search(query, params, client_config: YoutubeAPI::ClientConfig.new(region: region))
        items, _ = extract_items(data)
        extract_search_videos(items).map { |v| recommendation_from_search_video(v, "topic") }
      end
      add_general!(candidates, videos, "topic", query, excluded, blocked, user.preferences.shorts_threshold)
    end
    DISCOVERY_TRENDING_TYPES.each do |category|
      next if category == "gaming" && user.preferences.for_you_hide_gaming
      videos = Discovery.cached("trending:#{region}:#{locale}:#{category}") do
        items, _ = Invidious::Feeds::Trending.fetch(category, region, locale)
        items.select(SearchVideo).map { |v| recommendation_from_search_video(v, category == "gaming" ? "youtube_gaming" : "youtube_trending") }
      end
      add_general!(candidates, videos, "trending", category, excluded, blocked, user.preferences.shorts_threshold)
    end
  end

  private def add_general!(candidates, videos, source, topic, excluded, blocked, threshold)
    added = 0
    videos.each do |item|
      break if added >= 8 || candidates.size >= MAX_CANDIDATES
      next if excluded[item.id] || blocked[item.ucid] || candidates.has_key?(item.id)
      next unless valid_channel_id?(item.ucid) && within_feed_age_limit?(item.published_time)
      next if short?(item, threshold)
      candidate = Candidate.new(item, source, nil, topic)
      candidate.score_breakdown.fallback_boost = 8 - added
      candidates[item.id] = candidate
      added += 1
    end
  end

  private def append_catalog!(candidates, user, seeds, excluded, blocked, boosted, rotation)
    catalog = Invidious::Database::RecommendationCandidates
    queries = discovery_queries(seeds)
    if queries.size < DISCOVERY_QUERY_LIMIT
      queries = merge_unique_queries(queries, subscription_discovery_queries(user, DISCOVERY_QUERY_LIMIT - queries.size))
    end
    threshold = user.preferences.shorts_threshold
    excluded_ids = excluded.keys + candidates.keys
    if !queries.empty?
      catalog.search(queries.map(&.[:query]), excluded_ids, blocked.keys, threshold).each do |index, item|
        break if candidates.size >= MAX_CANDIDATES
        next if candidates.has_key?(item.id)
        seed = queries[index]
        candidate = Candidate.new(item, "explore_search", seed[:seed_video_id], seed[:seed_title])
        candidate.score_breakdown.seed_recency = {18 - index * 2, 4}.max
        candidates[item.id] = candidate
      end
    end

    # Sampling only the newest uploads favors prolific creators. Rotate a
    # bounded sample across the full eligible window, one pick per creator.
    represented = candidates.values.map(&.item.ucid).reject { |ucid| boosted[ucid] }
    limit = {MAX_CANDIDATES - candidates.size, 512}.min
    catalog.discover(excluded.keys + candidates.keys, blocked.keys + represented, boosted.keys, threshold, rotation, limit).each do |item|
      break if candidates.size >= MAX_CANDIDATES
      next if candidates.has_key?(item.id)
      source = boosted[item.ucid] ? "boosted" : "catalog"
      candidates[item.id] = Candidate.new(item, source)
    end
  end
end
