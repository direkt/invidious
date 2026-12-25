module Invidious::Database::Migrations
  class AddHydrationFailuresToRecommendationCandidates < Migration
    version 18

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        ALTER TABLE public.recommendation_candidates
          ADD COLUMN IF NOT EXISTS hydration_failures integer NOT NULL DEFAULT 0;
        SQL
    end
  end
end
