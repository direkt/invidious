module Invidious::Database::Migrations
  class AddKeywordsToRecommendationSeeds < Migration
    version 13

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        ALTER TABLE public.recommendation_seeds
          ADD COLUMN IF NOT EXISTS keywords text[] NOT NULL DEFAULT ARRAY[]::text[];
        SQL
    end
  end
end
