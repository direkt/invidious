class Invidious::Jobs::RefreshChannelsJob < Invidious::Jobs::BaseJob
  def begin
    max_fibers = CONFIG.channel_threads
    active_fibers = 0
    active_channel = ::Channel(Bool).new

    loop do
      refresh_stats = FetchChannelStats.new
      queued_channels = Atomic(Int32).new(0)
      completed_channels = Atomic(Int32).new(0)
      hard_failures = Atomic(Int32).new(0)
      deleted_channels = Atomic(Int32).new(0)

      LOGGER.debug("RefreshChannelsJob: Refreshing all channels")
      begin
        elapsed = Time.measure do
          PG_DB.query("SELECT id FROM channels ORDER BY updated") do |rs|
            rs.each do
              id = rs.read(String)

              if active_fibers >= max_fibers
                LOGGER.trace("RefreshChannelsJob: Fiber limit reached, waiting...")
                active_channel.receive
                LOGGER.trace("RefreshChannelsJob: Fiber limit ok, continuing")
                active_fibers -= 1
              end

              LOGGER.debug("RefreshChannelsJob: #{id} : Spawning fiber")
              queued_channels.add(1)
              active_fibers += 1
              spawn do
                begin
                  LOGGER.trace("RefreshChannelsJob: #{id} fiber : Fetching channel")
                  channel = Invidious::Channels::Channels.fetch_channel(id, pull_all_videos: CONFIG.full_refresh, stats: refresh_stats)

                  LOGGER.trace("RefreshChannelsJob: #{id} fiber : Updating DB")
                  Invidious::Database::Channels.update_author(id, channel.author)
                rescue ex
                  LOGGER.error("RefreshChannelsJob: #{id} : #{ex.class}: #{ex.message}")
                  if ex.message == "Deleted or invalid channel"
                    deleted_channels.add(1)
                    Invidious::Database::Channels.update_mark_deleted(id)
                  else
                    hard_failures.add(1)
                  end
                ensure
                  completed_channels.add(1)
                  LOGGER.debug("RefreshChannelsJob: #{id} fiber : Done")
                  active_channel.send(true)
                end
              end
            end
          end
        end

        in_flight = queued_channels.get - completed_channels.get
        LOGGER.info(
          "RefreshChannelsJob: cycle summary " \
          "queued=#{queued_channels.get} completed=#{completed_channels.get} " \
          "in_flight=#{in_flight} " \
          "rss_missing_fallbacks=#{refresh_stats.rss_feed_missing.get} " \
          "rss_request_fallbacks=#{refresh_stats.rss_request_failed.get} " \
          "deleted=#{deleted_channels.get} " \
          "hard_failures=#{hard_failures.get} " \
          "elapsed=#{elapsed.total_seconds.round(1)}s"
        )

        LOGGER.debug("RefreshChannelsJob: Done, sleeping for #{CONFIG.channel_refresh_interval}")
      rescue ex
        LOGGER.error("RefreshChannelsJob: scan failed: #{ex.message}")
      end
      sleep CONFIG.channel_refresh_interval
      Fiber.yield
    end
  end
end
