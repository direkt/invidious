module Invidious::Routes::API::Manifest
  private LIVE_DVR_WINDOW_SECONDS = 1.hour.total_seconds.to_i

  # /api/manifest/dash/id/:id
  def self.get_dash_video_id(env)
    env.response.headers.add("Access-Control-Allow-Origin", "*")
    env.response.content_type = "application/dash+xml"

    local = env.params.query["local"]? == "true"
    id = env.params.url["id"]
    region = env.params.query["region"]?

    if CONFIG.invidious_companion.present?
      invidious_companion = CONFIG.invidious_companion.sample
      return env.redirect "#{invidious_companion.public_url}/api/manifest/dash/id/#{id}?#{env.params.query}"
    end

    haltf env, status_code: 403 if !CONFIG.player_backend?

    # Since some implementations create playlists based on resolution regardless of different codecs,
    # we can opt to only add a source to a representation if it has a unique height within that representation
    unique_res = env.params.query["unique_res"]?.try { |q| (q == "true" || q == "1").to_unsafe }

    begin
      video = get_video(id, region: region)
    rescue NotFoundException
      haltf env, status_code: 404
    rescue
      haltf env, status_code: 403
    end

    # An unplayable video (kept as an error-only record) has no stream
    haltf env, status_code: 403 if video.unplayable_reason

    if dashmpd = video.dash_manifest_url
      response = YT_POOL.client &.get(URI.parse(dashmpd).request_target)

      if response.status_code != 200
        haltf env, status_code: response.status_code
      end

      # Proxy URLs for video playback on invidious.
      # Other API clients can get the original URLs by omiting `local=true`.
      manifest = response.body.gsub(/<BaseURL>[^<]+<\/BaseURL>/) do |baseurl|
        url = baseurl.lchop("<BaseURL>").rchop("</BaseURL>")
        url = HttpServer::Utils.proxy_video_url(url, absolute: true) if local
        "<BaseURL>#{url}</BaseURL>"
      end

      return manifest
    end

    # Without Invidious companion the video has no stream (only the SABR player
    # can play it): don't return an empty manifest
    haltf env, status_code: 403 if video.no_backend_streams?

    # Ditto, only proxify URLs if `local=true` is used
    if local
      video.adaptive_fmts.each do |fmt|
        fmt["url"] = JSON::Any.new(HttpServer::Utils.proxy_video_url(fmt["url"].as_s, absolute: true))
      end
    end

    audio_streams = video.audio_streams.sort_by { |stream| {stream["bitrate"].as_i} }.reverse!
    video_streams = video.video_streams.sort_by { |stream| {stream["width"].as_i, stream["fps"].as_i} }.reverse!

    manifest = XML.build(indent: "  ", encoding: "UTF-8") do |xml|
      xml.element("MPD", "xmlns": "urn:mpeg:dash:schema:mpd:2011",
        "profiles": "urn:mpeg:dash:profile:full:2011", minBufferTime: "PT1.5S", type: "static",
        mediaPresentationDuration: "PT#{video.length_seconds}S") do
        xml.element("Period") do
          i = 0

          {"audio/mp4"}.each do |mime_type|
            mime_streams = audio_streams.select { |stream| stream["mimeType"].as_s.starts_with? mime_type }
            next if mime_streams.empty?

            mime_streams.each do |fmt|
              # OTF streams aren't supported yet (See https://github.com/TeamNewPipe/NewPipe/issues/2415)
              next if !(fmt.has_key?("indexRange") && fmt.has_key?("initRange"))

              audio_track = fmt["audioTrack"]?.try &.as_h? || {} of String => JSON::Any
              lang = audio_track["id"]?.try &.as_s.split('.')[0] || "und"
              is_default = audio_track.has_key?("audioIsDefault") ? audio_track["audioIsDefault"].as_bool : i == 0
              displayname = audio_track["displayName"]?.try &.as_s || "Unknown"
              bitrate = fmt["bitrate"]

              # Different representations of the same audio should be groupped into one AdaptationSet.
              # However, most players don't support auto quality switching, so we have to trick them
              # into providing a quality selector.
              # See https://github.com/iv-org/invidious/issues/3074 for more details.
              xml.element("AdaptationSet", id: i, mimeType: mime_type, startWithSAP: 1, subsegmentAlignment: true, label: "#{displayname} [#{bitrate}k]", lang: lang) do
                codecs = fmt["mimeType"].as_s.split("codecs=")[1].strip('"')
                bandwidth = fmt["bitrate"].as_i
                url = fmt["url"].as_s

                xml.element("Role", schemeIdUri: "urn:mpeg:dash:role:2011", value: is_default ? "main" : "alternate")

                xml.element("Representation", id: fmt["itag"], codecs: codecs, bandwidth: bandwidth) do
                  xml.element("AudioChannelConfiguration", schemeIdUri: "urn:mpeg:dash:23003:3:audio_channel_configuration:2011",
                    value: "2")
                  xml.element("BaseURL") { xml.text url }
                  xml.element("SegmentBase", indexRange: "#{fmt["indexRange"]["start"]}-#{fmt["indexRange"]["end"]}") do
                    xml.element("Initialization", range: "#{fmt["initRange"]["start"]}-#{fmt["initRange"]["end"]}")
                  end
                end
              end
              i += 1
            end
          end

          potential_heights = {4320, 2160, 1440, 1080, 720, 480, 360, 240, 144}

          {"video/mp4"}.each do |mime_type|
            mime_streams = video_streams.select { |stream| stream["mimeType"].as_s.starts_with? mime_type }
            next if mime_streams.empty?

            heights = [] of Int32
            xml.element("AdaptationSet", id: i, mimeType: mime_type, startWithSAP: 1, subsegmentAlignment: true, scanType: "progressive") do
              mime_streams.each do |fmt|
                # OTF streams aren't supported yet (See https://github.com/TeamNewPipe/NewPipe/issues/2415)
                next if !(fmt.has_key?("indexRange") && fmt.has_key?("initRange"))

                codecs = fmt["mimeType"].as_s.split("codecs=")[1].strip('"')
                bandwidth = fmt["bitrate"].as_i
                itag = fmt["itag"].as_i
                url = fmt["url"].as_s
                width = fmt["width"].as_i
                height = fmt["height"].as_i

                # Resolutions reported by YouTube player (may not accurately reflect source)
                height = potential_heights.min_by { |x| (height - x).abs }
                next if unique_res && heights.includes? height
                heights << height

                xml.element("Representation", id: itag, codecs: codecs, width: width, height: height,
                  startWithSAP: "1", maxPlayoutRate: "1",
                  bandwidth: bandwidth, frameRate: fmt["fps"]) do
                  xml.element("BaseURL") { xml.text url }
                  xml.element("SegmentBase", indexRange: "#{fmt["indexRange"]["start"]}-#{fmt["indexRange"]["end"]}") do
                    xml.element("Initialization", range: "#{fmt["initRange"]["start"]}-#{fmt["initRange"]["end"]}")
                  end
                end
              end
            end

            i += 1
          end
        end
      end
    end

    return manifest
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
