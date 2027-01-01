class Invidious::Database::Migrator
  MIGRATIONS_TABLE = "public.invidious_migrations"

  class_getter migrations = [] of Invidious::Database::Migration.class

  def initialize(@db : DB::Database)
  end

  def self.lock(conn)
    conn.exec("SELECT pg_advisory_xact_lock(hashtext('invidious.bootstrap'))")
  end

  # First startup must leave an empty schema on failure so it can be retried.
  def bootstrap_if_empty
    @db.transaction do |txn|
      # Serialize the emptiness check across simultaneously starting replicas.
      self.class.lock(txn.connection)
      next false if txn.connection.query_one("SELECT EXISTS (SELECT FROM pg_tables WHERE schemaname = 'public')", as: Bool)

      create_migrations_table(txn.connection)
      load_migrations.sort_by(&.version).each(&.apply(txn.connection))
      true
    end
  end

  def migrate
    versions = load_versions

    ran_migration = false
    load_migrations.sort_by(&.version)
      .each do |migration|
        next if versions.includes?(migration.version)

        puts "Running migration: #{migration.class.name}"
        migration.migrate
        ran_migration = true
      end

    puts "No migrations to run." unless ran_migration
  end

  def pending_migrations? : Bool
    versions = load_versions

    load_migrations.sort_by(&.version)
      .any? { |migration| !versions.includes?(migration.version) }
  end

  private def load_migrations : Array(Invidious::Database::Migration)
    self.class.migrations.map(&.new(@db))
  end

  private def load_versions : Array(Int64)
    @db.transaction do |tx|
      self.class.lock(tx.connection)
      create_migrations_table(tx.connection)
      tx.connection.query_all("SELECT version FROM #{MIGRATIONS_TABLE}", as: Int64)
    end.not_nil!
  end

  private def create_migrations_table(db = @db)
    db.exec <<-SQL
      CREATE TABLE IF NOT EXISTS #{MIGRATIONS_TABLE} (
        id bigserial PRIMARY KEY,
        version bigint NOT NULL
      )
      SQL
  end
end
