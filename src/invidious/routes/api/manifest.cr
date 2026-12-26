module Invidious::Routes::API::Manifest
  private LIVE_DVR_WINDOW_SECONDS = 1.hour.total_seconds.to_i

  # /api/manifest/dash/id/:id
  def self.get_dash_video_id(env)
    env.response.headers.add("Access-Control-Allow-Origin", "*")
    env.response.content_type = "application/dash+xml"

    haltf env, status_code: 403 if !CONFIG.player_backend?

    id = env.params.url["id"]
    invidious_companion = CONFIG.invidious_companion.sample
    env.redirect "#{invidious_companion.public_url}/api/manifest/dash/id/#{id}?#{env.params.query}"
  end

  # /api/manifest/dash/id/videoplayback
  def self.get_dash_video_playback(env)
    env.response.headers.delete("Content-Type")
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.redirect "/videoplayback?#{env.params.query}"
  end

  # /api/manifest/dash/id/videoplayback/*
  def self.get_dash_video_playback_greedy(env)
    env.response.headers.delete("Content-Type")
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.redirect env.request.path.lchop("/api/manifest/dash/id")
  end

  # /api/manifest/dash/id/videoplayback && /api/manifest/dash/id/videoplayback/*
  def self.options_dash_video_playback(env)
    env.response.headers.delete("Content-Type")
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.response.headers["Access-Control-Allow-Methods"] = "GET, OPTIONS"
    env.response.headers["Access-Control-Allow-Headers"] = "Content-Type, Range"
  end

  private def self.rewrite_hls_segment(match : String) : String
    url = match.starts_with?("//") ? "https:#{match}" : match

    begin
      uri = URI.parse(url)
      request_target = uri.request_target
      separator = request_target.includes?('?') ? '&' : '?'

      "#{HOST_URL}#{request_target}#{separator}host=#{uri.host}"
    rescue
      match
    end
  end

  private def self.rewrite_hls_reference(match : String, local : Bool) : String
    url = match.starts_with?("//") ? "https:#{match}" : match

    if url.includes?("/videoplayback/") || url.includes?("/videoplayback?")
      return local ? rewrite_hls_segment(match) : match
    end

    begin
      uri = URI.parse(url)
      request_target = uri.request_target

      if local
        separator = request_target.includes?("?") ? "&" : "?"
        "#{request_target}#{separator}local=true"
      else
        request_target
      end
    rescue
      match
    end
  end

  private def self.live_dvr_playlist?(env) : Bool
    env.request.path.includes?("/playlist_type/DVR/") &&
      env.request.path.includes?("/source/yt_live_broadcast/")
  end

  def self.hls_request_target(resource : String) : String
    parts = resource.split('?', limit: 2)
    path = parts[0]
    query = parts[1]?
    return path unless query

    # Preserve the original encoding of signed upstream query parameters.
    params = query.split('&').reject do |param|
      URI.decode_www_form(param.split('=', limit: 2)[0]) == "local"
    end
    params.empty? ? path : "#{path}?#{params.join('&')}"
  end

  def self.extend_live_dvr_playlist(manifest : String) : String
    lines = manifest.lines(chomp: true)

    # Earlier keys and discontinuities cannot be reconstructed from this window.
    return manifest if lines.any? { |line| line.starts_with?("#EXT-X-KEY:") || line == "#EXT-X-DISCONTINUITY" }

    media_sequence_index = lines.index(&.starts_with?("#EXT-X-MEDIA-SEQUENCE:"))
    first_segment_index = lines.index { |line| !line.empty? && !line.starts_with?('#') }
    first_extinf_index = lines.index(&.starts_with?("#EXTINF:"))
    return manifest if media_sequence_index.nil? || first_segment_index.nil? || first_extinf_index.nil?

    first_segment = lines[first_segment_index]
    sq_match = first_segment.match(/(?:[?&]sq=|\/sq\/)(\d+)/)
    return manifest unless sq_match
    first_sq = sq_match[1].to_i64?
    return manifest unless first_sq

    target_duration = lines
      .find(&.starts_with?("#EXT-X-TARGETDURATION:"))
      .try(&.lchop("#EXT-X-TARGETDURATION:").to_i?) || 0

    segment_duration = lines
      .find(&.starts_with?("#EXTINF:"))
      .try(&.lchop("#EXTINF:").rchop(',').to_f64?)

    if segment_duration.nil? || segment_duration <= 0
      segment_duration = target_duration > 0 ? target_duration.to_f64 : 5.0
    end

    desired_segment_count = (LIVE_DVR_WINDOW_SECONDS / segment_duration).floor.to_i
    return manifest if desired_segment_count <= 0

    current_segments = lines.count { |line| !line.empty? && !line.starts_with?('#') }
    missing_segments = desired_segment_count - current_segments
    return manifest if missing_segments <= 0

    current_media_sequence = lines[media_sequence_index]
      .lchop("#EXT-X-MEDIA-SEQUENCE:")
      .to_i64?
    return manifest unless current_media_sequence

    new_media_sequence = current_media_sequence - missing_segments
    return manifest if new_media_sequence < 0 || first_sq < missing_segments

    extinf_line = "#EXTINF:#{segment_duration},"
    synthetic_segments = [] of String

    ((first_sq - missing_segments)...first_sq).each do |sq|
      synthetic_segments << extinf_line
      synthetic_segments << rewrite_hls_sq(first_segment, sq)
    end

    date_index = lines.index(&.starts_with?("#EXT-X-PROGRAM-DATE-TIME:"))
    insertion_index = date_index ? {date_index, first_extinf_index}.min : first_extinf_index
    lines[media_sequence_index] = "#EXT-X-MEDIA-SEQUENCE:#{new_media_sequence}"
    lines = lines[0...insertion_index] + synthetic_segments + lines[insertion_index..]

    lines.join('\n') + '\n'
  end

  private def self.rewrite_hls_sq(url : String, sq : Int64) : String
    rewritten = url.gsub(/\/sq\/\d+(?=[\/?#]|$)/) { "/sq/#{sq}" }
    rewritten.gsub(/([?&]sq=)\d+/) do |match|
      prefix = match.split("=", limit: 2)[0]
      "#{prefix}=#{sq}"
    end
  end

  # /api/manifest/hls_playlist/*
  def self.get_hls_playlist(env)
    haltf env, status_code: 403 if !CONFIG.player_backend?
    request_target = hls_request_target(env.request.resource)
    response = YT_POOL.client &.get(request_target)

    if response.status_code != 200
      haltf env, status_code: response.status_code
    end

    local = env.params.query["local"]? == "true"

    env.response.content_type = "application/x-mpegURL"
    env.response.headers.add("Access-Control-Allow-Origin", "*")

    manifest = response.body

    if live_dvr_playlist?(env)
      manifest = extend_live_dvr_playlist(manifest)
    end

    if local
      manifest = manifest.gsub(/(?:https?:)?\/\/[^\s"'<>]+/) do |match|
        rewrite_hls_reference(match, local)
      end
    end

    manifest
  end

  # /api/manifest/hls_variant/*
  def self.get_hls_variant(env)
    haltf env, status_code: 403 if !CONFIG.player_backend?
    request_target = hls_request_target(env.request.resource)
    response = YT_POOL.client &.get(request_target)

    if response.status_code != 200
      haltf env, status_code: response.status_code
    end

    local = env.params.query["local"]? == "true"

    env.response.content_type = "application/x-mpegURL"
    env.response.headers.add("Access-Control-Allow-Origin", "*")

    manifest = response.body

    manifest = manifest.gsub(/(?:https?:)?\/\/[^\s"'<>]+/) do |match|
      rewrite_hls_reference(match, local)
    end

    manifest
  end
end
