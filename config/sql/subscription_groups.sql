-- Table: public.subscription_groups

CREATE TABLE IF NOT EXISTS public.subscription_groups
(
  email text NOT NULL,
  name text NOT NULL,
  channels text[] NOT NULL DEFAULT ARRAY[]::text[],
  PRIMARY KEY (email, name)
);

GRANT ALL ON TABLE public.subscription_groups TO current_user;

CREATE INDEX IF NOT EXISTS subscription_groups_email_idx
  ON public.subscription_groups
  USING btree
  (email COLLATE pg_catalog."default");
