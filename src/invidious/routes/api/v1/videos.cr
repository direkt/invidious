require "html"

module Invidious::Routes::API::V1::Videos
  private INTERNET_ARCHIVE_URL             = URI.parse("https://archive.org")
  private CHARS_SAFE                       = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  private SPONSORBLOCK_API_URL             = URI.parse("https://sponsor.ajay.app")
  private SPONSORBLOCK_CATEGORIES          = %w[sponsor intro outro interaction selfpromo music_offtopic preview filler]
  private SPONSORBLOCK_CONNECT_TIMEOUT     = 5.seconds
  private SPONSORBLOCK_READ_TIMEOUT        = 10.seconds
  private SPONSORBLOCK_CACHE_TTL           = 10.minutes
  private SPONSORBLOCK_CACHE_MAX_ENTRIES   = 500
  private LIVE_STORYBOARD_INTERVAL_SECONDS = 5.0
  private LIVE_STORYBOARD_CACHE_TTL        = 30.seconds
  private LIVE_STORYBOARD_WINDOW_SECONDS   = 30.minutes.total_seconds.to_i
  private LIVE_STORYBOARD_MAX_IMAGES       = 16_777_216
  @@live_storyboard_image_cache = {} of String => {Int32, Time}
  @@sponsorblock_cache = {} of String => {String, Time}

  private def self.current_host_url(env) : String
    # Prefer the host the client actually used, so storyboard URLs stay
    # same-origin (CSP img-src 'self') whether the instance is reached by
    # IP, hostname or a reverse proxy. Fall back to the configured domain.
    host = env.request.headers["X-Forwarded-Host"]?.try &.split(',').first.strip
    host ||= env.request.headers["Host"]?

    if host.nil? || host.empty?
      return HOST_URL if !HOST_URL.empty?
      host = "127.0.0.1:#{Kemal.config.port}"
    end

    scheme = env.request.headers["X-Forwarded-Proto"]?.try &.split(',').first.strip
    scheme ||= (CONFIG.https_only || Kemal.config.ssl) ? "https" : "http"

    "#{scheme}://#{host}"
  end

  private def self.live_storyboard_image_exists?(client : HTTP::Client, sb : Invidious::Videos::Storyboard, index : Int32) : Bool
    work_url = sb.url.dup
    work_url.path = sb.url.path.sub("$M", index.to_s)

    client.head(work_url.request_target).status_code < 400
  rescue
    false
  end

  private def self.resolve_live_storyboard_images_count(sb : Invidious::Videos::Storyboard) : Int32
    cache_key = sb.url.to_s
    if cached = @@live_storyboard_image_cache[cache_key]?
      image_count, cached_at = cached
      return image_count if Time.utc - cached_at < LIVE_STORYBOARD_CACHE_TTL
      @@live_storyboard_image_cache.delete(cache_key)
    end

    host = URI.parse("#{sb.url.scheme}://#{sb.url.host}")
    image_count = make_client(host) do |client|
      if !live_storyboard_image_exists?(client, sb, 0)
        0
      else
        low = 0
        high = 1

        while high < LIVE_STORYBOARD_MAX_IMAGES && live_storyboard_image_exists?(client, sb, high)
          low = high
          high *= 2
        end

        if high >= LIVE_STORYBOARD_MAX_IMAGES && live_storyboard_image_exists?(client, sb, high)
          LIVE_STORYBOARD_MAX_IMAGES
        else
          while low + 1 < high
            mid = (low + high) // 2

            if live_storyboard_image_exists?(client, sb, mid)
              low = mid
            else
              high = mid
            end
          end

          low + 1
        end
      end
    end

    if image_count > 0
      @@live_storyboard_image_cache[cache_key] = {image_count, Time.utc}
    end

    image_count
  end

  def self.videos(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.content_type = "application/json"

    id = env.params.url["id"]
    region = env.params.query["region"]?
    proxy = {"1", "true"}.any? &.== env.params.query["local"]?

    begin
      video = get_video(id, region: region)
    rescue ex : NotFoundException
      return Errors.error_json(404, ex)
    rescue ex
      return Errors.error_json(500, ex)
    end

    # Unplayable videos (except upcoming premieres) are an error, as before
    # the watch page started rendering them.
    if reason = video.unplayable_reason
      return Errors.error_json(500, InfoException.new(HTML.unescape(video.subreason || reason)))
    end

    return JSON.build do |json|
      Invidious::JSONify::APIv1.video(video, json, locale: locale, proxy: proxy)
    end
  end

  def self.captions(env)
    env.response.content_type = "application/json"
    return Errors.error_json(403, Config::NO_PLAYER_BACKEND_MESSAGE) if !CONFIG.player_backend?

    id = env.params.url["id"]
    region = env.params.query["region"]? || env.params.body["region"]?

    # Sanity checks
    unless validate_video_id(id)
      return Errors.error_json(400, InvalidVideoID.new(id))
    end

    # See https://github.com/ytdl-org/youtube-dl/blob/6ab30ff50bf6bd0585927cb73c7421bef184f87a/youtube_dl/extractor/youtube.py#L1354
    # It is possible to use `/api/timedtext?type=list&v=#{id}` and
    # `/api/timedtext?type=track&v=#{id}&lang=#{lang_code}` directly,
    # but this does not provide links for auto-generated captions.
    #
    # In future this should be investigated as an alternative, since it does not require
    # getting video info.

    begin
      video = get_video(id, region: region)
    rescue NotFoundException
      haltf env, 404
    rescue
      haltf env, 500
    end

    # Unplayable videos are an error, as before the watch page started rendering them
    haltf env, 500 if video.unplayable_reason

    captions = video.captions

    label = env.params.query["label"]?
    lang = env.params.query["lang"]?
    tlang = env.params.query["tlang"]?

    if !label && !lang
      response = JSON.build do |json|
        json.object do
          json.field "captions" do
            json.array do
              captions.each do |caption|
                json.object do
                  json.field "label", caption.name
                  json.field "languageCode", caption.language_code
                  json.field "url", "/api/v1/captions/#{id}?label=#{URI.encode_www_form(caption.name)}"
                end
              end
            end
          end
        end
      end

      return response
    end

    env.response.content_type = "text/vtt; charset=UTF-8"

    if lang
      caption = captions.select(&.language_code.== lang)
    else
      caption = captions.select(&.name.== label)
    end

    if caption.empty?
      haltf env, 404
    else
      caption = caption[0]
    end

    begin
      if CONFIG.use_innertube_for_captions
        params = Invidious::Videos::Transcript.generate_param(id, caption.language_code, caption.auto_generated)

        transcript = Invidious::Videos::Transcript.from_raw(
          YoutubeAPI.get_transcript(params),
          caption.language_code,
          caption.auto_generated
        )

        webvtt = transcript.to_vtt
      else
        # Timedtext API handling
        url = URI.parse("#{caption.base_url}&tlang=#{tlang}").request_target

        # Auto-generated captions often have cues that aren't aligned properly with the video,
        # as well as some other markup that makes it cumbersome, so we try to fix that here
        if caption.name.includes? "auto-generated"
          caption_xml = YT_POOL.client &.get(url).body

          settings_field = {
            "Kind"     => "captions",
            "Language" => "#{tlang || caption.language_code}",
          }

          if caption_xml.starts_with?("<?xml")
            webvtt = caption.timedtext_to_vtt(caption_xml, tlang)
          else
            caption_xml = XML.parse(caption_xml)

            webvtt = WebVTT.build(settings_field) do |builder|
              caption_nodes = caption_xml.xpath_nodes("//transcript/text")
              caption_nodes.each_with_index do |node, i|
                start_time = node["start"].to_f.seconds
                duration = node["dur"]?.try &.to_f.seconds
                duration ||= start_time

                if caption_nodes.size > i + 1
                  end_time = caption_nodes[i + 1]["start"].to_f.seconds
                else
                  end_time = start_time + duration
                end

                text = HTML.unescape(node.content)
                text = text.gsub(/<font color="#[a-fA-F0-9]{6}">/, "")
                text = text.gsub(/<\/font>/, "")
                if md = text.match(/(?<name>.*) : (?<text>.*)/)
                  text = "<v #{md["name"]}>#{md["text"]}</v>"
                end

                builder.cue(start_time, end_time, text)
              end
            end
          end
        else
          uri = URI.parse(url)
          query_params = uri.query_params
          query_params["fmt"] = "vtt"
          uri.query_params = query_params
          webvtt = YT_POOL.client &.get(uri.request_target).body

          if webvtt.starts_with?("<?xml")
            webvtt = caption.timedtext_to_vtt(webvtt)
          else
            # Some captions have "align:[start/end]" and "position:[num]%"
            # attributes. Those are causing issues with VideoJS, which is unable
            # to properly align the captions on the video, so we remove them.
            #
            # See: https://github.com/iv-org/invidious/issues/2391
            webvtt = webvtt.gsub(/([0-9:.]{12} --> [0-9:.]{12}).+/, "\\1")
          end
        end
      end
    rescue ex : NotFoundException
      return Errors.error_json(404, ex)
    rescue ex
      LOGGER.warn("captions: #{id}: #{ex.message}")
      return Errors.error_json(502, "Unable to fetch captions from YouTube.")
    end

    if title = env.params.query["title"]?
      # https://blog.fastmail.com/2011/06/24/download-non-english-filenames/
      env.response.headers["Content-Disposition"] = "attachment; filename=\"#{URI.encode_www_form(title)}\"; filename*=UTF-8''#{URI.encode_www_form(title)}"
    end

    webvtt
  end

  # Fetches YouTube storyboards
  #
  # Which are sprites containing x * y preview
  # thumbnails for individual scenes in a video.
  # See https://support.jwplayer.com/articles/how-to-add-preview-thumbnails
  def self.storyboards(env)
    env.response.content_type = "application/json"
    return Errors.error_json(403, Config::NO_PLAYER_BACKEND_MESSAGE) if !CONFIG.player_backend?

    id = env.params.url["id"]
    region = env.params.query["region"]?

    begin
      video = get_video(id, region: region)
    rescue NotFoundException
      haltf env, 404
    rescue
      haltf env, 500
    end

    haltf env, 500 if video.unplayable_reason

    width = env.params.query["width"]?.try &.to_i
    height = env.params.query["height"]?.try &.to_i

    if !width && !height
      response = JSON.build do |json|
        json.object do
          json.field "storyboards" do
            Invidious::JSONify::APIv1.storyboards(json, id, video.storyboards)
          end
        end
      end

      return response
    end

    env.response.content_type = "text/vtt"

    # Select a storyboard matching the user's provided width/height
    storyboard = video.storyboards.select { |x| x.width == width || x.height == height }

    if storyboard.empty?
      # Fall back to nearest storyboard size so a video with only alternate
      # sprite dimensions (for example livestream thumbnails) can still serve
      # preview tiles.
      storyboard = video.storyboards.sort_by do |x|
        width_delta = width ? (x.width - width).abs : 1_000_000
        height_delta = height ? (x.height - height).abs : 1_000_000
        width_delta + height_delta
      end
      storyboard = storyboard[0, 1]
    end

    haltf env, 404 if storyboard.empty?

    # Alias variable, to make the code below esaier to read
    sb = storyboard[0]

    # Some base URL segments that we'll use to craft the final URLs
    proxied_base = URI.parse(current_host_url(env))
    work_url = proxied_base.dup
    work_url.path = sb.proxied_url.path
    work_url.query = sb.proxied_url.query
    template_path = sb.proxied_url.path

    # Initialize cue timing variables
    # NOTE: videojs-vtt-thumbnails gets lost when the cue times don't overlap
    # (i.e: if cue[n] end time is 1:06:25.000, cue[n+1] start time should be 1:06:25.000)
    images_count = sb.images_count
    interval_ms = sb.interval
    image_indexes = (0...images_count).to_a

    if images_count <= 0
      available_images_count = resolve_live_storyboard_images_count(sb)
      haltf env, 404 if available_images_count <= 0

      interval_ms = (LIVE_STORYBOARD_INTERVAL_SECONDS * 1_000).to_i
      thumbnails_per_image = sb.rows * sb.columns
      seconds_per_image = LIVE_STORYBOARD_INTERVAL_SECONDS * thumbnails_per_image
      desired_images_count = (LIVE_STORYBOARD_WINDOW_SECONDS / seconds_per_image).ceil.to_i + 1
      desired_images_count = {desired_images_count, available_images_count}.min

      first_image_index = {available_images_count - desired_images_count, 0}.max
      image_indexes = (first_image_index...available_images_count).to_a
    end

    time_delta = interval_ms.milliseconds
    start_time = 0.milliseconds
    end_time = time_delta

    # Build a VTT file for VideoJS-vtt plugin
    vtt_file = WebVTT.build do |vtt|
      image_indexes.each do |i|
        # Replace the variable component part of the path
        work_url.path = template_path.sub("$M", i)

        sb.rows.times do |j|
          sb.columns.times do |k|
            # The URL fragment represents the offset of the thumbnail inside the storyboard image
            work_url.fragment = "xywh=#{sb.width * k},#{sb.height * j},#{sb.width - 2},#{sb.height}"

            vtt.cue(start_time, end_time, work_url.to_s)

            start_time += time_delta
            end_time += time_delta
          end
        end
      end
    end

    # videojs-vtt-thumbnails is not compliant to the VTT specification, it
    # doesn't unescape the HTML entities, so we have to do it here:
    # TODO: remove this when we migrate to VideoJS 8
    return HTML.unescape(vtt_file)
  end

  def self.annotations(env)
    env.response.content_type = "text/xml"

    video_id = env.params.url["id"]
    source = env.params.query["source"]?
    source ||= "archive"

    unless video_id && validate_video_id(video_id)
      haltf env, 400
    end

    case source
    when "archive"
      if CONFIG.cache_annotations && (cached_annotation = Invidious::Database::Annotations.select(video_id))
        annotations = cached_annotation.annotations
      else
        index = CHARS_SAFE.index!(video_id[0]).to_s.rjust(2, '0')

        # IA doesn't handle leading hyphens,
        # so we use https://archive.org/details/youtubeannotations_64
        if index == "62"
          index = "64"
          video_id = video_id.sub(/^-/, 'A')
        end

        file = URI.encode_www_form("#{video_id[0, 3]}/#{video_id}.xml")

        location = make_client(INTERNET_ARCHIVE_URL, &.get("/download/youtubeannotations_#{index}/#{video_id[0, 2]}.tar/#{file}"))

        if !location.headers["Location"]?
          env.response.status_code = location.status_code
        end

        response = make_client(URI.parse(location.headers["Location"]), &.get(location.headers["Location"]))

        if response.body.empty?
          haltf env, 404
        end

        if response.status_code != 200
          haltf env, response.status_code
        end

        annotations = response.body

        Invidious::Helpers.cache_annotation(video_id, annotations)
      end
    else # "youtube"
      response = YT_POOL.client &.get("/annotations_invideo?video_id=#{video_id}")

      if response.status_code != 200
        haltf env, response.status_code
      end

      annotations = response.body
    end

    etag = sha256(annotations)[0, 16]
    if env.request.headers["If-None-Match"]?.try &.== etag
      haltf env, 304
    else
      env.response.headers["ETag"] = etag
      annotations
    end
  end

  def self.comments(env)
    locale = env.get("preferences").as(Preferences).locale
    region = env.params.query["region"]?

    env.response.content_type = "application/json"

    id = env.params.url["id"]

    source = env.params.query["source"]?
    source ||= "youtube"

    thin_mode = env.params.query["thin_mode"]?
    thin_mode = thin_mode == "true"

    format = env.params.query["format"]?
    format ||= "json"

    action = env.params.query["action"]?
    # 2026-09-14 TODO: Check if action is or can be used somewhere
    # as is unused currently, but for some reason is it here.
    # ameba:disable Lint/UselessAssign
    action ||= "action_get_comments"

    continuation = env.params.query["continuation"]?
    sort_by = env.params.query["sort_by"]?.try &.downcase

    # 2026-10-18 TODO: Make a mechanism to remove unused
    # preferences from PREFS cookie of the clients
    # when some preferences are changed, like this one
    # which is a Reedit comments deprecation that appears
    # on preferences.
    #
    # Fallback for API users that still use Reddit as a source
    if source == "reddit"
      return Errors.error_json(410, RedditIsDeprecated.new)
    end

    if source == "youtube"
      sort_by ||= "top"

      begin
        comments = Comments.fetch_youtube(id, continuation, format, locale, thin_mode, region, sort_by: sort_by)
      rescue NotFoundException
        if format == "json"
          return {"comments" => [] of String}.to_json
        else
          return {"contentHtml" => "", "commentCount" => 0}.to_json
        end
      rescue ex
        return Errors.error_json(500, ex)
      end

      return comments
    end
  end

  def self.sponsors(env)
    env.response.content_type = "application/json"

    id = env.params.url["id"]

    unless validate_video_id(id)
      return Errors.error_json(400, "Invalid video ID")
    end

    categories = env.get("preferences").as(Preferences).sponsor_block_categories
      .select { |category| SPONSORBLOCK_CATEGORIES.includes?(category) }
    return "[]" if categories.empty?

    # `refresh=1` skips the cached copy, e.g. right after submitting a segment.
    cache_key = sponsorblock_cache_key(id, categories)
    unless env.params.query["refresh"]? == "1"
      if cached = sponsorblock_cache_get(cache_key)
        return cached
      end
    end

    uri = sponsorblock_request_url(id, categories)

    begin
      client = HTTP::Client.new(uri)
      client.connect_timeout = SPONSORBLOCK_CONNECT_TIMEOUT
      client.read_timeout = SPONSORBLOCK_READ_TIMEOUT
      begin
        response = client.get(uri.request_target)
      ensure
        client.close
      end
    rescue
      return Errors.error_json(502, "Unable to reach SponsorBlock")
    end

    case response.status_code
    when 200
      return sponsorblock_cache_put(cache_key, response.body.empty? ? "[]" : response.body)
    when 404
      # SponsorBlock answers 404 when a video has no segments.
      return sponsorblock_cache_put(cache_key, "[]")
    else
      return Errors.error_json(response.status_code, response.body.empty? ? "Unable to fetch SponsorBlock data" : response.body)
    end
  end

  def self.sponsorblock_cache_key(id : String, categories : Array(String)) : String
    "#{id}:#{categories.sort.join(',')}"
  end

  def self.sponsorblock_cache_get(key : String, now : Time = Time.utc) : String?
    if cached = @@sponsorblock_cache[key]?
      body, stored_at = cached
      return body if now - stored_at < SPONSORBLOCK_CACHE_TTL
      @@sponsorblock_cache.delete(key)
    end
    nil
  end

  def self.sponsorblock_cache_put(key : String, body : String, now : Time = Time.utc) : String
    if @@sponsorblock_cache.size >= SPONSORBLOCK_CACHE_MAX_ENTRIES && !@@sponsorblock_cache.has_key?(key)
      @@sponsorblock_cache.reject! { |_, entry| now - entry[1] >= SPONSORBLOCK_CACHE_TTL }
      @@sponsorblock_cache.clear if @@sponsorblock_cache.size >= SPONSORBLOCK_CACHE_MAX_ENTRIES
    end
    @@sponsorblock_cache[key] = {body, now}
    body
  end

  def self.sponsorblock_request_url(id : String, categories : Array(String)) : URI
    query = HTTP::Params{"videoID" => id, "categories" => categories.to_json}
    URI.parse("#{SPONSORBLOCK_API_URL}/api/skipSegments?#{query}")
  end

  def self.clips(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.content_type = "application/json"

    clip_id = env.params.url["id"]
    region = env.params.query["region"]?
    proxy = {"1", "true"}.any? &.== env.params.query["local"]?

    response = YoutubeAPI.resolve_url("https://www.youtube.com/clip/#{clip_id}")
    return Errors.error_json(400, "Invalid clip ID") if response["error"]?

    video_id = response.dig?("endpoint", "watchEndpoint", "videoId").try &.as_s
    return Errors.error_json(400, "Invalid clip ID") if video_id.nil?

    start_time = nil
    end_time = nil
    clip_title = nil

    if params = response.dig?("endpoint", "watchEndpoint", "params").try &.as_s
      start_time, end_time, clip_title = Invidious::Videos::Clip.parse_clip_parameters(params)
    end

    begin
      video = get_video(video_id, region: region)
    rescue ex : NotFoundException
      return Errors.error_json(404, ex)
    rescue ex
      return Errors.error_json(500, ex)
    end

    if reason = video.unplayable_reason
      return Errors.error_json(500, InfoException.new(HTML.unescape(video.subreason || reason)))
    end

    return JSON.build do |json|
      json.object do
        json.field "startTime", start_time
        json.field "endTime", end_time
        json.field "clipTitle", clip_title
        json.field "video" do
          Invidious::JSONify::APIv1.video(video, json, locale: locale, proxy: proxy)
        end
      end
    end
  end

  # Fetches transcripts from YouTube
  #
  # Use the `lang` and `autogen` query parameter to select which transcript to fetch
  # Request without any URL parameters to see all the available transcripts.
  def self.transcripts(env)
    env.response.content_type = "application/json"

    id = env.params.url["id"]
    lang = env.params.query["lang"]?
    label = env.params.query["label"]?
    auto_generated = env.params.query["autogen"]? ? true : false

    # Without `lang`, the transcripts are listed from the captions of the player data
    if !lang && !CONFIG.player_backend?
      return Errors.error_json(403, Config::NO_PLAYER_BACKEND_MESSAGE)
    end

    # Return all available transcript options when none is given
    if !label && !lang
      begin
        video = get_video(id)
      rescue ex : NotFoundException
        return Errors.error_json(404, ex)
      rescue ex
        return Errors.error_json(500, ex)
      end

      if reason = video.unplayable_reason
        return Errors.error_json(500, InfoException.new(HTML.unescape(video.subreason || reason)))
      end

      response = JSON.build do |json|
        # The amount of transcripts available to fetch is the
        # same as the amount of captions available.
        available_transcripts = video.captions

        json.object do
          json.field "transcripts" do
            json.array do
              available_transcripts.each do |transcript|
                json.object do
                  json.field "label", transcript.name
                  json.field "languageCode", transcript.language_code
                  json.field "autoGenerated", transcript.auto_generated

                  if transcript.auto_generated
                    json.field "url", "/api/v1/transcripts/#{id}?lang=#{URI.encode_www_form(transcript.language_code)}&autogen"
                  else
                    json.field "url", "/api/v1/transcripts/#{id}?lang=#{URI.encode_www_form(transcript.language_code)}"
                  end
                end
              end
            end
          end
        end
      end

      return response
    end

    # If lang is not given then we attempt to fetch
    # the transcript through the given label
    if lang.nil?
      begin
        video = get_video(id)
      rescue ex : NotFoundException
        return Errors.error_json(404, ex)
      rescue ex
        return Errors.error_json(500, ex)
      end

      if reason = video.unplayable_reason
        return Errors.error_json(500, InfoException.new(HTML.unescape(video.subreason || reason)))
      end

      target_transcript = video.captions.select(&.name.== label)
      if target_transcript.empty?
        return Errors.error_json(404, NotFoundException.new("Requested transcript does not exist"))
      else
        target_transcript = target_transcript[0]
        lang, auto_generated = target_transcript.language_code, target_transcript.auto_generated
      end
    end

    params = Invidious::Videos::Transcript.generate_param(id, lang, auto_generated)

    begin
      transcript = Invidious::Videos::Transcript.from_raw(
        YoutubeAPI.get_transcript(params), lang, auto_generated
      )
    rescue ex : NotFoundException
      return Errors.error_json(404, ex)
    rescue ex
      LOGGER.warn("transcripts: #{id}: #{ex.message}")
      return Errors.error_json(502, "Unable to fetch transcript from YouTube.")
    end

    return transcript.to_json
  end
end
