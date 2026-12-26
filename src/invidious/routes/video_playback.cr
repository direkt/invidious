module Invidious::Routes::VideoPlayback
  private HTTP_CHUNK_SIZE = 10485760 # ~10MB

  # Cache for n-parameter transforms (n_value -> transformed_n)
  # Avoids redundant companion calls for the same n value across segment requests
  @@n_transform_cache = {} of String => {String, Time}
  private N_TRANSFORM_CACHE_TTL = 5.minutes
  private N_TRANSFORM_CACHE_MAX = 200

  def self.playback_host(query_params, fvip, mns)
    if query_params["host"]? && !query_params["host"].empty?
      query_params.delete("host")
    else
      mn = mns.pop?
      return "" if mn.nil? || mn.empty?
      "r#{fvip}---#{mn}.googlevideo.com"
    end
  end

  # /videoplayback
  def self.get_video_playback(env)
    return Errors.error_template(403, Config::NO_PLAYER_BACKEND_MESSAGE) if !CONFIG.player_backend?
    locale = env.get("preferences").as(Preferences).locale
    query_params = env.params.query

    fvip = query_params["fvip"]? || "3"
    mns = query_params["mn"]?.try &.split(",")
    mns ||= [] of String

    if query_params["region"]?
      region = query_params["region"]
      query_params.delete("region")
    end

    query_params.delete("local") if query_params["local"]?

    host = playback_host(query_params, fvip, mns)

    # Sanity check, to avoid being used as an open proxy
    unless Invidious::HttpServer::Utils.valid_video_playback_host?(host)
      return Errors.error_template(400, "Invalid \"host\" parameter.")
    end

    # Transform 'n' parameter via companion to avoid YouTube 403
    if CONFIG.invidious_companion.present? && query_params["n"]?
      n_value = query_params["n"]

      if cached = @@n_transform_cache[n_value]?
        transformed, cached_at = cached
        if Time.utc - cached_at < N_TRANSFORM_CACHE_TTL
          query_params["n"] = transformed
        else
          @@n_transform_cache.delete(n_value)
        end
      end

      # Only call companion if not served from cache
      if query_params["n"] == n_value
        begin
          companion_headers = HTTP::Headers{
            "Content-Type"  => "application/json; charset=UTF-8",
            "Authorization" => "Bearer #{CONFIG.invidious_companion_key}",
          }

          COMPANION_POOL.client do |wrapper|
            base_path = wrapper.companion.private_url.path
            wrapper.client.post(
              "#{base_path}/youtubei/v1/n_transform",
              companion_headers,
              body: {n: n_value}.to_json
            ) do |resp|
              if resp.status_code == 200
                result = JSON.parse(resp.body_io)
                if transformed = result["n"]?.try &.as_s
                  query_params["n"] = transformed
                  if @@n_transform_cache.size >= N_TRANSFORM_CACHE_MAX
                    oldest_key = @@n_transform_cache.each.min_by { |_, v| v[1] }.first
                    @@n_transform_cache.delete(oldest_key)
                  end
                  @@n_transform_cache[n_value] = {transformed, Time.utc}
                end
              end
            end
          end
        rescue ex
          LOGGER.debug("N parameter transform failed: #{ex.message}")
        end
      end
    end

    host = "https://#{host}"
    url = "/videoplayback?#{query_params}"

    headers = HTTP::Headers.new
    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    # See: https://github.com/iv-org/invidious/issues/3302
    range_header = env.request.headers["Range"]?
    sq = query_params["sq"]?
    if range_header.nil? && sq.nil?
      range_for_head = query_params["range"]? || "0-640"
      headers["Range"] = "bytes=#{range_for_head}"
    end

    if request_target = env.params.query["path"]?
      url = request_target

      if transformed_n = query_params["n"]?
        url = url.sub(/\/n\/[^\/]+/, "/n/#{transformed_n}")
      end
    end

    is_live_segment = Helpers.livestream_segment_request?(url, query_params)
    client = make_client(URI.parse(host), region, force_resolve: true, force_youtube_headers: is_live_segment)
    response = HTTP::Client::Response.new(500)
    5.times do
      begin
        response = client.head(url, headers)

        if response.headers["Location"]?
          location = URI.parse(response.headers["Location"])
          unless location.scheme == "https" &&
                 location.host.try { |redirect_host| Invidious::HttpServer::Utils.valid_video_playback_host?(redirect_host) } &&
                 location.user.nil? && location.password.nil? &&
                 (location.port.nil? || location.port == 443)
            return Errors.error_template(400, "Invalid playback redirect.")
          end
          env.response.headers["Access-Control-Allow-Origin"] = "*"

          new_host = "#{location.scheme}://#{location.host}"
          url = Invidious::HttpServer::Utils.redirect_request_target(location)
          redirected_is_live_segment = Helpers.livestream_segment_request?(url, query_params, is_live_segment)

          if new_host != host || redirected_is_live_segment != is_live_segment
            host = new_host
            client.close
            client = make_client(URI.parse(host), region, force_resolve: true, force_youtube_headers: redirected_is_live_segment)
          end

          is_live_segment = redirected_is_live_segment
        else
          break
        end
      rescue Socket::Addrinfo::Error
        if !mns.empty?
          mn = mns.pop
        end
        fvip = "3"

        fallback_host = "r#{fvip}---#{mn}.googlevideo.com"
        unless Invidious::HttpServer::Utils.valid_video_playback_host?(fallback_host)
          return Errors.error_template(400, "Invalid \"host\" parameter.")
        end
        host = "https://#{fallback_host}"
        client.close
        client = make_client(URI.parse(host), region, force_resolve: true, force_youtube_headers: is_live_segment)
      rescue
      end
    end

    headers.delete("Range") if range_header.nil?

    playback_statistics = Invidious::Helpers.get_playback_statistic
    playback_statistics["totalRequests"] += 1

    # Don't halt on HEAD failure for live stream segments.
    # YouTube often returns 403 for HEAD requests on live segments
    # while the actual GET request succeeds.
    if response.status_code >= 400 && !(is_live_segment && response.status_code == 403)
      env.response.content_type = "text/plain"
      haltf env, response.status_code
    elsif response.status_code < 400
      playback_statistics["successfulRequests"] += 1
    end

    if is_live_segment
      if CONFIG.disabled?("livestreams")
        return Errors.error_template(403, "Administrator has disabled this endpoint.")
      end

      begin
        response_bytes = 0_i64
        max_segment_attempts = 6
        response_status = 200
        segment_data = IO::Memory.new

        max_segment_attempts.times do |attempt|
          response_bytes = 0_i64
          segment_data = IO::Memory.new

          client.get(url, headers) do |resp|
            response_status = resp.status_code

            resp.headers.each do |key, value|
              if !RESPONSE_HEADERS_BLACKLIST.includes?(key.downcase)
                env.response.headers[key] = value
              end
            end

            env.response.headers["Access-Control-Allow-Origin"] = "*"

            if location = resp.headers["Location"]?
              url = Invidious::HttpServer::Utils.proxy_video_url(location, region: region)
              return env.redirect url
            end

            if resp.status_code >= 400
              break
            end

            response_bytes = Helpers.proxy_file(resp, segment_data)
          end

          break if response_bytes > 0 || response_status >= 400 || attempt == max_segment_attempts - 1

          sleep 250.milliseconds
        end

        if response_bytes > 0
          env.response.status_code = response_status
          segment_data.seek(0)
          IO.copy(segment_data, env.response)
        else
          env.response.status_code = response_status
        end
      rescue
      end
    else
      if query_params["title"]? && CONFIG.disabled?("downloads") ||
         CONFIG.disabled?("dash")
        return Errors.error_template(403, "Administrator has disabled this endpoint.")
      end

      return stream_video(env, client, url, headers, region) do
        make_client(URI.parse(host), region, force_resolve: true)
      end
    end
    client.close
  end

  def self.stream_video(env, client, url, headers, region, &)
    query_params = env.params.query
    content_length = nil
    first_chunk = true
    parsed = parse_range(env.request.headers["Range"]?)
    unless parsed
      env.response.status_code = 416
      return
    end
    range_start, range_end = parsed
    suffix = range_start if range_start < 0
    chunk_start = range_start
    chunk_end = range_end

    if !chunk_end || chunk_end - chunk_start >= HTTP_CHUNK_SIZE
      chunk_end = chunk_start + HTTP_CHUNK_SIZE - 1
    end

    retried = false
    buffer = Bytes.new(IO::DEFAULT_BUFFER_SIZE)
    loop do
      if !range_end && content_length
        range_end = content_length - 1
      end

      if range_end && chunk_start > range_end
        break
      end

      if range_end && chunk_end > range_end
        chunk_end = range_end
      end

      headers["Range"] = suffix ? "bytes=#{suffix}" : "bytes=#{chunk_start}-#{chunk_end}"
      resumable = true
      incomplete = false

      begin
        client.get(url, headers) do |resp|
          encoding = resp.headers["Content-Encoding"]?
          encoded = encoding && encoding != "identity"
          if suffix && !resp.headers["Location"]?
            upstream = resp.headers["Content-Range"]?
            total = upstream.try &.partition('/').last.to_i64?
            if resp.status_code != 206 || !total || total <= 0
              env.response.status_code = resp.status_code >= 400 ? resp.status_code : 502
              return
            end
            content_length = total
            range_start = chunk_start = Math.max(0_i64, total + suffix)
            range_end = chunk_end = total - 1
            if upstream != "bytes #{chunk_start}-#{chunk_end}/#{total}"
              env.response.status_code = 502
              return
            end
            suffix = nil
          end
          if retried
            # A server ignoring Range would duplicate bytes already streamed.
            range = resp.headers["Content-Range"]?
            if encoded || resp.status_code != 206 || !range.try(&.starts_with?("bytes #{chunk_start}-"))
              env.response.status_code = 502 if first_chunk
              return
            end
          end

          if first_chunk
            if !env.request.headers["Range"]? && resp.status_code == 206
              env.response.status_code = 200
            else
              env.response.status_code = resp.status_code
            end

            resp.headers.each do |key, value|
              if !RESPONSE_HEADERS_BLACKLIST.includes?(key.downcase) && key.downcase != "content-range"
                env.response.headers[key] = value
              end
            end

            env.response.headers["Access-Control-Allow-Origin"] = "*"

            if location = resp.headers["Location"]?
              url = Invidious::HttpServer::Utils.proxy_video_url(location, region: region)

              if title = query_params["title"]?
                url = "#{url}&title=#{URI.encode_www_form(title)}"
              end

              return env.redirect url
            end

            if title = query_params["title"]?
              # https://blog.fastmail.com/2011/06/24/download-non-english-filenames/
              filename = URI.encode_www_form(title, space_to_plus: false)
              header = "attachment; filename=\"#{filename}\"; filename*=UTF-8''#{filename}"
              env.response.headers["Content-Disposition"] = header
            end

            if content_length || !resp.headers.includes_word?("Transfer-Encoding", "chunked")
              content_length ||= resp.headers["Content-Range"].split("/")[-1].to_i64
              if env.request.headers["Range"]?
                env.response.headers["Content-Range"] = "bytes #{range_start}-#{range_end || (content_length - 1)}/#{content_length}"
                env.response.content_length = ((range_end.try &.+ 1) || content_length) - range_start
              else
                env.response.content_length = content_length
              end
            end
            first_chunk = false
          end

          if encoded
            # Re-encoded bytes don't correspond to upstream range offsets.
            resumable = false
            Invidious::Helpers.proxy_file(resp, env)
          else
            while (size = resp.body_io.read(buffer)) > 0
              resumable = false
              env.response.write(buffer[0, size])
              chunk_start += size
              resumable = true
            end
            # A fixed-length response can reach EOF without raising an error.
            if resp.status_code == 206 && content_length
              incomplete = chunk_start <= chunk_end && chunk_start < content_length
            end
          end
        end
      rescue ex
        break unless resumable && ex.is_a?(IO::Error)
        break unless ex.os_error == Errno::ECONNRESET || ex.message == "Error reading socket: Connection reset by peer"
        incomplete = true
      end

      if incomplete
        break if retried
        client.close
        client = yield
        if chunk_start <= chunk_end
          retried = true
          next
        end
      end

      chunk_start = chunk_end + 1
      chunk_end += HTTP_CHUNK_SIZE
      retried = false
    end
  ensure
    client.close
  end

  # /videoplayback/*
  def self.get_video_playback_greedy(env)
    return Errors.error_template(403, Config::NO_PLAYER_BACKEND_MESSAGE) if !CONFIG.player_backend?
    request_path = env.request.path
    path = request_path

    path = path.lchop("/videoplayback/")
    path = path.rchop("/")

    path = path.gsub(/mime\/\w+\/\w+/) do |mimetype|
      mimetype = mimetype.split("/")
      mimetype[0] + "/" + mimetype[1] + "%2F" + mimetype[2]
    end

    path = path.split("/")

    raw_params = {} of String => Array(String)
    path.each_slice(2) do |pair|
      key, value = pair
      value = URI.decode_www_form(value)

      if raw_params[key]?
        raw_params[key] << value
      else
        raw_params[key] = [value]
      end
    end

    env.params.query.each do |key, value|
      if raw_params[key]?
        raw_params[key] << value
      else
        raw_params[key] = [value]
      end
    end

    if request_path.includes?("/file/seg.ts")
      raw_params["path"] = [request_path]
    end

    query_params = HTTP::Params.new(raw_params)

    env.response.headers["Access-Control-Allow-Origin"] = "*"
    return env.redirect "/videoplayback?#{query_params}"
  end

  # /videoplayback/* && /videoplayback/*
  def self.options_video_playback(env)
    env.response.headers.delete("Content-Type")
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.response.headers["Access-Control-Allow-Methods"] = "GET, OPTIONS"
    env.response.headers["Access-Control-Allow-Headers"] = "Content-Type, Range"
  end

  # /latest_version
  #
  # YouTube /videoplayback links expire after 6 hours,
  # so we have a mechanism here to redirect to the latest version
  def self.latest_version(env)
    return Errors.error_template(403, Config::NO_PLAYER_BACKEND_MESSAGE) if !CONFIG.player_backend?
    if CONFIG.invidious_companion.present?
      invidious_companion = CONFIG.invidious_companion.sample
      return env.redirect "#{invidious_companion.public_url}/latest_version?#{env.params.query}"
    end

    id = env.params.query["id"]?
    itag = env.params.query["itag"]?.try &.to_i?

    # Sanity checks
    unless id && validate_video_id(id)
      return Errors.error_template(400, InvalidVideoID.new(id))
    end

    if !itag.nil? && (itag <= 0 || itag >= 1000)
      return Errors.error_template(400, "Invalid itag")
    end

    region = env.params.query["region"]?
    local = (env.params.query["local"]? == "true")

    title = env.params.query["title"]?

    if title && CONFIG.disabled?("downloads")
      return Errors.error_template(403, "Administrator has disabled this endpoint.")
    end

    begin
      video = get_video(id, region: region)
    rescue ex : NotFoundException
      return Errors.error_template(404, ex)
    rescue ex
      return Errors.error_template(500, ex)
    end

    if itag.nil?
      fmt = video.fmt_stream[-1]?
    else
      fmt = video.fmt_stream.find(nil) { |f| f["itag"].as_i == itag } || video.adaptive_fmts.find(nil) { |f| f["itag"].as_i == itag }
    end
    url = fmt.try &.["url"]?.try &.as_s

    if !url
      haltf env, status_code: 404
    end

    if local
      url = URI.parse(url).request_target.not_nil!
      url += "&title=#{URI.encode_www_form(title, space_to_plus: false)}" if title
    end

    return env.redirect url
  end
end
