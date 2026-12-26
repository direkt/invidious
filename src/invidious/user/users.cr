require "crypto/bcrypt/password"

module Invidious::User::Users
  extend self

  SUBSCRIPTION_ORDER_SQL          = "published DESC, id DESC"
  SUBSCRIPTION_DISTINCT_ORDER_SQL = "ucid, published DESC, id DESC"

  # Materialized views may not be defined using bound parameters (`$1` as used elsewhere)
  MATERIALIZED_VIEW_SQL = ->(email : String) { "SELECT #{ChannelVideo::SQL_COLUMNS} FROM channel_videos cv WHERE EXISTS (SELECT subscriptions FROM users u WHERE cv.ucid = ANY (u.subscriptions) AND u.email = E'#{email.gsub({'\'' => "\\'", '\\' => "\\\\"})}') ORDER BY #{SUBSCRIPTION_ORDER_SQL}" }

  private def sort_channel_videos_by_published_desc!(videos : Array(ChannelVideo))
    videos.sort_by! { |video| {video.published, video.id} }
    videos.reverse!
  end

  private def sort_channel_videos_by_published_asc!(videos : Array(ChannelVideo))
    videos.sort_by! { |video| {video.published, video.id} }
  end

  private def subscription_view_with_length_sql(view_name : String)
    <<-SQL
      (
        SELECT
          cv.id,
          cv.title,
          cv.published,
          cv.updated,
          cv.ucid,
          cv.author,
          CASE
            WHEN cv2.length_seconds > 0 THEN cv2.length_seconds
            WHEN cv.length_seconds > 0 THEN cv.length_seconds
            ELSE COALESCE((v.info::jsonb ->> 'lengthSeconds')::int, 0)
          END AS length_seconds,
          cv.live_now,
          cv.premiere_timestamp,
          cv.views,
          COALESCE(cv2.is_short, false) AS is_short
        FROM #{view_name} cv
        LEFT JOIN channel_videos cv2
          ON cv2.id = cv.id
        LEFT JOIN videos v
          ON v.id = cv.id
      ) AS cv
      SQL
  end

  private def channel_videos_with_length_sql
    <<-SQL
      (
        SELECT
          cv.id,
          cv.title,
          cv.published,
          cv.updated,
          cv.ucid,
          cv.author,
          CASE
            WHEN cv.length_seconds > 0 THEN cv.length_seconds
            ELSE COALESCE((v.info::jsonb ->> 'lengthSeconds')::int, 0)
          END AS length_seconds,
          cv.live_now,
          cv.premiere_timestamp,
          cv.views,
          cv.is_short
        FROM channel_videos cv
        LEFT JOIN videos v
          ON v.id = cv.id
      ) AS cv
      SQL
  end

  # Bind the user's threshold as $1. Filter the source before pagination or
  # DISTINCT ON so a Short never displaces an eligible video from its channel.
  def subscription_videos_sql(user : Invidious::User? = nil)
    source = user ? subscription_view_with_length_sql("subscriptions_#{sha256(user.email)}") : channel_videos_with_length_sql
    <<-SQL
      (
        SELECT * FROM #{source}
        WHERE $1::int <= 0 OR (NOT is_short AND (length_seconds = 0 OR length_seconds > $1))
      ) AS subscription_videos
      SQL
  end

  def create_user(sid, email, password)
    password = Crypto::Bcrypt::Password.create(password, cost: 10)
    token = Base64.urlsafe_encode(Random::Secure.random_bytes(32))

    user = Invidious::User.new({
      updated:           Time.utc,
      notifications:     [] of String,
      subscriptions:     [] of String,
      email:             email,
      preferences:       Preferences.new(CONFIG.default_user_preferences.to_tuple),
      password:          password.to_s,
      token:             token,
      watched:           [] of String,
      feed_needs_update: true,
    })

    return user, sid
  end

  def get_for_you_feed(user, max_results = 40, page = 1, expose_debug = false, force_refresh = false, feed_mode = "balanced", generation : String? = nil)
    Invidious::Recommendations.get_feed(user, max_results, page, expose_debug, force_refresh, feed_mode, generation)
  end

  # Anchor pagination to the last upload so marking a video watched
  # between requests never shifts an unseen video past the next page.
  def get_must_watch_feed(user : Invidious::User, channels : Array(String), limit : Int32, show_all : Bool, cursor : String?)
    active = channels & user.subscriptions
    return [] of ChannelVideo if active.empty?

    PG_DB.query_all(
      <<-SQL,
        SELECT * FROM #{subscription_videos_sql}
        WHERE ucid = ANY($2)
          AND NOT is_short
          AND id <> ALL($3)
          AND ($4::text IS NULL OR (published, id) < (
            SELECT published, id FROM channel_videos WHERE id = $4
          ))
        ORDER BY #{SUBSCRIPTION_ORDER_SQL}
        LIMIT $5
        SQL
      user.preferences.shorts_threshold, active, show_all ? [] of String : user.watched, cursor, limit, as: ChannelVideo
    )
  end

  def get_live_subscription_feed(user : Invidious::User) : Array(ChannelVideo)
    return [] of ChannelVideo if user.subscriptions.empty?

    PG_DB.query_all(
      <<-SQL,
        SELECT #{ChannelVideo::SQL_COLUMNS} FROM channel_videos
        WHERE ucid = ANY($1) AND live_now = true
        ORDER BY published DESC, id DESC
        SQL
      user.subscriptions, as: ChannelVideo
    )
  rescue ex
    LOGGER.error("get_live_subscription_feed: #{ex.message}")
    [] of ChannelVideo
  end

  def get_trending_subscription_feed(user : Invidious::User, max_results : Int32 = 40) : Array(ChannelVideo)
    return [] of ChannelVideo if user.subscriptions.empty?

    # Recent uploads (last 7 days), ranked by views-per-hour since publication.
    # Zero-view rows (not yet backfilled by the refresh jobs) rank last but
    # are not excluded — RefreshRecentViewsJob fills them in over time.
    PG_DB.query_all(
      <<-SQL,
        SELECT * FROM #{subscription_videos_sql}
        WHERE ucid = ANY($2)
          AND published > now() - interval '7 days'
          AND live_now = false
          AND (premiere_timestamp IS NULL OR premiere_timestamp <= now())
        ORDER BY (COALESCE(views, 0)::float8 / GREATEST(EXTRACT(EPOCH FROM (now() - published)) / 3600.0, 1.0)) DESC,
                 published DESC
        LIMIT $3
        SQL
      user.preferences.shorts_threshold, user.subscriptions, max_results, as: ChannelVideo
    )
  rescue ex
    LOGGER.error("get_trending_subscription_feed: #{ex.message}")
    [] of ChannelVideo
  end

  def get_grouped_subscription_feed(user : Invidious::User, ucids : Array(String), max_results = 40, page = 1)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    offset = pagination_offset(page, limit)

    return [] of ChannelVideo, [] of ChannelVideo, 0 if ucids.empty?

    notification_ids = Invidious::Database::Users.select_notifications(user)
    read_subscription_feed(user, subscription_videos_sql, ucids, limit, offset, notification_ids)
  rescue ex
    LOGGER.error("get_grouped_subscription_feed: #{ex.message}")
    return [] of ChannelVideo, [] of ChannelVideo, 0
  end

  private def apply_subscription_sort!(videos : Array(ChannelVideo), sort : String)
    case sort
    when "published"
      sort_channel_videos_by_published_desc!(videos)
    when "published - reverse"
      sort_channel_videos_by_published_asc!(videos)
    when "alphabetically"
      videos.sort_by!(&.title)
    when "alphabetically - reverse"
      videos.sort_by!(&.title).reverse!
    when "channel name"
      videos.sort_by!(&.author)
    when "channel name - reverse"
      videos.sort_by!(&.author).reverse!
    else
      sort_channel_videos_by_published_desc!(videos)
    end
  end

  def get_subscription_feed(user, max_results = 40, page = 1)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    offset = pagination_offset(page, limit)
    return [] of ChannelVideo, [] of ChannelVideo, 0 if user.subscriptions.empty?

    notification_ids = Invidious::Database::Users.select_notifications(user)
    begin
      feed = read_subscription_feed(user, subscription_videos_sql(user), user.subscriptions, limit, offset, notification_ids)
      # A page containing only notifications is still a complete result.
      return feed unless feed[2].zero?
    rescue ex
      LOGGER.error("get_subscription_feed: failed to read subscription view for #{user.email}: #{ex.message}")
    end

    # Use current channel data if the materialized view is missing or stale.
    read_subscription_feed(user, subscription_videos_sql, user.subscriptions, limit, offset, notification_ids)
  rescue ex
    LOGGER.error("get_subscription_feed: #{ex.message}")
    return [] of ChannelVideo, [] of ChannelVideo, 0
  end

  private def read_subscription_feed(user, source, ucids, limit, offset, notification_ids)
    prefs = user.preferences
    if prefs.notifications_only
      notifications = PG_DB.query_all(
        "SELECT * FROM #{source} WHERE ucid = ANY($2) AND id = ANY($3) ORDER BY #{SUBSCRIPTION_ORDER_SQL}",
        prefs.shorts_threshold, ucids, notification_ids, as: ChannelVideo
      )
      apply_subscription_sort!(notifications, prefs.sort)
      notifications = notifications[offset, limit]? || [] of ChannelVideo
      return [] of ChannelVideo, notifications, notifications.size
    end

    watched = prefs.unseen_only ? user.watched : [] of String
    if prefs.latest_only
      videos = PG_DB.query_all(
        <<-SQL,
          SELECT DISTINCT ON (ucid) * FROM #{source}
          WHERE ucid = ANY($2) AND NOT id = ANY($3::text[])
          ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}
          SQL
        prefs.shorts_threshold, ucids, watched, as: ChannelVideo
      )
    else
      videos = PG_DB.query_all(
        <<-SQL,
          SELECT * FROM #{source}
          WHERE ucid = ANY($2) AND NOT id = ANY($3::text[])
          ORDER BY #{SUBSCRIPTION_ORDER_SQL}
          LIMIT $4 OFFSET $5
          SQL
        prefs.shorts_threshold, ucids, watched, limit, offset, as: ChannelVideo
      )
    end

    apply_subscription_sort!(videos, prefs.sort)
    if prefs.latest_only
      videos = videos[offset, limit]? || [] of ChannelVideo
    end
    page_size = videos.size
    notifications = videos.select { |video| notification_ids.includes?(video.id) }
    return videos - notifications, notifications, page_size
  end
end
