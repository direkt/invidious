module Invidious::Database::Migrations
  class CreateSubscriptionGroupsTable < Migration
    # Both custom tables previously used version 14. A new version repairs
    # databases where only one of those migrations had run.
    version 15

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.subscription_groups
        (
          email    text NOT NULL,
          name     text NOT NULL,
          channels text[] NOT NULL DEFAULT ARRAY[]::text[],
          PRIMARY KEY (email, name)
        )
        SQL

      conn.exec <<-SQL
        CREATE INDEX IF NOT EXISTS subscription_groups_email_idx
          ON public.subscription_groups (email)
        SQL
    end
  end
end
