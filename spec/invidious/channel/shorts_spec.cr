require "../../spec_helper"
require "../../parsers_helper"
require "xml"

Spectator.describe "Channel Shorts metadata" do
  it "keeps the ID for old, new and missing view counts" do
    {
      %(,"secondaryText":{"content":"12K views"})                          => 12_000_i64,
      %(,"secondRow":{"metadataParts":[{"text":{"content":"14K views"}}]}) => 14_000_i64,
      ""                                                                   => 0_i64,
    }.each do |metadata, count|
      item = JSON.parse(<<-JSON)
        {"richItemRenderer":{"content":{"shortsLockupViewModel":{
          "onTap":{"innertubeCommand":{"reelWatchEndpoint":{"videoId":"abc123"}}},
          "overlayMetadata":{"primaryText":{"content":"Example"}#{metadata}}
        }}}}
        JSON

      video = parse_item(item).as(SearchVideo)
      expect(video.id).to eq("abc123")
      expect(video.views).to eq(count)
    end
  end
end

Spectator.describe ChannelVideo do
  describe ".short_entry?" do
    it "recognizes an Atom alternate link to the Short even with no duration" do
      entry = XML.parse(<<-XML).root.not_nil!
        <entry xmlns="http://www.w3.org/2005/Atom">
          <link rel="self" href="https://www.youtube.com/feed"/>
          <link rel="alternate" href="https://www.youtube.com/shorts/abc123?feature=share"/>
        </entry>
        XML
      expect(ChannelVideo.short_entry?(entry, "abc123")).to be_true
      expect(ChannelVideo.short_entry?(entry, "another")).to be_false
    end

    it "ignores mentions of Shorts outside the video's link" do
      entry = XML.parse(<<-XML).root.not_nil!
        <entry xmlns="http://www.w3.org/2005/Atom">
          <title>Discussion of #shorts</title>
          <link rel="alternate" href="https://www.youtube.com/watch?v=abc123"/>
          <link rel="related" href="https://www.youtube.com/shorts/abc123"/>
        </entry>
        XML
      expect(ChannelVideo.short_entry?(entry, "abc123")).to be_false
    end
  end
end
