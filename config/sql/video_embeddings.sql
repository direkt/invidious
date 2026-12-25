CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE IF NOT EXISTS public.video_embeddings
(
  video_id text NOT NULL,
  text_fingerprint text NOT NULL,
  embedding vector(384) NOT NULL,
  updated timestamp with time zone NOT NULL,
  CONSTRAINT video_embeddings_pkey PRIMARY KEY (video_id)
);

CREATE INDEX IF NOT EXISTS video_embeddings_hnsw_cosine_idx
  ON public.video_embeddings
  USING hnsw (embedding vector_cosine_ops);

GRANT ALL ON TABLE public.video_embeddings TO current_user;
