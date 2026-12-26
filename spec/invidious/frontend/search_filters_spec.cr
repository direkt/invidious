require "../../spec_helper"
require "../../parsers_helper"
require "../../../src/invidious/frontend/search_filters"

Spectator.describe Invidious::Frontend::SearchFilters do
  it "renders one selected radio per filter and leaves features as checkboxes" do
    filters = Invidious::Search::Filters.new(date: :week, type: :video, duration: :long, sort: :views)
    doc = XML.parse_html(described_class.generate(filters, "a&b", 3, "en-US"))
    radios = doc.xpath_nodes("//input[@type='radio' and @checked]")
    expect(radios.map(&.["id"])).to eq(%w[filter-date-week filter-type-video filter-duration-long filter-sort-views])
    radios.each do |radio|
      expect(doc.xpath_string("string(//label[@for='#{radio["id"]}'])")).not_to be_empty
    end
    expect(doc.xpath_nodes("//input[@name='features' and @type='checkbox']").size).to eq(11)
  end
end
