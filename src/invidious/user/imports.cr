require "csv"

struct Invidious::User
  module Import
    extend self

    private def save_subscriptions(user : User, channels : Array(String))
      additions = channels.uniq! - user.subscriptions
      Invidious::Database::Users.import_subscriptions(user, get_batch_channels(additions))
    end

    # Parse a youtube CSV subscription file
    def parse_subscription_export_csv(csv_content : String)
      rows = CSV.new(csv_content.strip('\n'), headers: true)
      subscriptions = Array(String).new

      # Counter to limit the amount of imports.
      # This is intended to prevent DoS.
      row_counter = 0

      rows.each do |row|
        row_counter += 1
        break if row_counter > 1_200

        # Channel ID is the first column in the csv export we can't use the header
        # name, because the header name is localized depending on the
        # language the user has set on their account
        channel_id = row[0].strip

        next if channel_id.empty?
        subscriptions << channel_id
      end

      return subscriptions
    end

    private def check_playlist_length(size : Int)
      if size > CONFIG.playlist_length_limit
        raise InfoException.new("Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
      end
    end

    # Parse a CSV Google Takeout - Youtube Playlist file
    def parse_playlist_export_csv(user : User, playlist_name : String, raw_input : String)
      _, raw_body = raw_input.split("\n", limit: 2, remove_empty: true)
      ids = [] of String
      CSV.new(raw_body.strip('\n'), headers: false).each do |row|
        next if row[0] == "Video Id"
        ids << row[0]
        check_playlist_length(ids.size)
      end

      title = playlist_name

      description = "This is the default description of an imported playlist. Feel Free to change it as you see fit."
      privacy = PlaylistPrivacy::Private

      videos = ids.compact_map do |id|
        import_entry(id, refresh: true)
      end
      PG_DB.transaction { |tx| save_playlist(tx, user, title, description, privacy, videos) }.not_nil!
    end

    # Stage only playlist fields, not the full video responses, before writing.
    private def import_entry(id, refresh)
      video = get_video(id, refresh) rescue nil
      return if video.nil? || video.error_only?
      Invidious::Playlists::Playlists.playlist_entry("", video)
    end

    private def save_playlist(tx, user, title, description, privacy, videos)
      playlist = Invidious::Playlists::Playlists.create_playlist(title, privacy, user, tx.connection)
      Invidious::Database::Playlists.update_description(playlist.id, description, tx.connection)
      videos.each do |entry|
        entry.plid = playlist.id
        Invidious::Database::PlaylistVideos.insert(entry, tx)
      end
      playlist
    end

    # -------------------
    #  Invidious
    # -------------------

    # Import from another invidious account
    def from_invidious(user : User, body : String)
      data = JSON.parse(body)

      # Resolve external data before taking database locks.
      channels = data["subscriptions"]?.try { |list| get_batch_channels(list.as_a.map(&.as_s).uniq! - user.subscriptions) }

      if data["watch_history"]?
        watched = user.watched + data["watch_history"].as_a.map do |video_id|
          video_id = video_id.as_s
          # Sanity check for the imported video IDs
          raise InvalidVideoID.new(video_id) unless validate_video_id(video_id)
          video_id
        end
        watched.reverse!.uniq!.reverse!
      end

      if recommendation_history = data["recommendation_history"]?.try &.as_a?
        seeds = recommendation_history.compact_map do |item|
          video_id = item["videoId"]?.try &.as_s?
          title = item["title"]?.try &.as_s? || ""
          watched_at = item["watchedAt"]?.try(&.as_i64?) || Time.utc.to_unix
          locale = item["locale"]?.try &.as_s?
          region = item["region"]?.try &.as_s?

          next if video_id.nil?

          Invidious::Recommendations::Seed.new(
            video_id: video_id,
            video_title: title,
            watched_at_unix: watched_at,
            watched_seconds: item["watchedSeconds"]?.try(&.as_i?) || 0,
            completion: item["completion"]?.try { |v| v.as_f? || v.as_i?.try(&.to_f) } || 0.0,
            locale: locale,
            region: region,
          )
        end
      end

      if recommendation_feedback = data["recommendation_feedback"]?.try &.as_a?
        feedback = recommendation_feedback.compact_map do |item|
          action = item["action"]?.try &.as_s?
          target_type = item["targetType"]?.try &.as_s?
          target_id = item["targetId"]?.try &.as_s?

          next if action.nil? || target_type.nil? || target_id.nil?

          case target_type
          when "channel"
            next unless {"boost", "demote", "block"}.includes?(action) && Invidious::Recommendations.valid_channel_id?(target_id)
          when "video"
            next unless {"hide", "less", "ignore"}.includes?(action) && validate_video_id(target_id)
          else
            next
          end

          now = Time.utc.to_unix
          updated = item["updatedAt"]?.try(&.as_i64?) || now
          Invidious::Recommendations::Feedback.new(
            action: action,
            target_type: target_type,
            target_id: target_id,
            updated: Time.unix(updated.clamp(0_i64, now)),
          )
        end
        # Last valid choice wins per channel. Video preferences are independent.
        feedback.reverse!.uniq! { |entry| {entry.target_type, entry.target_id, entry.target_type == "channel" ? "" : entry.action} }
      end

      preferences = data["preferences"]?.try { |value| Preferences.from_json(value.to_json) }
      playlists = data["playlists"]?.try &.as_a?.try &.compact_map do |item|
        title = item["title"]?.try &.as_s?.try &.delete("<>")
        description = item["description"]?.try &.as_s?.try &.delete("\r")
        privacy = item["privacy"]?.try &.as_s?.try { |raw_pl_privacy_state| PlaylistPrivacy.parse? raw_pl_privacy_state }

        next if !title
        next if !description
        next if !privacy

        videos = item["videos"]?.try &.as_a?
        check_playlist_length(videos.size) if videos
        resolved = (videos || [] of JSON::Any).compact_map do |entry|
          next unless id = entry.as_s?
          import_entry(id, refresh: false)
        end
        {title, description, privacy, resolved}
      end

      staged = user.dup
      staged.watched = watched if watched
      staged.preferences = preferences if preferences
      PG_DB.transaction do |tx|
        conn = tx.connection
        Invidious::Database::Users.import_subscriptions(staged, channels, conn) if channels
        Invidious::Database::Users.update_watch_history(staged, conn) if watched
        Invidious::Database::RecommendationSeeds.replace(user.email, seeds, tx) if seeds
        Invidious::Database::RecommendationFeedback.replace(user.email, feedback, tx) if feedback
        Invidious::Database::RecommendationCaches.delete(user.email, conn) if seeds || feedback
        Invidious::Database::Users.update_preferences(staged, conn) if preferences
        playlists.try &.each { |entry| save_playlist(tx, user, *entry) }
      end
      user.watched = staged.watched
      user.preferences = staged.preferences
    end

    # -------------------
    #  Youtube
    # -------------------

    private def opml?(mimetype : String, extension : String)
      opml_mimetypes = [
        "application/xml",
        "text/xml",
        "text/x-opml",
        "text/x-opml+xml",
      ]

      opml_extensions = ["xml", "opml"]

      return opml_mimetypes.any?(&.== mimetype) || opml_extensions.any?(&.== extension)
    end

    # Import subscribed channels from Youtube
    # Returns success status
    def from_youtube(user : User, body : String, filename : String, type : String) : Bool
      extension = filename.split(".").last

      if opml?(type, extension)
        subscriptions = XML.parse(body)
        channels = subscriptions.xpath_nodes(%q(//outline[@type="rss"])).map do |channel|
          channel["xmlUrl"].match!(/UC[a-zA-Z0-9_-]{22}/)[0]
        end
      elsif extension == "json" || type == "application/json"
        subscriptions = JSON.parse(body)
        channels = subscriptions.as_a.compact_map do |entry|
          entry["snippet"]["resourceId"]["channelId"].as_s
        end
      elsif extension == "csv" || type == "text/csv"
        channels = parse_subscription_export_csv(body)
      else
        return false
      end

      save_subscriptions(user, channels)
      return true
    end

    def from_youtube_pl(user : User, body : String, filename : String, type : String) : Bool
      filename_array = filename.split(".")
      playlist_name = filename_array.first
      extension = filename_array.last

      if extension == "csv" || type == "text/csv"
        parse_playlist_export_csv(user, playlist_name, body)
        return true
      else
        return false
      end
    end

    def from_youtube_wh(user : User, body : String, filename : String, type : String) : Bool
      extension = filename.split(".").last

      if extension == "json" || type == "application/json"
        data = JSON.parse(body)
        watched = data.as_a.compact_map do |item|
          next unless url = item["titleUrl"]?
          next unless match = url.as_s.match(/\?v=(?<video_id>[a-zA-Z0-9_-]+)$/)
          match["video_id"]
        end
        watched.reverse! # YouTube have newest first
        user.watched += watched
        user.watched.uniq!
        Invidious::Database::Users.update_watch_history(user)
        return true
      else
        return false
      end
    end

    # -------------------
    #  Freetube
    # -------------------

    def from_freetube(user : User, body : String)
      # Legacy import?
      matches = body.scan(/"channelId":"(?<channel_id>[a-zA-Z0-9_-]{24})"/)
      subs = matches.map(&.["channel_id"])

      if subs.empty?
        profiles = body.split('\n', remove_empty: true)
        profiles.each do |profile|
          if data = JSON.parse(profile)["subscriptions"]?
            subs += data.as_a.map(&.["id"].as_s)
          end
        end
      end

      save_subscriptions(user, subs)
    end

    # -------------------
    #  Newpipe
    # -------------------

    def from_newpipe_subs(user : User, body : String)
      data = JSON.parse(body)

      channels = data["subscriptions"].as_a.compact_map do |channel|
        if match = channel["url"].as_s.match(/\/channel\/(?<channel>UC[a-zA-Z0-9_-]{22})/)
          next match["channel"]
        elsif match = channel["url"].as_s.match(/\/user\/(?<user>.+)/)
          resolved_url = YoutubeAPI.resolve_url("https://www.youtube.com/user/#{match["user"]}")
          ucid = resolved_url.dig?("endpoint", "browseEndpoint", "browseId")
          next ucid.as_s if ucid
        end

        nil
      end

      save_subscriptions(user, channels)
    end

    def from_newpipe(user : User, body : String) : Bool
      Compress::Zip::File.open(IO::Memory.new(body), true) do |file|
        entry = file.entries.find { |file_entry| file_entry.filename == "newpipe.db" }
        return false if entry.nil?
        entry.open do |file_io|
          # Ensure max size of 4MB
          io_sized = IO::Sized.new(file_io, 0x400000)

          begin
            temp = File.tempfile(".db") do |tempfile|
              begin
                File.write(tempfile.path, io_sized.gets_to_end)
              rescue
                return false
              end

              DB.open("sqlite3://" + tempfile.path) do |db|
                staged = user.dup
                staged.watched = user.watched + db.query_all("SELECT url FROM streams", as: String)
                  .map(&.lchop("https://www.youtube.com/watch?v="))

                staged.watched.uniq!

                channels = db.query_all("SELECT url FROM subscriptions", as: String)
                  .map(&.lchop("https://www.youtube.com/channel/"))

                additions = get_batch_channels(channels.uniq - user.subscriptions)
                PG_DB.transaction do |tx|
                  Invidious::Database::Users.update_watch_history(staged, tx.connection)
                  Invidious::Database::Users.import_subscriptions(staged, additions, tx.connection)
                end
                user.watched = staged.watched
              end
            end
          ensure
            temp.delete if !temp.nil?
          end
        end
      end

      return true
    end
  end # module
end
