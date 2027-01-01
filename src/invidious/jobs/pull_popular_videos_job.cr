class Invidious::Jobs::PullPopularVideosJob < Invidious::Jobs::BaseJob
  POPULAR_VIDEOS = Atomic.new([] of ChannelVideo)

  def begin
    loop do
      # Admin preferences can change while the process is running.
      unless CONFIG.popular_enabled
        sleep 5.seconds
        next
      end

      videos = Invidious::Database::ChannelVideos.select_popular_videos
        .reject { |video| short_form_video?(video) }
        .sort_by!(&.published)
        .reverse!

      POPULAR_VIDEOS.set(videos)

      sleep 1.minute
      Fiber.yield
    end
  end
end
