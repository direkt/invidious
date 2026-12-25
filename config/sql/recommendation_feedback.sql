CREATE TABLE IF NOT EXISTS public.recommendation_feedback
(
  email text NOT NULL,
  action text NOT NULL,
  target_type text NOT NULL,
  target_id text NOT NULL,
  updated timestamp with time zone NOT NULL,
  CONSTRAINT recommendation_feedback_email_action_target_key UNIQUE (email, action, target_type, target_id)
);

CREATE INDEX IF NOT EXISTS recommendation_feedback_email_updated_idx
  ON public.recommendation_feedback
  USING btree
  (email, updated DESC);

GRANT ALL ON TABLE public.recommendation_feedback TO current_user;
