module Invidious::Database::Migrations
  # Every vector query filters by eligibility first and then ranks exactly, which
  # an HNSW index can't serve. It only made embedding writes slower.
  class DropVideoEmbeddingsHnswIndex < Migration
    version 21

    def up(conn : DB::Connection)
      conn.exec "DROP INDEX IF EXISTS public.video_embeddings_hnsw_cosine_idx"
    end
  end
end
