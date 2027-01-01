require "./base.cr"

module Invidious::Database::Users
  extend self

  # -------------------
  #  Insert / delete
  # -------------------

  def insert(user : User, update_on_conflict : Bool = false, db = PG_DB)
    user_array = user.to_a
    user_array[4] = user_array[4].to_json # User preferences

    request = <<-SQL
      INSERT INTO users (#{User::SQL_COLUMNS})
      VALUES (#{arg_array(user_array)})
      SQL

    if update_on_conflict
      request += <<-SQL
        ON CONFLICT (email) DO UPDATE
        SET updated = $1, subscriptions = $3
        SQL
    end

    db.exec(request, args: user_array)
  end

  def delete(user : User, db = PG_DB)
    request = <<-SQL
      WITH removed_groups AS (DELETE FROM subscription_groups WHERE email = $1),
      owned AS (SELECT id FROM playlists WHERE author = $1 AND id LIKE 'IV%'),
      removed_items AS (DELETE FROM playlist_videos WHERE plid IN (SELECT id FROM owned)),
      removed_playlists AS (DELETE FROM playlists WHERE id IN (SELECT id FROM owned))
      DELETE FROM users *
      WHERE email = $1
      SQL

    db.exec(request, user.email)
  end

  # -------------------
  #  Update (history)
  # -------------------

  def update_watch_history(user : User, db = PG_DB)
    request = <<-SQL
      UPDATE users
      SET watched = $1
      WHERE email = $2
      SQL

    db.exec(request, user.watched, user.email)
  end

  def mark_watched(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET watched = array_append(array_remove(watched, $1), $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def mark_unwatched(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET watched = array_remove(watched, $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def clear_watch_history(user : User)
    request = <<-SQL
      UPDATE users
      SET watched = '{}'
      WHERE email = $1
      SQL

    PG_DB.exec(request, user.email)
  end

  # -------------------
  #  Update (channels)
  # -------------------

  def import_subscriptions(user : User, channels : Array(String), db = PG_DB)
    return if channels.empty?

    # Merge with current membership, including changes made during channel lookup.
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true,
          subscriptions = array_cat(subscriptions, ARRAY(
            SELECT id FROM unnest($1::text[]) AS incoming(id)
            WHERE NOT (id = ANY(subscriptions))
          ))
      WHERE email = $2
      SQL

    db.exec(request, channels, user.email)
  end

  def subscribe_channel(user : User, ucid : String)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true,
          subscriptions = array_append(subscriptions,$1)
      WHERE email = $2 AND NOT ($1 = ANY(subscriptions))
      SQL

    PG_DB.exec(request, ucid, user.email)
  end

  def unsubscribe_channel(user : User, ucid : String)
    request = <<-SQL
      WITH unsubscribed AS (
        UPDATE users
        SET feed_needs_update = true,
            subscriptions = array_remove(subscriptions, $1)
        WHERE email = $2 RETURNING email
      )
      UPDATE subscription_groups SET channels = array_remove(channels, $1)
      WHERE email IN (SELECT email FROM unsubscribed) AND name = $3 AND $1 = ANY(channels)
      SQL

    PG_DB.exec(request, ucid, user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH)
  end

  # -------------------
  #  Update (notifs)
  # -------------------

  def add_multiple_notifications(channel_id : String, video_ids : Array(String), conn : DB::Connection)
    request = <<-SQL
      UPDATE users
      SET notifications = array_cat(notifications, $1),
          feed_needs_update = true
      WHERE $2 = ANY(subscriptions)
      SQL

    conn.exec(request, video_ids, channel_id)
  end

  def remove_notification(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET notifications = array_remove(notifications, $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def acknowledge_notifications(user : User, seen : Array(String)) : Array(String)
    # Subtract from the current row so concurrent deliveries survive the feed read.
    PG_DB.query_one(<<-SQL, user.email, seen, as: Array(String))
      UPDATE users
      SET notifications = ARRAY(
            SELECT id FROM unnest(notifications) WITH ORDINALITY AS inbox(id, ord)
            WHERE NOT (id = ANY($2::text[])) ORDER BY ord
          ),
          updated = now()
      WHERE email = $1
      RETURNING notifications
      SQL
  end

  # -------------------
  #  Update (misc)
  # -------------------

  def feed_needs_update(channel_id : String)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true
      WHERE $1 = ANY(subscriptions)
      SQL

    PG_DB.exec(request, channel_id)
  end

  def update_preferences(user : User, db = PG_DB)
    request = <<-SQL
      UPDATE users
      SET preferences = $1
      WHERE email = $2
      SQL

    db.exec(request, user.preferences.to_json, user.email)
  end

  def update_password(user : User, pass : String)
    request = <<-SQL
      UPDATE users
      SET password = $1
      WHERE email = $2
      SQL

    PG_DB.exec(request, pass, user.email)
  end

  # -------------------
  #  Select
  # -------------------

  def select(*, email : String) : User?
    request = <<-SQL
      SELECT #{User::SQL_COLUMNS} FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one?(request, email, as: User)
  end

  # Same as select, but can raise an exception
  def select!(*, email : String) : User
    request = <<-SQL
      SELECT #{User::SQL_COLUMNS} FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one(request, email, as: User)
  end

  def select(*, token : String) : User?
    request = <<-SQL
      SELECT #{User::SQL_COLUMNS} FROM users
      WHERE token = $1
      SQL

    return PG_DB.query_one?(request, token, as: User)
  end

  def select_notifications(user : User) : Array(String)
    request = <<-SQL
      SELECT notifications
      FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one(request, user.email, as: Array(String))
  end
end
