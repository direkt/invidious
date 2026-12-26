struct InvidiousChannel
  include DB::Serializable

  property id : String
  property author : String
  property updated : Time
  property deleted : Bool
  property subscribed : Time?
end

struct ChannelVideo
  include DB::Serializable

  property id : String
  property title : String
  property published : Time
  property updated : Time
  property ucid : String
  property author : String
  property length_seconds : Int32 = 0
  property live_now : Bool = false
  property premiere_timestamp : Time? = nil
  property views : Int64? = nil
  property is_short : Bool = false

  # The Atom link identifies Shorts even when the channel tabs lack a duration.
  def self.short_entry?(entry : XML::Node, video_id : String) : Bool
    links = entry.xpath_nodes("atom:link[@rel='alternate' or not(@rel)]/@href", {"atom" => "http://www.w3.org/2005/Atom"})
    links.any? { |link| URI.parse(link.content).path.rstrip('/') == "/shorts/#{video_id}" }
  end

  def to_json(locale, json : JSON::Builder)
    json.object do
      json.field "type", "shortVideo"

      json.field "title", self.title
      json.field "videoId", self.id
      json.field "videoThumbnails" do
        Invidious::JSONify::APIv1.thumbnails(json, self.id)
      end

      json.field "lengthSeconds", self.length_seconds

      json.field "author", self.author
      json.field "authorId", self.ucid
      json.field "authorUrl", "/channel/#{self.ucid}"
      json.field "published", self.published.to_unix
      json.field "publishedText", I18n.translate(locale, "`x` ago", recode_date(self.published, locale))

      json.field "viewCount", self.views
    end
  end

  def to_json(locale, _json : Nil = nil)
    JSON.build do |json|
      to_json(locale, json)
    end
  end

  def to_xml(locale, query_params, xml : XML::Builder)
    query_params["v"] = self.id

    xml.element("entry") do
      xml.element("id") { xml.text "yt:video:#{self.id}" }
      xml.element("yt:videoId") { xml.text self.id }
      xml.element("yt:channelId") { xml.text self.ucid }
      xml.element("title") { xml.text self.title }
      xml.element("link", rel: "alternate", href: "#{HOST_URL}/watch?#{query_params}")

      xml.element("author") do
        xml.element("name") { xml.text self.author }
        xml.element("uri") { xml.text "#{HOST_URL}/channel/#{self.ucid}" }
      end

      xml.element("content", type: "xhtml") do
        xml.element("div", xmlns: "http://www.w3.org/1999/xhtml") do
          xml.element("a", href: "#{HOST_URL}/watch?#{query_params}") do
            xml.element("img", src: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg")
          end
        end
      end

      xml.element("published") { xml.text self.published.to_s("%Y-%m-%dT%H:%M:%S%:z") }
      xml.element("updated") { xml.text self.updated.to_s("%Y-%m-%dT%H:%M:%S%:z") }

      xml.element("media:group") do
        xml.element("media:title") { xml.text self.title }
        xml.element("media:thumbnail", url: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg",
          width: "320", height: "180")
      end
    end
  end

  def to_xml(locale, _xml : Nil = nil)
    XML.build do |xml|
      to_xml(locale, xml)
    end
  end

  def to_tuple
    {% begin %}
      {
        {{ @type.instance_vars.map(&.name).splat }}
      }
    {% end %}
  end
end

class ChannelRedirect < Exception
  property channel_id : String

  def initialize(@channel_id)
  end
end

class FetchChannelStats
  getter rss_feed_missing = Atomic(Int32).new(0)
  getter rss_request_failed = Atomic(Int32).new(0)

  def record_rss_feed_missing
    @rss_feed_missing.add(1)
  end

  def record_rss_request_failed
    @rss_request_failed.add(1)
  end
end

def get_batch_channels(channels)
  finished_channel = Channel(String?).new
  max_threads = 10

  spawn do
    active_threads = 0
    active_channel = Channel(Nil).new

    channels.each do |ucid|
      if active_threads >= max_threads
        active_channel.receive
        active_threads -= 1
      end

      active_threads += 1
      spawn do
        begin
          Invidious::Channels::Channels.get_channel(ucid)
          finished_channel.send(ucid)
        rescue
          finished_channel.send(nil)
        ensure
          active_channel.send(nil)
        end
      end
    end
  end

  final = [] of String
  channels.size.times do
    if ucid = finished_channel.receive
      final << ucid
    end
  end

  return final
end

module Invidious::Channels::Channels
  extend self

  def get_channel(id) : InvidiousChannel
    channel = Invidious::Database::Channels.select(id)

    if channel.nil? || (Time.utc - channel.updated) > 2.days
      begin
        channel = Invidious::Channels::Channels.fetch_channel(id, pull_all_videos: false)
        Invidious::Database::Channels.insert(channel, update_on_conflict: true)
      rescue ex : InfoException
        if channel
          if ex.message == "Deleted or invalid channel"
            Invidious::Database::Channels.update_mark_deleted(id)
          end

          raise ex
        end

        # RSS feed may be unavailable for some channels.
        # Fall back to the InnerTube API to get basic channel info.
        if ex.message == "Deleted or invalid channel"
          raise ex
        end

        LOGGER.info("get_channel: RSS failed for #{id} (#{ex.message}), trying InnerTube API")
        about = Invidious::Channels::About.get_about_info(id)
        channel = InvidiousChannel.new({
          id:         id,
          author:     about.author,
          updated:    Time.utc,
          deleted:    false,
          subscribed: nil,
        })
        Invidious::Database::Channels.insert(channel, update_on_conflict: true)
      rescue ex : Exception
        if channel
          raise ex
        end

        LOGGER.warn("get_channel: fetch failed for #{id}, trying InnerTube API (#{ex.class})")
        about = Invidious::Channels::About.get_about_info(id)
        channel = InvidiousChannel.new({
          id:         id,
          author:     about.author,
          updated:    Time.utc,
          deleted:    false,
          subscribed: nil,
        })
        Invidious::Database::Channels.insert(channel, update_on_conflict: true)
      end
    end

    return channel.not_nil!
  end

  private def insert_channel_video(video : SearchVideo, *, is_short : Bool = false, with_premiere_timestamp : Bool = true)
    channel_video = ChannelVideo.new({
      id:                 video.id,
      title:              video.title,
      published:          video.published,
      updated:            Time.utc,
      ucid:               video.ucid,
      author:             video.author,
      length_seconds:     video.length_seconds,
      live_now:           video.badges.live_now?,
      premiere_timestamp: video.premiere_timestamp,
      views:              video.views,
      is_short:           is_short,
    })

    upsert_result = Invidious::Database::ChannelVideos.insert(channel_video, with_premiere_timestamp: with_premiere_timestamp)
    if upsert_result.inserted?
      VideoNotification.enqueue(channel_video)
    end
  end

  private def normalize_channel_video(video : SearchVideo, channel : AboutChannel) : SearchVideo
    if video.ucid.empty?
      video.ucid = channel.ucid
    end

    if video.author.empty?
      video.author = channel.author
    end

    return video
  end

  private def fetch_channel_shorts(channel, ucid : String)
    items, _ = IV::Channel::Tabs.get_shorts(channel)
    shorts = items.select(SearchVideo)
    # The tab extends beyond the RSS window. Even undated entries can identify
    # older uploads already stored with a reliable publication date.
    Invidious::Database::ChannelVideos.mark_shorts(ucid, shorts.map(&.id))
    shorts
  end

  private def fetch_innertube_videos(channel : AboutChannel, pull_all_videos : Bool)
    videos, continuation = IV::Channel::Tabs.get_videos(channel)

    videos
      .select(SearchVideo)
      .each do |video|
        video = normalize_channel_video(video, channel)
        insert_channel_video(video)
      end

    fetch_channel_shorts(channel, channel.ucid).each do |video|
      # Shorts without a trustworthy publication date pollute subscription ordering.
      next if video.published == Time.unix(0)

      video = normalize_channel_video(video, channel)
      insert_channel_video(video, is_short: true)
    end

    if pull_all_videos
      loop do
        break if continuation.nil?

        videos, continuation = IV::Channel::Tabs.get_videos(channel, continuation: continuation)
        count = 0

        videos
          .select(SearchVideo)
          .each do |video|
            # Red videos have no reliable publish date.
            next unless Time.utc - video.published > 1.minute

            video = normalize_channel_video(video, channel)
            insert_channel_video(video)
            count += 1
          end

        break if count < 25
        sleep 500.milliseconds
      end
    end
  end

  def fetch_channel(ucid, pull_all_videos : Bool, stats : FetchChannelStats? = nil)
    LOGGER.debug("fetch_channel: #{ucid}")
    LOGGER.trace("fetch_channel: #{ucid} : pull_all_videos = #{pull_all_videos}")

    namespaces = {
      "yt"      => "http://www.youtube.com/xml/schemas/2015",
      "media"   => "http://search.yahoo.com/mrss/",
      "default" => "http://www.w3.org/2005/Atom",
    }

    begin
      LOGGER.trace("fetch_channel: #{ucid} : Downloading RSS feed")
      response = YT_POOL.client &.get("/feeds/videos.xml?channel_id=#{ucid}")

      case response.status_code
      when 404
        raise InfoException.new("Deleted or invalid channel")
      when 200
        # OK
      else
        raise InfoException.new("Could not fetch channel (YouTube returned HTTP #{response.status_code})")
      end

      LOGGER.trace("fetch_channel: #{ucid} : Parsing RSS feed")
      rss = XML.parse(response.body)

      author = rss.xpath_node("//default:feed/default:title", namespaces)
      if !author
        raise InfoException.new("Deleted or invalid channel")
      end

      author = author.content

      # Auto-generated channels
      # https://support.google.com/youtube/answer/2579942
      if author.ends_with?(" - Topic") ||
         {"Popular on YouTube", "Music", "Sports", "Gaming"}.includes? author
        auto_generated = true
      end

      LOGGER.trace("fetch_channel: #{ucid} : author = #{author}, auto_generated = #{auto_generated}")

      channel = InvidiousChannel.new({
        id:         ucid,
        author:     author,
        updated:    Time.utc,
        deleted:    false,
        subscribed: nil,
      })

      LOGGER.trace("fetch_channel: #{ucid} : Downloading channel videos page")
      videos, continuation = IV::Channel::Tabs.get_videos(channel)

      LOGGER.trace("fetch_channel: #{ucid} : Downloading channel shorts page")
      shorts = fetch_channel_shorts(channel, ucid)
      videos_by_id = videos.select(SearchVideo).index_by(&.id)
      shorts_by_id = shorts.index_by(&.id)

      LOGGER.trace("fetch_channel: #{ucid} : Extracting videos from channel RSS feed")
      rss.xpath_nodes("//default:feed/default:entry", namespaces).each do |entry|
        video_id = entry.xpath_node("yt:videoId", namespaces).not_nil!.content
        title = entry.xpath_node("default:title", namespaces).not_nil!.content

        published = Time.parse_rfc3339(
          entry.xpath_node("default:published", namespaces).not_nil!.content
        )
        updated = Time.parse_rfc3339(
          entry.xpath_node("default:updated", namespaces).not_nil!.content
        )

        author = entry.xpath_node("default:author/default:name", namespaces).not_nil!.content
        ucid = entry.xpath_node("yt:channelId", namespaces).not_nil!.content

        views = entry
          .xpath_node("media:group/media:community/media:statistics", namespaces)
          .try &.["views"]?.try &.to_i64? || 0_i64

        channel_video = videos_by_id.delete(video_id)
        short = shorts_by_id[video_id]?
        # Undated Shorts lockups contain a placeholder duration of 60 seconds.
        # Never overwrite a real duration with it.
        channel_video ||= short if short && short.published != Time.unix(0)

        length_seconds = channel_video.try &.length_seconds
        length_seconds ||= 0

        live_now = channel_video.try &.badges.live_now?
        live_now ||= false

        premiere_timestamp = channel_video.try &.premiere_timestamp

        video = ChannelVideo.new({
          id:                 video_id,
          title:              title,
          published:          published,
          updated:            updated,
          ucid:               ucid,
          author:             author,
          length_seconds:     length_seconds,
          live_now:           live_now,
          premiere_timestamp: premiere_timestamp,
          views:              views,
          is_short:           !short.nil? || ChannelVideo.short_entry?(entry, video_id),
        })

        LOGGER.trace("fetch_channel: #{ucid} : video #{video_id} : Updating or inserting video")

        # We don't include the 'premiere_timestamp' here because channel pages don't include them,
        # meaning the above timestamp is always null
        upsert_result = Invidious::Database::ChannelVideos.insert(video)

        if upsert_result.inserted?
          LOGGER.trace("fetch_channel: #{ucid} : video #{video_id} : Inserted, updating subscriptions")
          VideoNotification.enqueue(video)
        else
          LOGGER.trace("fetch_channel: #{ucid} : video #{video_id} : Updated")
        end
      end

      if pull_all_videos
        # RSS has exact timestamps but may cover only part of the first page.
        videos_by_id.each_value do |video|
          insert_channel_video(video, with_premiere_timestamp: false) if Time.utc - video.published > 1.minute
        end

        while continuation
          videos, continuation = IV::Channel::Tabs.get_videos(channel, continuation: continuation)

          count = 0
          videos.select(SearchVideo).each do |video|
            count += 1
            video = ChannelVideo.new({
              id:                 video.id,
              title:              video.title,
              published:          video.published,
              updated:            Time.utc,
              ucid:               video.ucid,
              author:             video.author,
              length_seconds:     video.length_seconds,
              live_now:           video.badges.live_now?,
              premiere_timestamp: video.premiere_timestamp,
              views:              video.views,
              is_short:           false,
            })

            # We are notified of Red videos elsewhere (PubSub), which includes a correct published date,
            # so since they don't provide a published date here we can safely ignore them.
            if Time.utc - video.published > 1.minute
              upsert_result = Invidious::Database::ChannelVideos.insert(video)
              if upsert_result.inserted?
                VideoNotification.enqueue(video)
              end
            end
          end

          break if count < 25 || continuation.nil?
          sleep 500.milliseconds
        end
      end

      channel.updated = Time.utc
      return channel
    rescue ex : InfoException
      if ex.message == "Deleted or invalid channel"
        stats.try &.record_rss_feed_missing
        LOGGER.debug("fetch_channel: RSS feed missing for #{ucid}, falling back to InnerTube")
      else
        stats.try &.record_rss_request_failed
        LOGGER.debug("fetch_channel: RSS request failed for #{ucid} (#{ex.message}), falling back to InnerTube")
      end

      about = Invidious::Channels::About.get_about_info(ucid)
      channel = InvidiousChannel.new({
        id:         about.ucid,
        author:     about.author,
        updated:    Time.utc,
        deleted:    false,
        subscribed: nil,
      })

      fetch_innertube_videos(about, pull_all_videos)
      return channel
    end
  end
end
