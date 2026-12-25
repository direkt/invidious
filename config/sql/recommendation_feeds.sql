CREATE TABLE IF NOT EXISTS public.recommendation_feeds
(
  email text NOT NULL,
  fingerprint text NOT NULL,
  updated timestamp with time zone NOT NULL,
  items text NOT NULL,
  mode text NOT NULL DEFAULT 'balanced',
  page_size integer NOT NULL DEFAULT 40,
  generation text NOT NULL DEFAULT '',
  CONSTRAINT recommendation_feeds_email_key PRIMARY KEY (email, mode)
);

GRANT ALL ON TABLE public.recommendation_feeds TO current_user;
