require "../../spec_helper"

Spectator.describe Invidious::Videos::Captions::Metadata do
  let(caption) { Invidious::Videos::Captions::Metadata.new("English", "en", "", true) }

  it "bounds an undated final timedtext cue without changing earlier boundaries" do
    result = caption.timedtext_to_vtt(%(<timedtext><body><p t="0">A</p><p t="61000">B</p></body></timedtext>))
    expect(result).to contain("00:00:00.000 --> 00:01:01.000")
    expect(result).to contain("00:01:01.000 --> 00:01:03.000")
  end

  it "gives a final transcript cue without duration a visible interval at zero" do
    result = caption.transcript_to_vtt(%(<transcript><text start="0">Hello</text></transcript>))
    expect(result).to contain("00:00:00.000 --> 00:00:02.000")
  end
end
