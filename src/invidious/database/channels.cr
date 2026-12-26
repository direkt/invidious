require "./base.cr"

module Invidious::Database::Channels
  extend self

  # -------------------
  #  Insert / delete
  # -------------------

  def insert(channel : InvidiousChannel, update_on_conflict : Bool = false)
    channel_array = channel.to_a

    request = <<-SQL
      INSERT INTO channels (#{InvidiousChannel::SQL_COLUMNS})
      VALUES (#{arg_array(channel_array)})
      SQL

    if update_on_conflict
      request += <<-SQL
        ON CONFLICT (id) DO UPDATE
        SET author = $2, updated = $3
        SQL
    end

    PG_DB.exec(request, args: channel_array)
  end

  # -------------------
  #  Update
  # -------------------

  def update_author(id : String, author : String)
    request = <<-SQL
      UPDATE channels
      SET updated = now(), author = $1, deleted = false
      WHERE id = $2
      SQL

    PG_DB.exec(request, author, id)
  end

  def update_subscription_time(id : String)
    request = <<-SQL
      UPDATE channels
      SET subscribed = now()
      WHERE id = $1
      SQL

    PG_DB.exec(request, id)
  end

  def update_mark_deleted(id : String)
    request = <<-SQL
      UPDATE channels
      SET updated = now(), deleted = true
      WHERE id = $1
      SQL

    PG_DB.exec(request, id)
  end

  # -------------------
  #  Select
  # -------------------

  def select(id : String) : InvidiousChannel?
    request = <<-SQL
      SELECT #{InvidiousChannel::SQL_COLUMNS} FROM channels
      WHERE id = $1
      SQL

    return PG_DB.query_one?(request, id, as: InvidiousChannel)
  end

  def select(ids : Array(String)) : Array(InvidiousChannel)?
    return [] of InvidiousChannel if ids.empty?

    request = <<-SQL
      SELECT #{InvidiousChannel::SQL_COLUMNS} FROM channels
      WHERE id = ANY($1)
      SQL

    return PG_DB.query_all(request, ids, as: InvidiousChannel)
  end
end

module Invidious::Database::ChannelVideos
  extend self

  enum UpsertResult
    Inserted
    FeedUpdated
    MetadataUpdated
    Unchanged
  end

  def prune_invalid
    removed = PG_DB.exec(
      "DELETE FROM channel_videos WHERE ucid = $1 OR published = to_timestamp(0)",
      ""
    ).rows_affected

    if removed > 0
      LOGGER.info("channel_videos: pruned #{removed} invalid rows")
    end
  end

  def mark_shorts(ucid : String, ids : Array(String))
    return if ids.empty?

    result = PG_DB.exec(<<-SQL, ucid, ids)
      UPDATE channel_videos SET is_short = true
      WHERE ucid = $1 AND id = ANY($2) AND NOT is_short
      SQL
    Invidious::Database::Users.feed_needs_update(ucid) if result.rows_affected > 0
  end

  # -------------------
  #  Insert
  # -------------------

  private def feed_change_conditions(table : String, with_premiere_timestamp : Bool)
    conditions = [
      "#{table}.title IS DISTINCT FROM $2",
      "#{table}.published IS DISTINCT FROM $3",
      "#{table}.ucid IS DISTINCT FROM $5",
      "#{table}.author IS DISTINCT FROM $6",
      "($7 > 0 AND #{table}.length_seconds IS DISTINCT FROM $7)",
      "#{table}.live_now IS DISTINCT FROM $8",
      "($11 AND NOT #{table}.is_short)",
    ]
    conditions << "#{table}.premiere_timestamp IS DISTINCT FROM $9" if with_premiere_timestamp
    conditions.join(" OR ")
  end

  def insert(video : ChannelVideo, with_premiere_timestamp : Bool = false) : UpsertResult
    feed_changed_conflict = feed_change_conditions("channel_videos", with_premiere_timestamp)
    feed_changed_existing = feed_change_conditions("existing", with_premiere_timestamp)
    last_items = with_premiere_timestamp ? "premiere_timestamp = $9, views = $10" : "views = $10"
    any_changed_conflict = "#{feed_changed_conflict} OR channel_videos.views IS DISTINCT FROM $10"

    # A later refresh can lack the Shorts tab or alternate link. Keep positive
    # identifications independently of any duration or view count updates.
    request = <<-SQL
      WITH existing AS (
        SELECT title, published, ucid, author, length_seconds, live_now, premiere_timestamp, is_short
        FROM channel_videos
        WHERE id = $1
      ),
      upsert AS (
        INSERT INTO channel_videos (#{ChannelVideo::SQL_COLUMNS})
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
        ON CONFLICT (id) DO UPDATE
        SET title = $2, published = $3, updated = $4, ucid = $5,
            author = $6, length_seconds = CASE WHEN $7 > 0 THEN $7 ELSE channel_videos.length_seconds END,
            live_now = $8, is_short = channel_videos.is_short OR $11, #{last_items}
        WHERE #{any_changed_conflict}
        RETURNING (xmax=0) AS was_insert
      )
      SELECT CASE
        WHEN EXISTS (SELECT 1 FROM upsert WHERE was_insert) THEN 'Inserted'
        WHEN EXISTS (SELECT 1 FROM upsert) AND EXISTS (SELECT 1 FROM existing WHERE #{feed_changed_existing}) THEN 'FeedUpdated'
        WHEN EXISTS (SELECT 1 FROM upsert) THEN 'MetadataUpdated'
        ELSE 'Unchanged'
      END AS upsert_result
      SQL

    result = UpsertResult.parse(PG_DB.query_one(request, *video.to_tuple, as: String))

    if !video.ucid.empty? && (result.inserted? || result.feed_updated?)
      Invidious::Database::Users.feed_needs_update(video.ucid)
    end

    return result
  end

  # -------------------
  #  Select
  # -------------------

  def select(ids : Array(String)) : Array(ChannelVideo)
    return [] of ChannelVideo if ids.empty?

    request = <<-SQL
      SELECT #{ChannelVideo::SQL_COLUMNS} FROM channel_videos
      WHERE id = ANY($1)
      ORDER BY published DESC
      SQL

    return PG_DB.query_all(request, ids, as: ChannelVideo)
  end

  def select_notfications(ucid : String, since : Time) : Array(ChannelVideo)
    request = <<-SQL
      SELECT #{ChannelVideo::SQL_COLUMNS} FROM channel_videos
      WHERE ucid = $1 AND published > $2
      ORDER BY published DESC
      LIMIT 15
      SQL

    return PG_DB.query_all(request, ucid, since, as: ChannelVideo)
  end

  def select_popular_videos : Array(ChannelVideo)
    request = <<-SQL
      SELECT DISTINCT ON (ucid) #{ChannelVideo::SQL_COLUMNS}
      FROM channel_videos
      WHERE ucid IN (SELECT channel FROM (SELECT UNNEST(subscriptions) AS channel FROM users) AS d
      GROUP BY channel ORDER BY COUNT(channel) DESC LIMIT 40)
      ORDER BY ucid, published DESC
      SQL

    PG_DB.query_all(request, as: ChannelVideo)
  end
end
