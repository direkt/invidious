module Invidious::Database::Migrations
  class PlaylistSubscriptions < Migration
    version 22

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.playlist_subscriptions
        (
          email text REFERENCES public.users(email) ON DELETE CASCADE,
          playlist_id text REFERENCES public.playlists(id) ON DELETE CASCADE,
          saved_at timestamptz NOT NULL DEFAULT now(),
          PRIMARY KEY (email, playlist_id)
        )
        SQL

      # Legacy external playlists recorded their only subscriber in author.
      conn.exec <<-SQL
        INSERT INTO public.playlist_subscriptions (email, playlist_id, saved_at)
        SELECT p.author, p.id, coalesce(p.created, now())
        FROM public.playlists p JOIN public.users u ON u.email = p.author
        WHERE p.id NOT LIKE 'IV%' AND p.author <> ''
        ON CONFLICT DO NOTHING
        SQL

      # Only clear ownership once the corresponding subscription exists.
      conn.exec <<-SQL
        UPDATE public.playlists p SET author = ''
        FROM public.playlist_subscriptions s
        WHERE p.id NOT LIKE 'IV%' AND p.id = s.playlist_id AND p.author = s.email
        SQL
    end
  end
end
