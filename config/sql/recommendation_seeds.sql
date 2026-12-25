CREATE TABLE IF NOT EXISTS public.recommendation_seeds
(
  email text NOT NULL,
  video_id text NOT NULL,
  video_title text NOT NULL,
  watched_at timestamp with time zone NOT NULL,
  locale text,
  region text,
  keywords text[] NOT NULL DEFAULT ARRAY[]::text[],
  watched_seconds integer NOT NULL DEFAULT 0,
  completion double precision NOT NULL DEFAULT 0,
  CONSTRAINT recommendation_seeds_email_video_key UNIQUE (email, video_id)
);

CREATE INDEX IF NOT EXISTS recommendation_seeds_email_watched_idx
  ON public.recommendation_seeds
  USING btree
  (email, watched_at DESC);

GRANT ALL ON TABLE public.recommendation_seeds TO current_user;
