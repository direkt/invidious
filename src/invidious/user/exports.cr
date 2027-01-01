struct Invidious::User
  module Export
    extend self

    struct NewPipe
      include JSON::Serializable

      # Hardcoded NewPipe values that are needed
      # so NewPipe can import the JSON.
      private APP_VERSION     = "0.29.0"
      private APP_VERSION_INT = 1014
      private YT_SERVICE_ID   =    0

      getter subscriptions : Array(Subscription)

      struct Subscription
        include JSON::Serializable

        getter service_id : Int32 = YT_SERVICE_ID
        getter url : String
        getter name : String

        def initialize(channel : InvidiousChannel)
          @url = "https://www.youtube.com/channel/" + channel.id
          @name = channel.author
        end
      end

      getter app_version : String = APP_VERSION
      getter app_version_int : Int32 = APP_VERSION_INT

      def initialize(channels : Array(InvidiousChannel))
        @subscriptions = channels.map { |channel| Subscription.new(channel) }
      end
    end

    def to_newpipe(subscriptions : Array(InvidiousChannel))
      NewPipe.new(subscriptions).to_json
    end

    struct Invidious
      include JSON::Serializable

      getter subscriptions : Array(String)
      getter watch_history : Array(String)
      getter recommendation_history : Array(WatchedVideo)
      getter recommendation_feedback : Array(Feedback)
      getter preferences : Preferences
      getter playlists : Array(Playlist)

      struct Playlist
        include JSON::Serializable

        getter title : String
        getter description : String
        getter privacy : String
        getter videos : Array(String)

        def initialize(playlist : InvidiousPlaylist)
          @title = playlist.title
          @description = ::Invidious::Helpers.html_to_content(playlist.description_html)
          @privacy = playlist.privacy.to_s
          @videos = ::Invidious::Database::PlaylistVideos.select_ids(
            playlist.id, playlist.index, limit: CONFIG.playlist_length_limit
          )
        end
      end

      struct WatchedVideo
        include JSON::Serializable

        @[JSON::Field(key: "videoId")]
        getter video_id : String
        getter title : String
        @[JSON::Field(key: "watchedAt")]
        getter watched_at : Int64
        @[JSON::Field(key: "watchedSeconds")]
        getter watched_seconds : Int32
        getter completion : Float64
        @[JSON::Field(emit_null: true)]
        getter locale : String?
        @[JSON::Field(emit_null: true)]
        getter region : String?

        def initialize(seed : ::Invidious::Database::RecommendationSeedRecord)
          @video_id = seed.video_id
          @title = seed.video_title
          @watched_at = seed.watched_at.to_unix
          @watched_seconds = seed.watched_seconds
          @completion = seed.completion
          @locale = seed.locale
          @region = seed.region
        end
      end

      struct Feedback
        include JSON::Serializable

        getter action : String
        @[JSON::Field(key: "targetType")]
        getter target_type : String
        @[JSON::Field(key: "targetId")]
        getter target_id : String
        @[JSON::Field(key: "updatedAt")]
        getter updated_at : Int64

        def initialize(entry : ::Invidious::Database::RecommendationFeedbackRecord)
          @action = entry.action
          @target_type = entry.target_type
          @target_id = entry.target_id
          @updated_at = entry.updated.to_unix
        end
      end

      def initialize(user : User)
        @subscriptions = user.subscriptions
        @watch_history = user.watched
        @recommendation_history = ::Invidious::Database::RecommendationSeeds
          .select_recent(user.email, ::Invidious::Database::RecommendationSeeds::MAX_SEEDS, include_ignored: true)
          .map { |seed| WatchedVideo.new(seed) }
        @recommendation_feedback = ::Invidious::Database::RecommendationFeedback.select(user.email)
          .map { |entry| Feedback.new(entry) }
        @preferences = user.preferences
        @playlists = ::Invidious::Database::Playlists.select_like_iv(user.email)
          .map { |playlist| Playlist.new(playlist) }
      end
    end

    def to_invidious(user : User)
      Invidious.new(user).to_json
    end

    def to_freetube_opml(subscriptions : Array(InvidiousChannel))
      export = XML.build do |xml|
        xml.element("opml", version: "1.1") do
          xml.element("body") do
            title = "Invidious Subscriptions"

            xml.element("outline", text: title, title: title) do
              subscriptions.each do |channel|
                xml_url = "https://www.youtube.com/feeds/videos.xml?channel_id=#{channel.id}"

                xml.element("outline", text: channel.author, title: channel.author,
                  "type": "rss", xmlUrl: xml_url)
              end
            end
          end
        end
      end

      export.gsub(%(<?xml version="1.0"?>\n), "")
    end
  end # module
end
