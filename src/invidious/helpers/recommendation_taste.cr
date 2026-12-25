module Invidious::Recommendations::Taste
  extend self

  record Sample, vector : Array(Float64), watched_at : Time, watched_seconds : Int32, completion : Float64
  record Profile, vector : Array(Float64), weight : Float64

  MAX_PROFILES       =    4
  CLUSTER_SIMILARITY = 0.70

  def watch_weight(watched_at : Time, watched_seconds : Int32, completion : Float64, now : Time = Time.utc) : Float64
    age_days = {(now - watched_at).total_days, 0.0}.max
    recency = 0.5 ** (age_days / 14.0)
    # Legacy/imported watches have no progress signal. Keep them useful without
    # pretending they were completed. Progress is based on played time, not seeks.
    quality = if watched_seconds <= 0
                0.65
              else
                0.35 + 0.4 * completion.clamp(0.0, 1.0) + 0.25 * {watched_seconds / 300.0, 1.0}.min
              end
    recency * quality
  end

  def scoring_factors(profiles : Array(Profile)) : Array(Float64)
    strongest = profiles.map(&.weight).max? || 1.0
    strongest = 1.0 if strongest <= 0
    # Give stronger/recent interests more influence while preserving minority
    # interests instead of letting one prolific topic erase the others.
    profiles.map { |profile| 0.8 + 0.2 * Math.sqrt((profile.weight / strongest).clamp(0.0, 1.0)) }
  end

  def normalize(vector : Array(Float64)) : Array(Float64)
    norm = Math.sqrt(vector.sum { |v| v * v })
    return [] of Float64 if norm <= 0 || !norm.finite?
    vector.map { |v| v / norm }
  end

  def similarity(a : Array(Float64), b : Array(Float64)) : Float64
    return -1.0 unless a.size == b.size && !a.empty?
    a.each_with_index.sum { |v, i| v * b[i] }
  end

  # Separate interests stay separate rather than collapsing into a single mean.
  # Recent watches establish clusters; completed watches contribute more weight.
  def profiles(samples : Array(Sample), now : Time = Time.utc) : Array(Profile)
    sums = [] of Array(Float64)
    weights = [] of Float64
    samples.sort_by(&.watched_at).reverse.each do |sample|
      vector = normalize(sample.vector)
      next if vector.empty?
      weight = watch_weight(sample.watched_at, sample.watched_seconds, sample.completion, now)
      next if weight <= 0
      matches = sums.map { |sum| similarity(vector, normalize(sum)) }
      best = matches.empty? ? nil : matches.each_with_index.max_by { |value, _| value }[1]
      if best.nil? || (matches[best] < CLUSTER_SIMILARITY && sums.size < MAX_PROFILES)
        sums << vector.map { |v| v * weight }
        weights << weight
      else
        index = best.not_nil!
        next unless sums[index].size == vector.size
        vector.each_with_index { |v, i| sums[index][i] += v * weight }
        weights[index] += weight
      end
    end
    sums.each_with_index.map { |sum, i| Profile.new(normalize(sum), weights[i]) }.to_a.reject(&.vector.empty?)
  end
end
