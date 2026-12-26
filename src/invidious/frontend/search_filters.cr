require "../search/filters"

module Invidious::Frontend::SearchFilters
  extend self

  # Generate the search filters collapsable widget.
  def generate(filters : Search::Filters, query : String, page : Int, locale : String) : String
    return String.build(8000) do |str|
      str << "<div id='filters'>\n"
      str << "\t<details id='filters-collapse'>"
      str << "\t\t<summary>" << I18n.translate(locale, "search_filters_title") << "</summary>\n"

      str << "\t\t<div id='filters-box'><form action='/search' method='get'>\n"

      str << "\t\t\t<input type='hidden' name='q' value='" << HTML.escape(query) << "'>\n"
      str << "\t\t\t<input type='hidden' name='page' value='" << page << "'>\n"

      str << "\t\t\t<div id='filters-flex'>"

      filter_wrapper(date)
      filter_wrapper(type)
      filter_wrapper(duration)
      filter_wrapper(features)
      filter_wrapper(sort)

      str << "\t\t\t</div>\n"

      str << "\t\t\t<div id='filters-apply'>"
      str << "<button type='submit' class=\"pure-button pure-button-primary\">"
      str << I18n.translate(locale, "search_filters_apply_button")
      str << "</button></div>\n"

      str << "\t\t</form></div>\n"

      str << "\t</details>\n"
      str << "</div>\n"
    end
  end

  # Generate wrapper HTML (`<div>`, filter name, etc...) around the
  # `<input>` elements of a search filter
  macro filter_wrapper(name)
    str << "\t\t\t\t<div class=\"filter-column\"><fieldset>\n"

    str << "\t\t\t\t\t<legend><div class=\"filter-name underlined\">"
    str << I18n.translate(locale, "search_filters_{{ name }}_label")
    str << "</div></legend>\n"

    str << "\t\t\t\t\t<div class=\"filter-options\">\n"
    make_{{ name }}_filter_options(str, filters.{{ name }}, locale)
    str << "\t\t\t\t\t</div>"

    str << "\t\t\t\t</fieldset></div>\n"
  end

  {% for filter_type in [Search::Filters::Date, Search::Filters::Type, Search::Filters::Duration, Search::Filters::Sort] %}
    {% kind = filter_type.resolve.name.split("::").last.underscore.id %}
    def make_{{ kind }}_filter_options(str : String::Builder, value : {{ filter_type }}, locale : String)
      {% for member in filter_type.resolve.constants %}
        {% option = member.underscore %}
        str << "\t\t\t\t\t\t<div>"
        str << "<input type='radio' name='{{ kind }}' id='filter-{{ kind }}-{{ option }}' value='{{ option }}'"
        str << " checked" if value.{{ option }}?
        str << '>'

        str << "<label for='filter-{{ kind }}-{{ option }}'>"
        str << I18n.translate(locale, "search_filters_{{ kind }}_option_{{ option }}")
        str << "</label></div>\n"
      {% end %}
    end
  {% end %}

  # Generates the HTML for the list of checkboxes of the "features" search filter
  def make_features_filter_options(str : String::Builder, value : Search::Filters::Features, locale : String)
    {% for value in Invidious::Search::Filters::Features.constants %}
      {% if value.stringify != "All" && value.stringify != "None" %}
        {% feature = value.underscore %}

        str << "\t\t\t\t\t\t<div>"
        str << "<input type='checkbox' name='features' id='filter-feature-{{ feature }}' value='{{ feature }}'"
        str << " checked" if value.{{ feature }}?
        str << '>'

        str << "<label for='filter-feature-{{ feature }}'>"
        str << I18n.translate(locale, "search_filters_features_option_{{ feature }}")
        str << "</label></div>\n"
      {% end %}
    {% end %}
  end
end
