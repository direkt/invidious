struct Invidious::User
  module Export
    extend self

    def to_invidious(user : User)
      playlists = Invidious::Database::Playlists.select_like_iv(user.email)
      recommendation_history = Invidious::Database::RecommendationSeeds.select_recent(user.email, Invidious::Database::RecommendationSeeds::MAX_SEEDS)
      recommendation_feedback = Invidious::Database::RecommendationFeedback.select(user.email)

      return JSON.build do |json|
        json.object do
          json.field "subscriptions", user.subscriptions
          json.field "watch_history", user.watched
          json.field "recommendation_history" do
            json.array do
              recommendation_history.each do |seed|
                json.object do
                  json.field "videoId", seed.video_id
                  json.field "title", seed.video_title
                  json.field "watchedAt", seed.watched_at.to_unix
                  json.field "watchedSeconds", seed.watched_seconds
                  json.field "completion", seed.completion
                  json.field "locale", seed.locale
                  json.field "region", seed.region
                end
              end
            end
          end
          json.field "recommendation_feedback" do
            json.array do
              recommendation_feedback.each do |entry|
                json.object do
                  json.field "action", entry.action
                  json.field "targetType", entry.target_type
                  json.field "targetId", entry.target_id
                end
              end
            end
          end
          json.field "preferences", user.preferences
          json.field "playlists" do
            json.array do
              playlists.each do |playlist|
                json.object do
                  json.field "title", playlist.title
                  json.field "description", Invidious::Helpers.html_to_content(playlist.description_html)
                  json.field "privacy", playlist.privacy.to_s
                  json.field "videos" do
                    json.array do
                      Invidious::Database::PlaylistVideos.select_ids(playlist.id, playlist.index, limit: CONFIG.playlist_length_limit).each do |video_id|
                        json.string video_id
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end # module
end
