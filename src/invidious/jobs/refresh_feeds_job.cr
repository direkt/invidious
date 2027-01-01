class Invidious::Jobs::RefreshFeedsJob < Invidious::Jobs::BaseJob
  private getter db : DB::Database

  def initialize(@db)
  end

  def begin
    max_fibers = CONFIG.feed_threads
    active_fibers = 0
    active_channel = ::Channel(Bool).new

    loop do
      begin
        db.query("SELECT email FROM users WHERE feed_needs_update = true OR feed_needs_update IS NULL") do |rs|
          rs.each do
            email = rs.read(String)
            view_name = "subscriptions_#{sha256(email)}"

            if active_fibers >= max_fibers
              active_channel.receive
              active_fibers -= 1
            end

            active_fibers += 1
            spawn do
              begin
                refresh(email, view_name)
              rescue ex
                LOGGER.error("RefreshFeedsJob: #{email}: #{ex.message}")
              ensure
                active_channel.send(true)
              end
            end
          end
        end
      rescue ex
        LOGGER.error("RefreshFeedsJob: scan failed: #{ex.message}")
      end
      sleep 5.seconds
      Fiber.yield
    end
  end

  private def refresh(email, view_name)
    db.transaction do |tx|
      conn = tx.connection
      # Serialize the view snapshot and acknowledgement with dirty writers.
      # A later writer waits and leaves the flag set for the next cycle.
      next unless conn.query_one?("SELECT true FROM users WHERE email = $1 AND feed_needs_update IS NOT FALSE FOR UPDATE", email, as: Bool)

      exists = conn.query_one("SELECT to_regclass($1) IS NOT NULL", view_name, as: Bool)
      unless exists
        legacy = "subscriptions_#{sha256(email)[0..7]}"
        if conn.query_one("SELECT to_regclass($1) IS NOT NULL", legacy, as: Bool)
          conn.exec("ALTER MATERIALIZED VIEW #{legacy} RENAME TO #{view_name}")
          exists = true
        end
      end

      if exists
        columns = Invidious::Database.get_column_array(conn, view_name)
        definition = conn.query_one("SELECT pg_get_viewdef('#{view_name}')", as: String)
        unless columns == ChannelVideo.type_array && definition.includes?("WHERE ((cv.ucid = ANY (u.subscriptions))")
          conn.exec("DROP MATERIALIZED VIEW #{view_name}")
          exists = false
        end
      end

      if exists
        conn.exec("REFRESH MATERIALIZED VIEW #{view_name}")
      else
        conn.exec("CREATE MATERIALIZED VIEW #{view_name} AS #{Invidious::User::Users::MATERIALIZED_VIEW_SQL.call(email)}")
      end
      conn.exec("UPDATE users SET feed_needs_update = false WHERE email = $1", email)
    end
  end
end
