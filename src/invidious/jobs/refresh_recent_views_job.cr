class Invidious::Jobs::RefreshRecentViewsJob < Invidious::Jobs::BaseJob
  private getter db : DB::Database
  private getter interval : Time::Span
  private getter batch_size : Int32
  private getter lookback_hours : Int32

  def initialize(@db, @interval : Time::Span = 15.minutes,
                 @batch_size : Int32 = 50, @lookback_hours : Int32 = 48)
  end

  def begin
    loop do
      begin
        run_once
      rescue ex
        LOGGER.error("RefreshRecentViewsJob: #{ex.class}: #{ex.message}")
      end

      sleep interval
      Fiber.yield
    end
  end

  private def run_once
    ids = PG_DB.query_all(
      <<-SQL,
        SELECT id FROM channel_videos
        WHERE published > now() - ($1 || ' hours')::interval
          AND live_now = false
          AND (premiere_timestamp IS NULL OR premiere_timestamp <= now())
          AND COALESCE(views, 0) = 0
        ORDER BY published DESC
        LIMIT $2
        SQL
      lookback_hours.to_s, batch_size, as: String
    )

    if ids.empty?
      LOGGER.trace("RefreshRecentViewsJob: no candidates")
      return
    end

    LOGGER.debug("RefreshRecentViewsJob: topping up views for #{ids.size} video(s)")

    updated = 0
    ids.each do |id|
      begin
        video = get_video(id, refresh: true)
        next if video.views.nil? || video.views == 0

        PG_DB.exec(
          "UPDATE channel_videos SET views = $1 WHERE id = $2 AND COALESCE(views, 0) < $1",
          video.views, id
        )
        updated += 1
      rescue ex
        LOGGER.trace("RefreshRecentViewsJob: #{id}: #{ex.class}: #{ex.message}")
      end
    end

    LOGGER.debug("RefreshRecentViewsJob: updated #{updated}/#{ids.size}")
  end
end
