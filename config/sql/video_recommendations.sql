CREATE TABLE IF NOT EXISTS public.video_recommendations
(
  source_video_id text NOT NULL,
  updated timestamp with time zone NOT NULL,
  recommendations text NOT NULL,
  CONSTRAINT video_recommendations_source_video_id_key PRIMARY KEY (source_video_id)
);

GRANT ALL ON TABLE public.video_recommendations TO current_user;
