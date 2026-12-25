CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE IF NOT EXISTS public.video_embeddings
(
  video_id text NOT NULL,
  text_fingerprint text NOT NULL,
  embedding vector(384) NOT NULL,
  updated timestamp with time zone NOT NULL,
  CONSTRAINT video_embeddings_pkey PRIMARY KEY (video_id)
);

GRANT ALL ON TABLE public.video_embeddings TO current_user;
