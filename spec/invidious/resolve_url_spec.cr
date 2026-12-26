require "../config_helper"
require "../parsers_helper"
require "../../src/invidious/yt_backend/youtube_api"

module YoutubeAPI
  private class RequestEcho
    def client(&)
      yield self
    end

    def post(url, headers, body, &)
      request = {headers: headers.to_h, body: JSON.parse(body)}
      yield HTTP::Client::Response.new(200, body_io: IO::Memory.new(request.to_json))
    end
  end

  YT_POOL = RequestEcho.new
end

Spectator.describe YoutubeAPI do
  it "matches the URL resolution context to the requested region and client headers" do
    config = YoutubeAPI::ClientConfig.new(client_type: :android, region: "NO")
    request = YoutubeAPI.resolve_url("https://www.youtube.com/@example", config)
    client = request["body"]["context"]["client"]
    expect(request["headers"]["x-youtube-client-name"][0]).to eq(config.name_proto)
    expect(client["clientName"]).to eq(config.name)
    expect(client["clientVersion"]).to eq(config.version)
    expect(client["gl"]).to eq("NO")
  end
end
