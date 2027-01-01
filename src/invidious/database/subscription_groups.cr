require "./base.cr"

#
# Functions for the "subscription_groups" table. A group is a named
# subset of a user's channel subscriptions — used to filter the
# subscriptions feed. The `channels` array stores channel UCIDs; entries
# not present in the user's subscriptions list are simply ignored when
# the feed is rendered.
#
module Invidious::Database::SubscriptionGroups
  extend self

  alias Group = NamedTuple(name: String, channels: Array(String))

  def list(email : String) : Array(Group)
    PG_DB.query_all(
      "SELECT name, channels FROM subscription_groups WHERE email = $1 ORDER BY name",
      email,
      as: {name: String, channels: Array(String)}
    )
  rescue
    [] of Group
  end

  def names(email : String) : Array(String)
    PG_DB.query_all(
      "SELECT name FROM subscription_groups WHERE email = $1 ORDER BY name",
      email, as: String
    )
  rescue
    [] of String
  end

  def members(email : String, name : String) : Array(String)
    PG_DB.query_one?(
      "SELECT channels FROM subscription_groups WHERE email = $1 AND name = $2",
      email, name, as: Array(String)
    ) || [] of String
  end

  MUST_WATCH = "Must Watch"

  # Subscribe and add the channel in one statement. Concurrent adds must
  # preserve the other selections, including when the group is first created.
  def add_must_watch(user : Invidious::User, ucid : String)
    PG_DB.exec(
      <<-SQL,
        WITH subscribed AS (
          UPDATE users SET
            subscriptions = CASE WHEN $2 = ANY(subscriptions) THEN subscriptions
                                 ELSE array_append(subscriptions, $2) END,
            feed_needs_update = true
          WHERE email = $1 RETURNING email
        )
        INSERT INTO subscription_groups (email, name, channels)
        SELECT email, $3, ARRAY[$2::text] FROM subscribed
        ON CONFLICT (email, name) DO UPDATE
          SET channels = array_append(subscription_groups.channels, $2)
          WHERE NOT ($2 = ANY(subscription_groups.channels))
        SQL
      user.email, ucid, MUST_WATCH
    )
  end

  def save_must_watch(user : Invidious::User, channels : Array(String))
    PG_DB.transaction do |tx|
      conn = tx.connection
      current = conn.query_one("SELECT subscriptions FROM users WHERE email = $1 FOR UPDATE", user.email, as: Array(String))
      selected = channels & current
      if selected.empty?
        conn.exec("DELETE FROM subscription_groups WHERE email = $1 AND name = $2", user.email, MUST_WATCH)
      else
        conn.exec(<<-SQL, user.email, MUST_WATCH, selected)
          INSERT INTO subscription_groups (email, name, channels)
          VALUES ($1, $2, $3)
          ON CONFLICT (email, name) DO UPDATE SET channels = EXCLUDED.channels
          SQL
      end
    end
  end

  def create(email : String, name : String)
    PG_DB.exec(
      <<-SQL,
        INSERT INTO subscription_groups (email, name, channels)
        VALUES ($1, $2, ARRAY[]::text[])
        ON CONFLICT DO NOTHING
        SQL
      email, name
    )
  end

  def delete(email : String, name : String)
    PG_DB.exec(
      "DELETE FROM subscription_groups WHERE email = $1 AND name = $2",
      email, name
    )
  end

  def add_channel(email : String, name : String, ucid : String)
    PG_DB.transaction do |tx|
      conn = tx.connection
      if name == MUST_WATCH
        next unless conn.query_one?("SELECT true FROM users WHERE email=$1 AND $2=ANY(subscriptions) FOR UPDATE", email, ucid, as: Bool)
      end
      conn.exec(<<-SQL, email, name, ucid)
        UPDATE subscription_groups
        SET channels = array(SELECT DISTINCT unnest(channels || ARRAY[$3]))
        WHERE email = $1 AND name = $2
        SQL
    end
  end

  def remove_channel(email : String, name : String, ucid : String)
    PG_DB.exec(
      <<-SQL,
        UPDATE subscription_groups
        SET channels = array_remove(channels, $3)
        WHERE email = $1 AND name = $2
        SQL
      email, name, ucid
    )
  end

  def groups_for_channel(email : String, ucid : String) : Array(String)
    PG_DB.query_all(
      "SELECT name FROM subscription_groups WHERE email = $1 AND $2 = ANY(channels) ORDER BY name",
      email, ucid, as: String
    )
  rescue
    [] of String
  end
end
