require "ecr"
require "spectator"

private module PlayerSources
  ASSET_COMMIT = "test"
  record Params, quality : String, annotations : Bool = true, listen : Bool = false, vr_mode : Bool = true
  record Request, path : String
  record Env, request : Request

  SABR  = Params.new("sabr")
  DASH  = Params.new("dash")
  EMBED = Env.new(Request.new("/embed/id"))

  def self.render(params, unplayable_reason = nil, env = Env.new(Request.new("/watch")))
    ECR.render("src/invidious/views/components/player_sources.ecr")
  end
end

Spectator.describe PlayerSources do
  it "keeps the shared player styling without Video.js on SABR and unavailable videos" do
    [PlayerSources.render(PlayerSources::SABR), PlayerSources.render(PlayerSources::DASH, "Unavailable", PlayerSources::EMBED)].each do |html|
      expect(html).to contain("/css/player.css")
      expect(html).not_to contain("/videojs/")
      expect(html).not_to contain("videojs-youtube-annotations")
      expect(html).not_to contain("silvermine")
    end
  end

  it "loads the overlay only for playable classic embeds" do
    expect(PlayerSources.render(PlayerSources::DASH)).not_to contain("videojs-overlay")
    html = PlayerSources.render(PlayerSources::DASH, env: PlayerSources::EMBED)
    expect(html).to contain("/videojs/video.js/video.js")
    expect(html).to contain("videojs-overlay.js")
    expect(html).to contain("videojs-vr.js")
  end
end
