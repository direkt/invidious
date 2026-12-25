module Invidious::ContentFilters
  extend self

  struct Rules
    getter blocked_channel_ids : Hash(String, Bool)
    getter blocked_channel_names : Hash(String, Bool)
    getter blocked_phrases : Array(String)

    def initialize(
      @blocked_channel_ids : Hash(String, Bool) = Hash(String, Bool).new(false),
      @blocked_channel_names : Hash(String, Bool) = Hash(String, Bool).new(false),
      @blocked_phrases : Array(String) = [] of String,
    )
    end

    def active? : Bool
      !blocked_channel_ids.empty? || !blocked_channel_names.empty? || !blocked_phrases.empty?
    end
  end

  def compile(preferences : Preferences) : Rules
    blocked_channel_ids = Hash(String, Bool).new(false)
    blocked_channel_names = Hash(String, Bool).new(false)

    preferences.blocked_channels.each do |entry|
      normalized = entry.strip.downcase
      next if normalized.empty?

      blocked_channel_ids[normalized] = true
      blocked_channel_names[normalized] = true
    end

    blocked_phrases = preferences.blocked_phrases
      .map(&.strip.downcase)
      .reject(&.empty?)
      .uniq!

    Rules.new(
      blocked_channel_ids: blocked_channel_ids,
      blocked_channel_names: blocked_channel_names,
      blocked_phrases: blocked_phrases
    )
  end

  def blocked?(item : ChannelVideo, rules : Rules) : Bool
    blocked?(item.title, item.author, item.ucid, rules)
  end

  def blocked?(item : SearchVideo, rules : Rules) : Bool
    blocked?(item.title, item.author, item.ucid, rules)
  end

  def blocked?(item : Invidious::Recommendations::Video, rules : Rules) : Bool
    blocked?(item.title, item.author, item.ucid, rules)
  end

  def blocked?(item : SearchPlaylist | PlaylistVideo | MixVideo, rules : Rules) : Bool
    blocked?(item.title, item.author, item.ucid, rules)
  end

  def blocked?(item : SearchChannel, rules : Rules) : Bool
    blocked?(item.author, item.author, item.ucid, rules)
  end

  def blocked?(item : SearchHashtag, rules : Rules) : Bool
    blocked?(item.title, "", nil, rules)
  end

  def blocked?(item : Hash(String, String), rules : Rules) : Bool
    blocked?(item["title"]? || "", item["author"]? || "", item["ucid"]?, rules)
  end

  def blocked?(item : ProblematicTimelineItem | Category, rules : Rules) : Bool
    false
  end

  def filter(items : Array(T), rules : Rules) : Array(T) forall T
    return items unless rules.active?

    items.reject { |item| blocked?(item, rules) }
  end

  private def blocked?(title : String, author : String, ucid : String?, rules : Rules) : Bool
    return false unless rules.active?

    title_key = title.downcase
    author_key = author.downcase
    ucid_key = ucid.to_s.downcase

    return true if !ucid_key.empty? && rules.blocked_channel_ids[ucid_key]
    return true if !author_key.empty? && rules.blocked_channel_names[author_key]

    rules.blocked_phrases.any? do |phrase|
      title_key.includes?(phrase) || author_key.includes?(phrase)
    end
  end
end
