require "../parsers_helper"
require "../../src/invidious/helpers/i18n"
require "../../src/invidious/helpers/i18next"
require "../../src/invidious/helpers/webvtt"
require "../../src/invidious/helpers/errors"

SOFTWARE = {"version" => "test", "branch" => "test"}

Spectator.describe "Playback timestamps" do
  it "preserves milliseconds in compact timestamps" do
    expect(decode_time("500ms")).to eq(0.5)
    expect(decode_time("1m2s750ms")).to eq(62.75)
  end

  it "keeps cues ordered past midnight" do
    vtt = WebVTT.build do |builder|
      builder.cue(24.hours - 1.millisecond, 25.hours + 123.milliseconds, "Outro")
    end
    expect(vtt).to contain("23:59:59.999 --> 25:00:00.123")
  end
end

Spectator.describe I18n do
  it "translates both boolean values" do
    expect(I18n.translate_bool("fr", true)).to eq("Oui")
    expect(I18n.translate_bool("fr", false)).to eq("Non")
  end

  it "preserves count formatting when the translation falls back to English" do
    I18n::LOCALES["test"] = {} of String => JSON::Any
    begin
      count = I18n.translate_count("test", "generic_views_count", 1234, I18n::NumberFormatting::Separator)
      expect(count).to eq("1,234 views")
    ensure
      I18n::LOCALES.delete("test")
    end
  end

  it "uses Serbian plural forms for the Cyrillic script locale" do
    expect(I18n.translate_count("sr_Cyrl", "generic_views_count", 21)).to eq("21 преглед")
    expect(I18n.translate_count("sr_Cyrl", "generic_views_count", 22)).to eq("22 прегледа")
  end
end

Spectator.describe Invidious::LogHandler do
  it "writes enabled log lines to the configured output" do
    previous = Colorize.enabled?
    begin
      output = IO::Memory.new
      logger = Invidious::LogHandler.new(output, LogLevel::Warn, use_color: false)
      logger.info("ignored")
      logger.warn("retained")
      expect(output.to_s).to end_with("[warn] retained\n")
      expect(output.to_s.lines.size).to eq(1)
    ensure
      Colorize.enabled = previous
    end
  end
end

Spectator.describe ProblematicTimelineItem do
  it "renders a localized explanation and escaped report in the Atom entry" do
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/feed"), HTTP::Server::Response.new(IO::Memory.new))
    item = ProblematicTimelineItem.new(Exception.new("bad <item>"))
    doc = XML.parse(XML.build { |xml| item.to_xml(env, "en-US", xml) })
    expect(doc.xpath_string("string(//*[local-name()='h4'])")).to eq("Unable to parse item")
    expect(doc.xpath_string("string(//*[local-name()='p'])")).to contain("Invidious encountered an error")
    expect(doc.xpath_string("string(//*[local-name()='pre'])")).to contain("bad <item>")
    expect(doc.xpath_nodes("//item").size).to eq(0)
  end
end
