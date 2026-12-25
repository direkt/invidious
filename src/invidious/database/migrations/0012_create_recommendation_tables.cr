module Invidious::Database::Migrations
  class CreateRecommendationTables < Migration
    version 12

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.recommendation_seeds (
          email text NOT NULL,
          video_id text NOT NULL,
          video_title text NOT NULL,
          watched_at timestamp with time zone NOT NULL,
          locale text,
          region text,
          CONSTRAINT recommendation_seeds_email_video_key UNIQUE (email, video_id)
        )
        SQL

      conn.exec <<-SQL
        CREATE INDEX IF NOT EXISTS recommendation_seeds_email_watched_idx
          ON public.recommendation_seeds
          USING btree
          (email, watched_at DESC)
        SQL

      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.recommendation_feedback (
          email text NOT NULL,
          action text NOT NULL,
          target_type text NOT NULL,
          target_id text NOT NULL,
          updated timestamp with time zone NOT NULL,
          CONSTRAINT recommendation_feedback_email_action_target_key UNIQUE (email, action, target_type, target_id)
        )
        SQL

      conn.exec <<-SQL
        CREATE INDEX IF NOT EXISTS recommendation_feedback_email_updated_idx
          ON public.recommendation_feedback
          USING btree
          (email, updated DESC)
        SQL

      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.video_recommendations (
          source_video_id text NOT NULL,
          updated timestamp with time zone NOT NULL,
          recommendations text NOT NULL,
          CONSTRAINT video_recommendations_source_video_id_key PRIMARY KEY (source_video_id)
        )
        SQL

      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.recommendation_feeds (
          email text NOT NULL,
          fingerprint text NOT NULL,
          updated timestamp with time zone NOT NULL,
          items text NOT NULL,
          CONSTRAINT recommendation_feeds_email_key PRIMARY KEY (email)
        )
        SQL
    end
  end
end
