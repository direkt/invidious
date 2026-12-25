module Invidious::Recommendations::Taste
  extend self

  record Sample, vector : Array(Float64), watched_at : Time, watched_seconds : Int32, completion : Float64
  record Profile, vector : Array(Float64), weight : Float64

  MAX_PROFILES       =    6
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
    strongest = profiles.max_of?(&.weight) || 1.0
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
    return -1.0 if a.size != b.size || a.empty?
    a.each_with_index.sum { |v, i| v * b[i] }
  end

  # A short visit still in progress is not evidence against a topic.
  def abandoned?(watched_at : Time, seconds : Int32, completion : Float64, now = Time.utc)
    seconds.in?(1..90) && completion < 0.15 && now - watched_at >= 1.day
  end

  # Split the personalized portion between sessions, the last month and
  # established interests. Normalize within each period so a binge cannot
  # increase that period's share just by adding more items.
  def profiles(samples : Array(Sample), now : Time = Time.utc) : Array(Profile)
    periods = samples.reject { |s| abandoned?(s.watched_at, s.watched_seconds, s.completion, now) }.group_by do |s|
      age = now - s.watched_at
      age <= 2.days ? 0 : (age <= 30.days ? 1 : 2)
    end
    weighted = [] of Tuple(Array(Float64), Float64)
    periods.each do |period, watches|
      budget = {0.35, 0.35, 0.20}[period]
      values = watches.compact_map do |s|
        vector = normalize(s.vector)
        next if vector.empty?
        quality = watch_weight(now, s.watched_seconds, s.completion, now)
        decay = 0.5 ** ({(now - s.watched_at).total_days, 0.0}.max / {1.0, 14.0, 120.0}[period])
        {vector, quality * decay}
      end
      total = values.sum(&.[1])
      next if total <= 0
      values.each { |v, weight| weighted << {v, budget * weight / total} }
    end

    # Form clusters before limiting them. An unrelated fifth topic must not
    # move the centroid of one of the earlier topics.
    sums = [] of Array(Float64)
    centers = [] of Array(Float64)
    weights = [] of Float64
    weighted.sort_by { |_, weight| -weight }.each do |vector, weight|
      matches = centers.map { |center| similarity(vector, center) }
      if (best = matches.max?) && best >= CLUSTER_SIMILARITY
        index = matches.index!(best)
        vector.each_with_index { |value, i| sums[index][i] += value * weight }
        weights[index] += weight
        centers[index] = normalize(sums[index])
      else
        sums << vector.map { |v| v * weight }
        weights << weight
        centers << vector
      end
    end
    centers.map_with_index { |v, i| Profile.new(v, weights[i]) }.sort_by! { |p| -p.weight }.first(MAX_PROFILES)
  end

  # Typical catalog videos score zero. A 95th percentile match earns 40
  # points, with headroom for exceptional matches. Avoid amplifying noise
  # in a small or nearly homogeneous catalog.
  record Calibration, median : Float64, high : Float64 do
    def bonus(similarity : Float64) : Int32
      ((similarity - median) * 40 / {high - median, 0.04}.max).round.to_i.clamp(0, 60)
    end
  end

  def calibrate(values : Array(Float64)) : Calibration
    return Calibration.new(0.0, 2.0 / 3) if values.size < 32
    sorted = values.sort
    Calibration.new({sorted[sorted.size // 2], 0.0}.max, sorted[sorted.size * 95 // 100])
  end
end
