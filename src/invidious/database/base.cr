require "pg"

module Invidious::Database
  extend self

  # Checks table integrity
  #
  # Note: config is passed as a parameter to avoid complex
  # dependencies between different parts of the software.
  def check_integrity(cfg)
    return if !cfg.check_tables
    # Existing installations opt into data migrations with --migrate.
    return if Migrator.new(PG_DB).bootstrap_if_empty

    Invidious::Database.check_enum("privacy", PlaylistPrivacy)

    Invidious::Database.check_table("channels", InvidiousChannel)
    Invidious::Database.check_table("channel_videos", ChannelVideo)
    Invidious::Database::ChannelVideos.prune_invalid
    Invidious::Database.check_table("playlists", InvidiousPlaylist)
    Invidious::Database.check_table("playlist_videos", PlaylistVideo)
    Invidious::Database.check_table("nonces", Nonce)
    Invidious::Database.check_table("recommendation_seeds", Invidious::Database::RecommendationSeedRecord)
    Invidious::Database.check_table("recommendation_feedback", Invidious::Database::RecommendationFeedbackRecord)
    Invidious::Database.check_table("video_recommendations", Invidious::Database::RecommendationSnapshotRecord)
    Invidious::Database.check_table("recommendation_feeds", Invidious::Database::RecommendationFeedCacheRecord)
    Invidious::Database.check_table("video_embeddings")
    Invidious::Database.check_table("session_ids", SessionId)
    Invidious::Database.check_table("subscription_groups")
    Invidious::Database.check_table("users", User)
    Invidious::Database.check_table("videos", Video)

    if cfg.cache_annotations
      Invidious::Database.check_table("annotations", Annotation)
    end
  end

  #
  # Table/enum integrity checks
  #

  def check_enum(enum_name, struct_type = nil)
    return # TODO

    if !PG_DB.query_one?("SELECT true FROM pg_type WHERE typname = $1", enum_name, as: Bool)
      LOGGER.info("check_enum: CREATE TYPE #{enum_name}")

      PG_DB.using_connection do |conn|
        conn.as(PG::Connection).exec_all(File.read("config/sql/#{enum_name}.sql"))
      end
    end
  end

  def check_table(table_name, struct_type = nil)
    # Create table if it doesn't exist
    begin
      PG_DB.exec("SELECT * FROM #{table_name} LIMIT 0")
    rescue
      LOGGER.info("check_table: check_table: CREATE TABLE #{table_name}")

      PG_DB.using_connection do |conn|
        conn.as(PG::Connection).exec_all(File.read("config/sql/#{table_name}.sql"))
      end
    end

    return if !struct_type

    missing = struct_type.type_array - get_column_array(PG_DB, table_name)
    return if missing.empty?

    # Bootstrap files declare one column per line. Never drop or reorder existing
    # columns here. Changes to existing data and constraints belong in migrations.
    definitions = File.read_lines("config/sql/#{table_name}.sql").map(&.strip)
    additions = missing.map do |name|
      definition = definitions.find(&.starts_with?("#{name} "))
      raise "Missing column definition for #{table_name}.#{name}" unless definition
      "ADD COLUMN IF NOT EXISTS #{definition.rchop(',')}"
    end
    LOGGER.info("check_table: adding #{missing.join(", ")} to #{table_name}")
    PG_DB.exec("ALTER TABLE #{table_name} #{additions.join(", ")}")
  end

  def get_column_array(db, table_name)
    column_array = [] of String
    db.query("SELECT * FROM #{table_name} LIMIT 0") do |rs|
      rs.column_count.times do |i|
        column = rs.as(PG::ResultSet).field(i)
        column_array << column.name
      end
    end

    return column_array
  end
end
