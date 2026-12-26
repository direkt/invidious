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

  private def append_regional!(candidates, user, excluded, blocked)
    region = user.preferences.region || "US"
    locale = user.preferences.locale
    filters = Invidious::Search::Filters.new(type: Invidious::Search::Filters::Type::Video,
      date: Invidious::Search::Filters::Date::Week, sort: Invidious::Search::Filters::Sort::Views)
    params = filters.to_yt_params(page: 1)
    youtube_popular_queries(user.email).each do |query|
      videos = Discovery.cached("popular:#{region}:#{query}") do
        data = YoutubeAPI.search(query, params, client_config: YoutubeAPI::ClientConfig.new(region: region))
        items, _ = extract_items(data)
        extract_search_videos(items).map { |v| recommendation_from_search_video(v, "youtube_popular") }
      end
      add_general!(candidates, videos, "youtube_popular", query, excluded, blocked, user.preferences.shorts_threshold)
    end
    DISCOVERY_TRENDING_TYPES.each do |category|
      videos = Discovery.cached("trending:#{region}:#{locale}:#{category}") do
        items, _ = Invidious::Feeds::Trending.fetch(category, region, locale)
        items.select(SearchVideo).map { |v| recommendation_from_search_video(v, "youtube_trending") }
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

  private def append_catalog!(candidates, user, seeds, excluded, blocked, boosted)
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

    catalog.discover(excluded_ids, blocked.keys, boosted.keys, threshold).each do |item|
      break if candidates.size >= MAX_CANDIDATES
      next if candidates.has_key?(item.id)
      source = boosted[item.ucid] ? "boosted" : "catalog"
      candidates[item.id] = Candidate.new(item, source)
    end
  end
end
