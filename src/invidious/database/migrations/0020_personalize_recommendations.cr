module Invidious::Database::Migrations
  class PersonalizeRecommendations < Migration
    version 20

    def up(conn : DB::Connection)
      conn.as(PG::Connection).exec_all <<-SQL
        -- Never promote per-viewer explanations, scores, queries or watch IDs
        -- to shared metadata, including when repairing a legacy cached card.
        CREATE OR REPLACE FUNCTION recommendation_public_item(card jsonb)
        RETURNS jsonb LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
          SELECT jsonb_object_agg(key, value)
          FROM jsonb_each(card)
          WHERE key IN ('id', 'title', 'author', 'ucid', 'published_unix', 'length_seconds',
            'live_now', 'views', 'author_verified', 'author_thumbnail', 'premiere_timestamp_unix',
            'description_html', 'description', 'genre', 'keywords', 'subscriber_count', 'is_short',
            'metadata_source')
        $$;
        UPDATE recommendation_candidates SET item = recommendation_public_item(item)
          WHERE item ?| ARRAY['seed_video_id','seed_title','reason_text','score_breakdown','source','_catalog_priority'];

        ALTER TABLE recommendation_impressions
          ADD COLUMN IF NOT EXISTS visible_at timestamptz,
          ADD COLUMN IF NOT EXISTS visible_count integer NOT NULL DEFAULT 0;
        ALTER TABLE recommendation_candidates
          ADD COLUMN IF NOT EXISTS first_views bigint,
          ADD COLUMN IF NOT EXISTS first_observed timestamptz;

        CREATE INDEX IF NOT EXISTS recommendation_candidates_channel_idx ON recommendation_candidates(ucid);
        CREATE INDEX IF NOT EXISTS recommendation_candidates_title_idx ON recommendation_candidates
          USING gin (to_tsvector('simple', coalesce(item->>'title','')));
        SQL
    end
  end
end
