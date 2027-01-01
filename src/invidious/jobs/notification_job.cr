struct VideoNotification
  getter video_id : String
  getter channel_id : String
  getter published : Time

  def_hash @channel_id, @video_id

  def ==(other)
    video_id == other.video_id
  end

  def self.enqueue(video : ChannelVideo)
    return unless CONFIG.jobs.notification.enable

    NOTIFICATION_CHANNEL.send(new(video.id, video.ucid, video.published))
  end

  def initialize(@video_id, @channel_id, @published)
  end

  def clone : VideoNotification
    VideoNotification.new(video_id.clone, channel_id.clone, published.clone)
  end
end

class Invidious::Jobs::NotificationJob < Invidious::Jobs::BaseJob
  private getter notification_channel : ::Channel(VideoNotification)
  private getter connection_channel : ::Channel({Bool, ::Channel(PQ::Notification)})
  private getter pg_url : URI

  def initialize(@notification_channel, @connection_channel, @pg_url)
  end

  def begin
    connections = [] of ::Channel(PQ::Notification)

    PG.connect_listen(pg_url, "notifications") do |event|
      # Never block PostgreSQL delivery on one slow response. Closing its
      # bounded queue lets the stream drain and the client reconnect.
      connections.reject! do |queue|
        select
        when queue.send(event)
          false
        else
          queue.close
          true
        end
      rescue ::Channel::ClosedError
        true
      end
    end

    # hash of channels to their videos (id+published) that need notifying
    to_notify = Hash(String, Set(VideoNotification)).new(
      ->(hash : Hash(String, Set(VideoNotification)), key : String) {
        hash[key] = Set(VideoNotification).new
      }
    )
    notify_mutex = Mutex.new

    # fiber to locally cache all incoming notifications (from pubsub webhooks and refresh channels job)
    spawn do
      loop do
        notification = notification_channel.receive
        notify_mutex.synchronize do
          to_notify[notification.channel_id] << notification
        end
      end
    end
    # fiber to regularly persist all cached notifications
    spawn do
      loop do
        begin
          LOGGER.debug("NotificationJob: waking up")
          cloned = {} of String => Set(VideoNotification)
          notify_mutex.synchronize do
            cloned = to_notify.clone
            to_notify.clear
          end

          cloned.each do |channel_id, notifications|
            LOGGER.info("NotificationJob: updating channel #{channel_id} with #{notifications.size} notifications")
            begin
              deliver(channel_id, notifications)
            rescue ex
              # Keep arrivals from this cycle and retry only the failed channel.
              notify_mutex.synchronize { to_notify[channel_id].concat(notifications) }
              LOGGER.error("NotificationJob: retrying #{channel_id} next cycle: #{ex.message}")
            end
          end

          LOGGER.trace("NotificationJob: Done, sleeping")
        rescue ex
          LOGGER.error("NotificationJob: #{ex.message}")
        end
        sleep 1.minute
        Fiber.yield
      end
    end

    loop do
      action, connection = connection_channel.receive

      case action
      when true
        connections << connection
      when false
        connections.delete(connection)
      end
    end
  end

  private def deliver(channel_id, notifications)
    unless CONFIG.enable_user_notifications
      Invidious::Database::Users.feed_needs_update(channel_id)
      return
    end

    # PostgreSQL publishes NOTIFY on commit. Roll back the inbox append too
    # if any broadcast fails, so the retry cannot append it a second time.
    PG_DB.transaction do |tx|
      conn = tx.connection
      Invidious::Database::Users.add_multiple_notifications(channel_id, notifications.map(&.video_id), conn)
      notifications.each do |n|
        payload = {
          "topic"     => n.channel_id,
          "videoId"   => n.video_id,
          "published" => n.published.to_unix,
        }.to_json
        conn.exec("SELECT pg_notify('notifications', $1)", payload)
      end
    end
  end
end
