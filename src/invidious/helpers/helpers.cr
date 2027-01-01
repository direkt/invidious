require "./macros"

struct Nonce
  include DB::Serializable

  property nonce : String
  property expire : Time
end

struct SessionId
  include DB::Serializable

  property id : String
  property email : String
  property issued : String
end

struct Annotation
  include DB::Serializable

  property id : String
  property annotations : String
end

module Invidious::Helpers
  extend self

  private TEST_IDS = {"AgbeGFYluEA", "BaW_jenozKc", "a9LDPn-MO4I", "ddFvjfvPnqk", "iqKdEhx-dD4"}

  def html_to_content(description_html : String)
    description = description_html.gsub(/(<br>)|(<br\/>)/, {
      "<br>":  "\n",
      "<br/>": "\n",
    })

    if !description.empty?
      description = XML.parse_html(description).content.strip("\n ")
    end

    return description
  end

  def append_query_param(url : String, key : String, value : String)
    parsed = URI.parse(url)
    query = parsed.query_params
    query[key] = value
    parsed.query_params = query

    parsed.request_target
  rescue URI::Error
    url
  end

  def cache_annotation(id, annotations)
    if !CONFIG.cache_annotations
      return
    end

    body = XML.parse(annotations)
    nodeset = body.xpath_nodes(%q(/document/annotations/annotation))

    has_legacy_annotations = false
    nodeset.each do |node|
      if !{"branding", "card", "drawer"}.includes? node["type"]?
        has_legacy_annotations = true
        break
      end
    end

    Invidious::Database::Annotations.insert(id, annotations) if has_legacy_annotations
  end

  private def write_notification(output, id, response)
    output.puts "id: #{id}"
    output.puts "data: #{response.to_json}"
    output.puts
    output.flush
  end

  private def notification_clock
    {% if Time.class.has_method?(:instant) %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  def create_notification_stream(env, topics, connection_channel)
    connection = ::Channel(PQ::Notification).new(8)
    connection_channel.send({true, connection})

    locale = env.get("preferences").as(Preferences).locale

    since = env.params.query["since"]?.try &.to_i?
    id = 0

    # One writer owns replay, live events, debug output and heartbeats.
    begin
      if since
        since_unix = Time.unix(since)
        topics.each do |topic|
          next unless topic.match(/UC[A-Za-z0-9_-]{22}/)
          Invidious::Database::ChannelVideos.select_notfications(topic, since_unix).each do |video|
            write_notification(env.response, id, JSON.parse(video.to_json(locale)))
            id += 1
          end
        end
      end

      heartbeat = notification_clock
      debug_at = notification_clock if topics.includes?("debug")
      loop do
        now = notification_clock
        if now >= heartbeat
          env.response.puts ":keepalive #{Time.utc.to_unix}"
          env.response.puts
          env.response.flush
          heartbeat = now + (20 + rand(11)).seconds
        end

        if debug_at && now >= debug_at
          debug_at = now + 1.minute
          begin
            video = get_video(TEST_IDS.sample)
            video.published = Time.utc - {1.second, 1.minute, 1.hour, 1.day}.sample * (rand(30) + 5)
            response = JSON.parse(video.to_json(locale, nil))
          rescue ex
            LOGGER.warn("Skipping debug notification: #{ex.message}")
            next
          end
        else
          deadline = debug_at ? {heartbeat, debug_at}.min : heartbeat
          select
          when event = connection.receive?
            break unless event
          when timeout(deadline - now)
            next
          end
          begin
            notification = JSON.parse(event.payload)
            next unless topics.includes?(notification["topic"].as_s)
            video = get_video(notification["videoId"].as_s)
            next if video.error_only?
            video.published = Time.unix(notification["published"].as_i64)
            response = JSON.parse(video.to_json(locale, nil))
          rescue ex
            LOGGER.warn("Skipping notification: #{ex.message}")
            next
          end
        end
        write_notification(env.response, id, response)
        id += 1
      end
    rescue ex : IO::Error
      # Client disconnected.
    ensure
      connection_channel.send({false, connection})
    end
  end

  def extract_initial_data(body) : Hash(String, JSON::Any)
    return JSON.parse(body.match(/(window\["ytInitialData"\]|var\s*ytInitialData)\s*=\s*(?<info>{.*?});<\/script>/mx).try &.["info"] || "{}").as_h
  end

  def proxy_file(response, output : IO) : Int64
    if response.headers.includes_word?("Content-Encoding", "gzip")
      Compress::Gzip::Writer.open(output) do |deflate|
        IO.copy(response.body_io, deflate)
      end
    elsif response.headers.includes_word?("Content-Encoding", "deflate")
      Compress::Deflate::Writer.open(output) do |deflate|
        IO.copy(response.body_io, deflate)
      end
    else
      IO.copy(response.body_io, output)
    end
  end

  def proxy_file(response, env)
    proxy_file(response, env.response)
  end

  def livestream_segment_request?(url : String, query_params : HTTP::Params) : Bool
    !query_params["sq"]?.nil? || query_params["file"]? == "seg.ts" || url.includes?("file=seg.ts")
  end

  def livestream_segment_request?(url : String, query_params : HTTP::Params, already_live : Bool) : Bool
    already_live || livestream_segment_request?(url, query_params)
  end

  # Fetch the playback requests tracker from the statistics endpoint.
  #
  # Creates a new tracker when unavailable.
  def get_playback_statistic
    if (tracker = Invidious::Jobs::StatisticsRefreshJob::STATISTICS["playback"]) && tracker.as(Hash).empty?
      tracker = {
        "totalRequests"      => 0_i64,
        "successfulRequests" => 0_i64,
        "ratio"              => 0_f64,
      }

      Invidious::Jobs::StatisticsRefreshJob::STATISTICS["playback"] = tracker
    end

    return tracker.as(Hash(String, Int64 | Float64))
  end
end
