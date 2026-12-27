require "../spec_helper"

Spectator.describe I18n do
  # Weblate can switch between numbered and singular/plural keys. Testing
  # resolver outputs alone misses translations that silently fall back to English.
  sample I18n::LOCALES.keys do |locale|
    it "can resolve translated count keys in #{locale}" do
      translations = I18n::LOCALES[locale]
      suffixes = [0, 1, 2, 3, 5, 11, 21, 100, 1_000_000].map do |count|
        I18next::Plurals::RESOLVER.get_suffix(locale, count)
      end.uniq!

      # Partial translations are allowed. At least one form of each
      # translated message must be reachable by the runtime.
      counts = translations.compact_map do |key, value|
        key.sub(/_(?:plural|\d+)\z/, "") if value.as_s?.try(&.includes?("{{count}}"))
      end.uniq!
      unreachable = counts.reject do |key|
        suffixes.any? { |suffix| translations.has_key?(key + suffix) }
      end
      expect(unreachable).to be_empty
    end
  end
end
