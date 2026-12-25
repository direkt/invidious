module Invidious::Database::Migrations
  class PruneInvalidChannelVideos < Migration
    version 11

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        DELETE FROM public.channel_videos
        WHERE ucid = ''
           OR published = to_timestamp(0);
        SQL
    end
  end
end
