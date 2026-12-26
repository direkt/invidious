module Invidious::Database::Migrations
  class PlaylistSubscriptionTime < Migration
    version 23

    def up(conn : DB::Connection)
      conn.exec "ALTER TABLE public.playlists ADD COLUMN IF NOT EXISTS subscribed timestamptz"
    end
  end
end
