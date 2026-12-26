require "../parsers_helper"
require "../../src/invidious/helpers/helpers"
require "../../src/invidious/http_server/utils"
require "../../src/invidious/routes/routes"
require "../../src/invidious/routes/video_playback"

private class ResetStream < IO::Memory
  def read(slice : Bytes) : Int32
    bytes = super
    raise IO::Error.new("Error reading socket: Connection reset by peer") if bytes.zero?
    bytes
  end
end

private alias PlaybackReply = HTTP::Client::Response | IO::Error

private def playback_reply(range, body)
  headers = HTTP::Headers{"Content-Range" => "bytes #{range}/12"}
  HTTP::Client::Response.new(206, headers: headers, body_io: body)
end

private class PlaybackClient
  getter ranges = [] of String

  def initialize(@replies : Array(PlaybackReply))
  end

  def get(url, headers, &)
    @ranges << headers["Range"].lchop("bytes=")
    reply = @replies.shift
    raise reply if reply.is_a?(IO::Error)
    yield reply
  end

  def close
  end
end

private def stream_playback(*replies : PlaybackReply)
  client = PlaybackClient.new(Array(PlaybackReply).new.concat(replies))
  output = IO::Memory.new
  request = HTTP::Request.new("GET", "/videoplayback", HTTP::Headers{"Range" => "bytes=4-9"})
  env = HTTP::Server::Context.new(request, HTTP::Server::Response.new(output))
  Invidious::Routes::VideoPlayback.stream_video(env, client, "/", HTTP::Headers.new, nil) { client }
  env.response.close
  {client.ranges, output.to_s.split("\r\n\r\n", 2).last, env.response.status_code}
end

Spectator.describe Invidious::Routes::VideoPlayback do
  it "retries the same range if the socket resets before the first byte" do
    ranges, body = stream_playback(
      playback_reply("4-9", ResetStream.new("")),
      playback_reply("4-9", IO::Memory.new("456789")),
    )
    expect(ranges).to eq(["4-9", "4-9"])
    expect(body).to eq("456789")
  end

  it "resumes at the next unwritten byte after a partial reset" do
    ranges, body = stream_playback(
      playback_reply("4-9", ResetStream.new("456")),
      playback_reply("7-9", IO::Memory.new("789")),
    )
    expect(ranges).to eq(["4-9", "7-9"])
    expect(body).to eq("456789")
  end

  it "stops after one retry when a range keeps resetting" do
    ranges, body = stream_playback(
      playback_reply("4-9", ResetStream.new("4")),
      playback_reply("5-9", ResetStream.new("5")),
    )
    expect(ranges).to eq(["4-9", "5-9"])
    expect(body).to eq("45")
  end

  it "retries when the socket resets before headers arrive" do
    ranges, body = stream_playback(
      IO::Error.from_os_error("Read failed", Errno::ECONNRESET),
      playback_reply("4-9", IO::Memory.new("456789")),
    )
    expect(ranges).to eq(["4-9", "4-9"])
    expect(body).to eq("456789")
  end

  it "rejects a mismatched range after a reset before headers" do
    ranges, body, status = stream_playback(
      IO::Error.from_os_error("Read failed", Errno::ECONNRESET),
      playback_reply("0-5", IO::Memory.new("012345")),
    )
    expect(ranges).to eq(["4-9", "4-9"])
    expect(body).to eq("")
    expect(status).to eq(502)
  end

  it "never appends a retry that starts at the wrong offset" do
    ranges, body = stream_playback(
      playback_reply("4-9", ResetStream.new("456")),
      playback_reply("4-9", IO::Memory.new("456789")),
    )
    expect(ranges).to eq(["4-9", "7-9"])
    expect(body).to eq("456")
  end

  it "resumes a short response that ends without an explicit socket error" do
    ranges, body = stream_playback(
      playback_reply("4-9", IO::Memory.new("456")),
      playback_reply("7-9", IO::Memory.new("789")),
    )
    expect(ranges).to eq(["4-9", "7-9"])
    expect(body).to eq("456789")
  end
end
