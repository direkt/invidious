require "db"

struct Invidious::User
  include DB::Serializable

  property updated : Time
  property notifications : Array(String)
  property subscriptions : Array(String)
  property email : String

  @[DB::Field(converter: Invidious::User::PreferencesConverter)]
  property preferences : Preferences
  property password : String?
  property token : String
  property watched : Array(String)
  property feed_needs_update : Bool?

  def history_page(page : Int32, limit : Int32) : Array(String)
    # History is stored oldest first. Reverse just the requested slice.
    finish = watched.size.to_i64 - pagination_offset(page, limit)
    return [] of String if finish <= 0
    start = Math.max(finish - limit, 0_i64)
    watched[start, finish - start].reverse!
  end

  module PreferencesConverter
    def self.from_rs(rs)
      begin
        Preferences.from_json(rs.read(String))
      rescue
        Preferences.from_json("{}")
      end
    end
  end
end
