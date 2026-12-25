module Invidious::Database::Migrations
  class ImproveRecommendationDiscovery < Migration
    version 17

    def up(conn : DB::Connection)
      conn.as(PG::Connection).exec_all <<-SQL
        CREATE TABLE IF NOT EXISTS recommendation_candidates (
          video_id text PRIMARY KEY,
          item jsonb NOT NULL,
          ucid text NOT NULL,
          published timestamptz,
          length_seconds integer NOT NULL DEFAULT 0,
          live_now boolean NOT NULL DEFAULT false,
          quality integer NOT NULL,
          hydration_priority integer NOT NULL DEFAULT 0,
          updated timestamptz NOT NULL DEFAULT now(),
          next_hydration timestamptz NOT NULL DEFAULT now()
        );
        CREATE INDEX IF NOT EXISTS recommendation_candidates_published_idx
          ON recommendation_candidates (published DESC);
        CREATE INDEX IF NOT EXISTS recommendation_candidates_hydration_idx
          ON recommendation_candidates (next_hydration);

        ALTER TABLE recommendation_seeds ADD COLUMN IF NOT EXISTS watched_seconds integer NOT NULL DEFAULT 0;
        ALTER TABLE recommendation_seeds ADD COLUMN IF NOT EXISTS completion double precision NOT NULL DEFAULT 0;

        ALTER TABLE recommendation_feeds ADD COLUMN IF NOT EXISTS mode text NOT NULL DEFAULT 'balanced';
        ALTER TABLE recommendation_feeds ADD COLUMN IF NOT EXISTS page_size integer NOT NULL DEFAULT 40;
        ALTER TABLE recommendation_feeds ADD COLUMN IF NOT EXISTS generation text NOT NULL DEFAULT '';
        ALTER TABLE recommendation_feeds DROP CONSTRAINT IF EXISTS recommendation_feeds_email_key;
        ALTER TABLE recommendation_feeds ADD CONSTRAINT recommendation_feeds_email_key PRIMARY KEY (email, mode);

        CREATE TABLE IF NOT EXISTS recommendation_feed_generations (
          email text NOT NULL,
          generation text NOT NULL,
          mode text NOT NULL,
          page_size integer NOT NULL,
          fingerprint text NOT NULL,
          updated timestamptz NOT NULL,
          items text NOT NULL,
          PRIMARY KEY (email, generation)
        );
        CREATE INDEX IF NOT EXISTS recommendation_feed_generations_updated_idx
          ON recommendation_feed_generations (updated);

        CREATE TABLE IF NOT EXISTS recommendation_impressions (
          email text NOT NULL,
          video_id text NOT NULL,
          shown_at timestamptz NOT NULL DEFAULT now(),
          PRIMARY KEY (email, video_id)
        );
        CREATE INDEX IF NOT EXISTS recommendation_impressions_shown_idx
          ON recommendation_impressions (shown_at);

        -- The existing button promised a channel block, so preserve that intent.
        INSERT INTO recommendation_feedback (email, action, target_type, target_id, updated)
          SELECT email, 'block', target_type, target_id, updated
          FROM recommendation_feedback WHERE action = 'demote' AND target_type = 'channel'
          ON CONFLICT (email, action, target_type, target_id) DO NOTHING;
        DELETE FROM recommendation_feedback WHERE action = 'demote' AND target_type = 'channel';
        SQL
    end
  end
end
