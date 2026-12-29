module Invidious::Recommendations
  # The fourth budget covers every generic source, including local popularity.
  enum Shelf
    Related
    Semantic
    Search
    General
  end

  def page_targets(size : Int32, mode : String)
    related, semantic, general = case mode
                                 when "familiar" then {70, 20, 3}
                                 when "explore"  then {4, 4, 90}
                                 else                 {35, 20, 40}
                                 end
    # Reserve discovery first in Explore so separately rounding the smaller
    # sources cannot crowd it out on short pages.
    discovery = (size * general / 100).ceil.to_i
    personal_limit = mode == "explore" ? size - discovery : size
    history = (size * related / 100).round.to_i.clamp(0, personal_limit)
    similar = (size * semantic / 100).round.to_i.clamp(0, personal_limit - history)
    remaining = size - history - similar
    discovery = discovery.clamp(0, remaining)
    {Shelf::Related => history, Shelf::Semantic => similar,
     Shelf::Search => remaining - discovery, Shelf::General => discovery}
  end

  private def shelf(candidate : Candidate) : Shelf
    case candidate.source
    when "history", "boosted" then Shelf::Related
    when "semantic"           then Shelf::Semantic
    when "explore_search"     then Shelf::Search
    else                           Shelf::General
    end
  end

  private def topic_key(candidate : Candidate)
    if id = candidate.seed_video_id.presence
      return id
    end
    case candidate.source
    when "semantic", "explore_search", "topic", "trending"
      "#{candidate.source}:#{candidate.seed_title}"
    else
      candidate.source
    end
  end

  # Keep one creator per page. Only an explicit boost earns a second
  # appearance elsewhere in the generation. A repeated interest has a
  # diminishing score, never a hard cutoff across all subsequent pages.
  def mix_pages(candidates : Array(Candidate), page_size : Int32, subscribed_lookup : Hash(String, Bool), feed_mode : String, limit = MAX_CANDIDATES) : Array(Candidate)
    return candidates if page_size <= 0
    pools = Shelf.values.to_h { |kind| {kind, [] of Candidate} }
    creators = Hash(String, Int32).new(0)
    candidates.each do |candidate|
      channel = candidate.item.ucid
      next if subscribed_lookup[channel]?
      unless channel.empty?
        next if creators[channel] >= (candidate.score_breakdown.feedback > 0 ? 2 : 1)
        creators[channel] += 1
      end
      pools[shelf(candidate)] << candidate
    end

    result = [] of Candidate
    while result.size < limit
      size = {pools.values.sum(&.size), page_size, limit - result.size}.min
      break if size <= 0
      targets = page_targets(size, feed_mode)
      # Reassign missing slots before interleaving. Otherwise the mixer
      # front-loads the available sources and clusters all backfills at the end.
      targets.each do |kind, target|
        targets[kind] = {target, pools[kind].size}.min
      end
      missing = size - targets.values.sum
      {Shelf::Semantic, Shelf::Related, Shelf::Search, Shelf::General}.each do |kind|
        break if missing == 0
        extra = {missing, pools[kind].size - targets[kind]}.min
        targets[kind] += extra
        missing -= extra
      end
      used = Hash(Shelf, Int32).new(0)
      topics = Hash(String, Int32).new(0)
      terms = Hash(String, Int32).new(0)
      channels = Set(String).new
      older = 0
      page_start = result.size

      size.times do |slot|
        # Spread each source across the page. When a source runs out, fill
        # from other personalized sources before expanding the general budget.
        order = targets.keys.sort_by! do |kind|
          debt = (slot + 1) * targets[kind] - used[kind] * size
          {used[kind] < targets[kind] ? 0 : (kind.general? ? 2 : 1), -debt, kind.value}
        end
        picked = false
        order.each do |kind|
          pool = pools[kind]
          best_index = nil
          best_score = Int32::MIN
          best_penalty = 0
          pool.each_with_index do |candidate, index|
            break if candidate.score <= best_score
            next if channels.includes?(candidate.item.ucid)
            next if candidate.evergreen && older >= {size // 20, 1}.max
            penalty = if words = candidate.discovery_terms
                        # The local catalog has no single topic label. Count
                        # shared title terms across creators and public queries.
                        repeats = words.max_of? { |word| terms[word] } || 0
                        {repeats * 12, 36}.min
                      else
                        {topics[topic_key(candidate)] * 4, 20}.min
                      end
            value = candidate.score - penalty
            if value > best_score
              best_score = value
              best_penalty = penalty
              best_index = index
            end
          end
          next unless best_index
          candidate = pool.delete_at(best_index)
          candidate.score_breakdown.diversity_penalty = -best_penalty
          result << candidate
          if words = candidate.discovery_terms
            words.each { |word| terms[word] += 1 }
          else
            topics[topic_key(candidate)] += 1
          end
          channels << candidate.item.ucid unless candidate.item.ucid.empty?
          older += 1 if candidate.evergreen
          used[kind] += 1
          picked = true
          break
        end
        break unless picked
      end
      # Do not let an incomplete page shift a repeat into the same page.
      break if result.size - page_start < size
    end
    result
  end
end
