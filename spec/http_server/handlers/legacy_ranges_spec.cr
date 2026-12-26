{% skip_file if compare_versions(Crystal::VERSION, "1.17.0-dev") >= 0 %}

require "kemal"
require "spectator"
require "../../../src/ext/kemal_static_file_handler"

private def cached_range(range)
  io = IO::Memory.new
  request = HTTP::Request.new("GET", "/", HTTP::Headers{"Range" => "bytes=#{range}"})
  context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(io))
  send_file(context, "test.txt", ("x" * 1024 + "012345").to_slice, File.info(__FILE__))
  context.response.close
  response = HTTP::Client::Response.from_io(io.rewind)
  {response.status_code, response.body}
end

Spectator.describe "Cached files on older Crystal releases" do
  it "serves the first byte alone" do
    expect(cached_range("0-0")).to eq({206, "x"})
  end

  it "seeks to an unaligned offset beyond the first buffer" do
    expect(cached_range("1025-1027")).to eq({206, "123"})
  end

  it "serves suffix ranges" do
    expect(cached_range("-3")).to eq({206, "345"})
  end
end
