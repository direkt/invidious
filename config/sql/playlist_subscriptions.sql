CREATE TABLE IF NOT EXISTS public.playlist_subscriptions
(
    email text REFERENCES public.users(email) ON DELETE CASCADE,
    playlist_id text REFERENCES public.playlists(id) ON DELETE CASCADE,
    saved_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (email, playlist_id)
);
