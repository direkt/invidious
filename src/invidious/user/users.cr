require "crypto/bcrypt/password"

module Invidious::User::Users
  extend self

  SUBSCRIPTION_ORDER_SQL          = "published DESC, id DESC"
  SUBSCRIPTION_DISTINCT_ORDER_SQL = "ucid, published DESC, id DESC"

  # Materialized views may not be defined using bound parameters (`$1` as used elsewhere)
  MATERIALIZED_VIEW_SQL = ->(email : String) { "SELECT cv.* FROM channel_videos cv WHERE EXISTS (SELECT subscriptions FROM users u WHERE cv.ucid = ANY (u.subscriptions) AND u.email = E'#{email.gsub({'\'' => "\\'", '\\' => "\\\\"})}') ORDER BY #{SUBSCRIPTION_ORDER_SQL}" }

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
          cv.views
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
          cv.views
        FROM channel_videos cv
        LEFT JOIN videos v
          ON v.id = cv.id
      ) AS cv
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

  def get_live_subscription_feed(user : Invidious::User) : Array(ChannelVideo)
    return [] of ChannelVideo if user.subscriptions.empty?

    PG_DB.query_all(
      <<-SQL,
        SELECT * FROM channel_videos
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
        SELECT * FROM channel_videos
        WHERE ucid = ANY($1)
          AND published > now() - interval '7 days'
          AND live_now = false
          AND (premiere_timestamp IS NULL OR premiere_timestamp <= now())
        ORDER BY (COALESCE(views, 0)::float8 / GREATEST(EXTRACT(EPOCH FROM (now() - published)) / 3600.0, 1.0)) DESC,
                 published DESC
        LIMIT $2
        SQL
      user.subscriptions, max_results, as: ChannelVideo
    )
  rescue ex
    LOGGER.error("get_trending_subscription_feed: #{ex.message}")
    [] of ChannelVideo
  end

  def get_grouped_subscription_feed(user : Invidious::User, ucids : Array(String), max_results = 40, page = 1)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    offset = pagination_offset(page, limit)
    shorts_threshold = user.preferences.shorts_threshold

    return [] of ChannelVideo, [] of ChannelVideo, 0 if ucids.empty?

    notification_ids = Invidious::Database::Users.select_notifications(user)
    watched = user.watched

    # notifications_only: only show channel_videos whose id is in the user's
    # notification list and whose channel is in the group.
    if user.preferences.notifications_only
      notifications = PG_DB.query_all(
        <<-SQL,
          SELECT * FROM #{channel_videos_with_length_sql}
          WHERE ucid = ANY($1) AND id = ANY($2)
            AND (length_seconds = 0 OR length_seconds > $3)
          ORDER BY #{SUBSCRIPTION_ORDER_SQL}
          SQL
        ucids, notification_ids, shorts_threshold, as: ChannelVideo
      )
      apply_subscription_sort!(notifications, user.preferences.sort)
      notifications = notifications[offset, limit]? || [] of ChannelVideo
      return [] of ChannelVideo, notifications, notifications.size
    end

    videos = if user.preferences.latest_only
               # One row per channel, newest first. `unseen_only` filters watched.
               if user.preferences.unseen_only && !watched.empty?
                 PG_DB.query_all(
                   <<-SQL,
                     SELECT DISTINCT ON (ucid) * FROM #{channel_videos_with_length_sql}
                     WHERE ucid = ANY($1) AND NOT id = ANY($2)
                     ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}
                     SQL
                   ucids, watched, as: ChannelVideo
                 )
               else
                 PG_DB.query_all(
                   <<-SQL,
                     SELECT DISTINCT ON (ucid) * FROM #{channel_videos_with_length_sql}
                     WHERE ucid = ANY($1)
                     ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}
                     SQL
                   ucids, as: ChannelVideo
                 )
               end.tap do |rows|
                 sort_channel_videos_by_published_desc!(rows)
                 rows.reject! { |v| short_form_video?(v, shorts_threshold) }
               end
             elsif user.preferences.unseen_only && !watched.empty?
               PG_DB.query_all(
                 <<-SQL,
                   SELECT * FROM #{channel_videos_with_length_sql}
                   WHERE ucid = ANY($1) AND NOT id = ANY($2)
                     AND (length_seconds = 0 OR length_seconds > $3)
                   ORDER BY #{SUBSCRIPTION_ORDER_SQL}
                   LIMIT $4 OFFSET $5
                   SQL
                 ucids, watched, shorts_threshold, limit, offset, as: ChannelVideo
               )
             else
               PG_DB.query_all(
                 <<-SQL,
                   SELECT * FROM #{channel_videos_with_length_sql}
                   WHERE ucid = ANY($1)
                     AND (length_seconds = 0 OR length_seconds > $2)
                   ORDER BY #{SUBSCRIPTION_ORDER_SQL}
                   LIMIT $3 OFFSET $4
                   SQL
                 ucids, shorts_threshold, limit, offset, as: ChannelVideo
               )
             end

    apply_subscription_sort!(videos, user.preferences.sort)
    videos = paginate_items(videos, page, limit) if user.preferences.latest_only
    page_size = videos.size
    notifications = videos.select { |video| notification_ids.includes?(video.id) }
    videos = videos - notifications

    return videos, notifications, page_size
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
    shorts_threshold = user.preferences.shorts_threshold

    notification_ids = Invidious::Database::Users.select_notifications(user)
    view_name = "subscriptions_#{sha256(user.email)}"
    notifications = [] of ChannelVideo

    begin
      videos, notifications, page_size = get_subscription_feed_from_view(user, view_name, limit, offset, notification_ids)
    rescue ex
      LOGGER.error("get_subscription_feed: failed to read #{view_name} for #{user.email}: #{ex.message}")
      videos = [] of ChannelVideo
      page_size = 0
    end

    if videos.empty? && !user.subscriptions.empty?
      begin
        videos, notifications, page_size = get_subscription_feed_from_channel_videos(user, limit, offset, notification_ids)
      rescue ex
        LOGGER.error("get_subscription_feed: fallback to channel_videos failed for #{user.email}: #{ex.message}")
        videos = [] of ChannelVideo
        notifications = [] of ChannelVideo
        page_size = 0
      end

      if videos.empty? && !user.preferences.notifications_only &&
         !user.preferences.unseen_only &&
         !user.preferences.latest_only &&
         offset == 0
        # Safety fallback when split sources disagree: always return latest channel videos.
        begin
          videos = PG_DB.query_all(
            "SELECT * FROM #{channel_videos_with_length_sql} WHERE ucid = ANY($1) AND (length_seconds = 0 OR length_seconds > $2) ORDER BY #{SUBSCRIPTION_ORDER_SQL} LIMIT $3 OFFSET $4",
            user.subscriptions, shorts_threshold, limit, offset, as: ChannelVideo
          )
          page_size = videos.size
        rescue ex
          LOGGER.error("get_subscription_feed: emergency channel_videos fallback failed for #{user.email}: #{ex.message}")
        end
      end
    end

    return videos, notifications, page_size
  end

  private def get_subscription_feed_from_view(user, view_name, limit, offset, notifications)
    view_with_length = subscription_view_with_length_sql(view_name)
    shorts_threshold = user.preferences.shorts_threshold

    if user.preferences.notifications_only
      # Only show notifications
      notifications = PG_DB.query_all(
        "SELECT * FROM #{view_with_length} WHERE id = ANY($1) AND (length_seconds = 0 OR length_seconds > $2) ORDER BY #{SUBSCRIPTION_ORDER_SQL}",
        notifications, shorts_threshold, as: ChannelVideo
      )
      videos = [] of ChannelVideo

      sort_channel_videos_by_published_desc!(notifications)

      case user.preferences.sort
      when "alphabetically"
        notifications.sort_by!(&.title)
      when "alphabetically - reverse"
        notifications.sort_by!(&.title).reverse!
      when "channel name"
        notifications.sort_by!(&.author)
      when "channel name - reverse"
        notifications.sort_by!(&.author).reverse!
      end

      notifications = notifications[offset, limit]? || [] of ChannelVideo

      return videos, notifications, notifications.size
    else
      if user.preferences.latest_only
        if user.preferences.unseen_only
          # Show latest video from a channel that a user hasn't watched
          # "unseen_only" isn't really correct here, more accurate would be "unwatched_only"
          videos = PG_DB.query_all("SELECT DISTINCT ON (ucid) * FROM #{view_with_length} WHERE NOT id = ANY ($1::text[]) ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}", user.watched, as: ChannelVideo)
        else
          # Show latest video from each channel
          videos = PG_DB.query_all("SELECT DISTINCT ON (ucid) * FROM #{view_with_length} ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}", as: ChannelVideo)
        end

        sort_channel_videos_by_published_desc!(videos)
        videos.reject! { |video| short_form_video?(video, shorts_threshold) }
      else
        if user.preferences.unseen_only
          # Only show unwatched
          videos = PG_DB.query_all("SELECT * FROM #{view_with_length} WHERE NOT id = ANY ($1::text[]) AND (length_seconds = 0 OR length_seconds > $2) ORDER BY #{SUBSCRIPTION_ORDER_SQL} LIMIT $3 OFFSET $4", user.watched, shorts_threshold, limit, offset, as: ChannelVideo)
        else
          # Sort subscriptions as normal
          videos = PG_DB.query_all("SELECT * FROM #{view_with_length} WHERE length_seconds = 0 OR length_seconds > $1 ORDER BY #{SUBSCRIPTION_ORDER_SQL} LIMIT $2 OFFSET $3", shorts_threshold, limit, offset, as: ChannelVideo)
        end
      end

      case user.preferences.sort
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
      end

      if user.preferences.latest_only
        videos = videos[offset, limit]? || [] of ChannelVideo
      end

      page_size = videos.size

      notifications = Invidious::Database::Users.select_notifications(user)
      notifications = videos.select { |v| notifications.includes? v.id }
      videos = videos - notifications

      return videos, notifications, page_size
    end
  end

  private def get_subscription_feed_from_channel_videos(user, limit, offset, notifications)
    channel_videos_with_length = channel_videos_with_length_sql
    shorts_threshold = user.preferences.shorts_threshold

    if user.preferences.notifications_only
      notifications = PG_DB.query_all(
        "SELECT * FROM #{channel_videos_with_length} WHERE ucid = ANY($1) AND id = ANY($2) AND (length_seconds = 0 OR length_seconds > $3) ORDER BY #{SUBSCRIPTION_ORDER_SQL}",
        user.subscriptions, notifications, shorts_threshold, as: ChannelVideo
      )
      videos = [] of ChannelVideo

      sort_channel_videos_by_published_desc!(notifications)

      case user.preferences.sort
      when "alphabetically"
        notifications.sort_by!(&.title)
      when "alphabetically - reverse"
        notifications.sort_by!(&.title).reverse!
      when "channel name"
        notifications.sort_by!(&.author)
      when "channel name - reverse"
        notifications.sort_by!(&.author).reverse!
      end

      notifications = notifications[offset, limit]? || [] of ChannelVideo

      return videos, notifications, notifications.size
    end

    if user.preferences.latest_only
      if user.preferences.unseen_only
        videos = PG_DB.query_all(
          "SELECT DISTINCT ON (ucid) * FROM #{channel_videos_with_length} WHERE ucid = ANY($1) AND NOT id = ANY($2) ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}",
          user.subscriptions, user.watched, as: ChannelVideo
        )
      else
        videos = PG_DB.query_all("SELECT DISTINCT ON (ucid) * FROM #{channel_videos_with_length} WHERE ucid = ANY($1) ORDER BY #{SUBSCRIPTION_DISTINCT_ORDER_SQL}", user.subscriptions, as: ChannelVideo)
      end

      sort_channel_videos_by_published_desc!(videos)
      videos.reject! { |video| short_form_video?(video, shorts_threshold) }
    else
      if user.preferences.unseen_only
        videos = PG_DB.query_all(
          "SELECT * FROM #{channel_videos_with_length} WHERE ucid = ANY($1) AND NOT id = ANY($2) AND (length_seconds = 0 OR length_seconds > $3) ORDER BY #{SUBSCRIPTION_ORDER_SQL} LIMIT $4 OFFSET $5",
          user.subscriptions, user.watched, shorts_threshold, limit, offset, as: ChannelVideo
        )
      else
        videos = PG_DB.query_all(
          "SELECT * FROM #{channel_videos_with_length} WHERE ucid = ANY($1) AND (length_seconds = 0 OR length_seconds > $2) ORDER BY #{SUBSCRIPTION_ORDER_SQL} LIMIT $3 OFFSET $4",
          user.subscriptions, shorts_threshold, limit, offset, as: ChannelVideo
        )
      end
    end

    case user.preferences.sort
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
    end

    if user.preferences.latest_only
      videos = videos[offset, limit]? || [] of ChannelVideo
    end

    page_size = videos.size

    notifications = Invidious::Database::Users.select_notifications(user)
    notifications = videos.select { |v| notifications.includes? v.id }
    videos = videos - notifications

    return videos, notifications, page_size
  end
end
