module Invidious::Recommendations
  # Search results and older saved cards often have no category. Check the
  # current catalog in one batch, then fall back to public title/channel cues.
  struct ContentFilter
    private GAMING = /\b(?:
      gaming|gamers?|gameplay|playthroughs?|speedruns?|e-?sports?|let['’]?s\s+play|
      video\s*games?|(?:horror|scary|indie|backrooms)\s+games?|game\s+(?:play|trailer|walkthrough|stream|review|mods?)|
      xbox|playstation|ps[45]|nintendo\s+switch|steam\s+deck|mmo(?:rpg)?|
      minecraft|roblox|fortnite|gta\s*(?:[456]|iv|v|vi|online)?|grand\s+theft\s+auto|
      valorant|counter[ -]?strike|cs2|call\s+of\s+duty|warzone\s*\d+|rainbow\s+six\s+siege|
      league\s+of\s+legends|dota\s*2|overwatch|apex\s+legends|pubg|battlefield\s+\d+|
      genshin\s+impact|elden\s+ring|world\s+of\s+warcraft|marvel\s+rivals|
      clash\s+of\s+(?:clans|royale)|brawl\s+stars|smash\s+(?:bros|ultimate)|mario\s+kart
    )\b/ix

    private alias Labels = Invidious::Database::RecommendationCandidates::ContentLabels

    # Many catalog entries have only a title. Require positive English word
    # evidence, not just a Latin alphabet. Ignore proper names in the dictionary.
    private ENGLISH_WORDS = begin
      words = %w[
        a an and are as at be by can do for from has have he her his how i if in is it me my
        no of on or our she so that the this to up us was we what when where who why with you your
      ].to_set
      path = "/usr/share/dict/american-english"
      if File.file?(path)
        File.each_line(path) do |word|
          words << word if word.matches?(/\A[a-z]{3,}\z/)
        end
      end
      words
    end

    private NON_LATIN_LETTER = /(?=\p{L})\P{Latin}/
    private LANGUAGE_LABEL   = /\b(?:
      (?:bhojpuri|hindi|tamil|telugu|kannada|malayalam|punjabi|bengali|urdu|spanish|french|german|portuguese|
         arabic|russian|italian|japanese|chinese|korean|turkish|vietnamese|thai|indonesian)
      \s+(?:full\s+)?(?:movies?|films?|songs?|dub(?:bed)?|serial|version|audio)|
      en\s+(?:español|français)|em\s+português
    )\b/ix

    def initialize(@preferences : ::Preferences, ids : Array(String))
      @labels = Hash(String, Labels).new
      if @preferences.for_you_hide_gaming || @preferences.for_you_english_only
        @labels = Invidious::Database::RecommendationCandidates.content_labels(ids)
      end
    end

    def blocked?(item : Video) : Bool
      labels = @labels.fetch(item.id, Labels.new)
      if @preferences.for_you_hide_gaming
        return true if item.metadata_source == "youtube_gaming" || labels.genre.downcase == "gaming"
        return true if GAMING.matches?(item.title) || GAMING.matches?(item.author) || GAMING.matches?(labels.keywords)
        return true if item.author.matches?(/(?:gaming|gamer)\b/i)
      end
      @preferences.for_you_english_only && !english?(item.title, labels.language)
    end

    private def english?(title : String, language : String?) : Bool
      if code = language.presence
        return code.split('-', 2).first.downcase == "en"
      end
      return false if NON_LATIN_LETTER.matches?(title) || LANGUAGE_LABEL.matches?(title)

      words = title.downcase.split(/[^\p{L}]+/).reject!(&.empty?)
      return false if words.empty?
      matches = words.count { |word| ENGLISH_WORDS.includes?(word) }
      matches * 2 > words.size
    end
  end
end
