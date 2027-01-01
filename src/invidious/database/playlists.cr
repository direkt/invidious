require "./base.cr"

module Invidious::Database::Playlists
  extend self

  # -------------------
  #  Insert / delete
  # -------------------

  def insert(playlist : InvidiousPlaylist, db = PG_DB)
    playlist_array = playlist.to_a

    request = <<-SQL
      INSERT INTO playlists (#{InvidiousPlaylist::SQL_COLUMNS})
      VALUES (#{arg_array(playlist_array)})
      SQL

    db.exec(request, args: playlist_array)
  end

  # deletes the given playlist and connected playlist videos
  def delete(id : String)
    PG_DB.transaction do |tx|
      conn = tx.connection
      conn.query_one?("SELECT id FROM playlists WHERE id = $1 FOR UPDATE", id, as: String)
      conn.exec("DELETE FROM playlist_videos WHERE plid = $1", id)
      conn.exec("DELETE FROM playlists WHERE id = $1", id)
    end
  end

  # -------------------
  #  Update
  # -------------------

  def update(id : String, title : String, privacy, description, updated)
    request = <<-SQL
      UPDATE playlists
      SET title = $1, privacy = $2, description = $3, updated = $4
      WHERE id = $5
      SQL

    PG_DB.exec(request, title, privacy, description, updated, id)
  end

  def update_description(id : String, description, db = PG_DB)
    request = <<-SQL
      UPDATE playlists
      SET description = $1
      WHERE id = $2
      SQL

    db.exec(request, description, id)
  end

  def update_subscription_time(id : String)
    request = <<-SQL
      UPDATE playlists
      SET subscribed = now()
      WHERE id = $1
      SQL

    PG_DB.exec(request, id)
  end

  # -------------------
  #  Select
  # -------------------

  def select(*, id : String) : InvidiousPlaylist?
    request = <<-SQL
      SELECT #{InvidiousPlaylist::SQL_COLUMNS} FROM playlists
      WHERE id = $1
      SQL

    return PG_DB.query_one?(request, id, as: InvidiousPlaylist)
  end

  def select_all(*, author : String) : Array(InvidiousPlaylist)
    select_like_iv(author) + select_saved(author)
  end

  # -------------------
  #  Select (filtered)
  # -------------------

  def select_like_iv(email : String) : Array(InvidiousPlaylist)
    request = <<-SQL
      SELECT #{InvidiousPlaylist::SQL_COLUMNS} FROM playlists
      WHERE author = $1 AND id LIKE 'IV%'
      ORDER BY created
      SQL

    PG_DB.query_all(request, email, as: InvidiousPlaylist)
  end

  def select_saved(email : String) : Array(InvidiousPlaylist)
    request = <<-SQL
      SELECT #{InvidiousPlaylist::SQL_COLUMNS} FROM playlists
      JOIN playlist_subscriptions ON playlist_id = id
      WHERE email = $1 AND (id NOT LIKE 'IV%' OR privacy <> 'Private')
      ORDER BY saved_at
      SQL

    PG_DB.query_all(request, email, as: InvidiousPlaylist)
  end

  def select_user_created_playlists(email : String) : Array({String, String})
    request = <<-SQL
      SELECT id,title FROM playlists
      WHERE author = $1 AND id LIKE 'IV%'
      ORDER BY title
      SQL

    PG_DB.query_all(request, email, as: {String, String})
  end

  # -------------------
  #  Misc checks
  # -------------------

  def subscribe(playlist : InvidiousPlaylist, email : String)
    PG_DB.transaction do |tx|
      conn = tx.connection
      unless playlist.id.starts_with?("IV")
        # The metadata is shared. A subscriber must never gain ownership of it.
        conn.exec(<<-SQL, args: playlist.to_a)
          INSERT INTO playlists (#{InvidiousPlaylist::SQL_COLUMNS})
          VALUES (#{arg_array(playlist.to_a)})
          ON CONFLICT (id) DO UPDATE SET
            title = excluded.title, video_count = excluded.video_count, updated = excluded.updated
          SQL
      end
      conn.exec("INSERT INTO playlist_subscriptions (email, playlist_id) VALUES ($1, $2) ON CONFLICT DO NOTHING", email, playlist.id)
    end
  end

  def subscribed?(id : String, email : String) : Bool
    PG_DB.query_one("SELECT EXISTS (SELECT 1 FROM playlist_subscriptions WHERE email = $1 AND playlist_id = $2)",
      email, id, as: Bool)
  end

  def unsubscribe(id : String, email : String) : Bool
    PG_DB.transaction do |tx|
      conn = tx.connection
      # Serialize removing the last copy with concurrent saves of the same playlist.
      conn.query_one?("SELECT id FROM playlists WHERE id = $1 FOR UPDATE", id, as: String)
      removed = conn.exec("DELETE FROM playlist_subscriptions WHERE email = $1 AND playlist_id = $2", email, id)
      next false if removed.rows_affected == 0

      unless id.starts_with?("IV")
        conn.exec(<<-SQL, id)
          DELETE FROM playlists WHERE id = $1 AND author = ''
            AND NOT EXISTS (SELECT 1 FROM playlist_subscriptions WHERE playlist_id = $1)
          SQL
      end
      true
    end || false
  end

  def count_owned_by(author : String) : Int64
    request = <<-SQL
      SELECT count(*) FROM playlists
      WHERE author = $1
      SQL

    return PG_DB.query_one?(request, author, as: Int64) || 0_i64
  end
end

module Invidious::Database::PlaylistVideos
  extend self

  private alias VideoIndex = Int64 | Array(Int64)

  # -------------------
  #  Insert / Delete
  # -------------------

  # Return the position from the locked order, not the route's earlier snapshot.
  def insert(video : PlaylistVideo, db = PG_DB) : Int32
    db.transaction do |tx|
      conn = tx.connection
      position = conn.query_one?("SELECT cardinality(index) FROM playlists WHERE id = $1 FOR UPDATE", video.plid, as: Int32)
      raise NotFoundException.new("Playlist does not exist.") unless position
      if position >= CONFIG.playlist_length_limit
        raise InfoException.new("Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
      end

      video_array = video.to_a
      conn.exec(<<-SQL, args: video_array)
        INSERT INTO playlist_videos (#{PlaylistVideo::SQL_COLUMNS})
        VALUES (#{arg_array(video_array)})
        SQL
      conn.exec(<<-SQL, video.index, video.plid)
        UPDATE playlists
        SET index = array_append(index, $1),
            video_count = cardinality(array_append(index, $1)),
            updated = now()
        WHERE id = $2
        SQL
      position
    end.not_nil!
  end

  def delete(index : Int64, plid : String) : Bool
    PG_DB.transaction do |tx|
      conn = tx.connection
      # UPDATE rechecks membership after waiting for a concurrent edit.
      result = conn.exec(<<-SQL, index, plid)
        UPDATE playlists
        SET index = array_remove(index, $1),
            video_count = cardinality(array_remove(index, $1)),
            updated = now()
        WHERE id = $2 AND $1 = ANY(index)
        SQL
      next false if result.rows_affected == 0

      conn.exec("DELETE FROM playlist_videos WHERE index = $1 AND plid = $2", index, plid)
      true
    end.not_nil!
  end

  # -------------------
  #  Select
  # -------------------

  def select(plid : String, index : VideoIndex, offset, limit = 100) : Array(PlaylistVideo)
    request = <<-SQL
      SELECT #{PlaylistVideo::SQL_COLUMNS} FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT $3
      OFFSET $4
      SQL

    return PG_DB.query_all(request, plid, index, limit, offset, as: PlaylistVideo)
  end

  def select_index(plid : String, vid : String) : Int64?
    request = <<-SQL
      SELECT index FROM playlist_videos
      WHERE plid = $1 AND id = $2
      LIMIT 1
      SQL

    return PG_DB.query_one?(request, plid, vid, as: Int64)
  end

  def select_one_id(plid : String, index : VideoIndex) : String?
    request = <<-SQL
      SELECT id FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT 1
      SQL

    return PG_DB.query_one?(request, plid, index, as: String)
  end

  def select_ids(plid : String, index : VideoIndex, limit = 500) : Array(String)
    request = <<-SQL
      SELECT id FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT $3
      SQL

    return PG_DB.query_all(request, plid, index, limit, as: String)
  end
end
