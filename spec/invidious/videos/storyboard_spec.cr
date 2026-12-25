HOST_URL = "http://127.0.0.1:3000"

require "../../parsers_helper.cr"

Spectator.describe Invidious::Videos::Storyboard do
  describe ".from_yt_json" do
    it "parses live storyboard dimensions from the live storyboard spec" do
      container = JSON.parse(<<-JSON)
        {
          "playerLiveStoryboardSpecRenderer": {
            "spec": "https://i.ytimg.com/sb/_vXxfwueB48/storyboard_live_90_3x3_b0/M$M.jpg?rs=AOn4CLC4BwcYny84vyyOmDOzzRlr44CysA#159#90#3#3"
          }
        }
        JSON

      storyboards = Invidious::Videos::Storyboard.from_yt_json(container, 3980)

      expect(storyboards.size).to eq(1)

      storyboard = storyboards[0]
      expect(storyboard.width).to eq(159)
      expect(storyboard.height).to eq(90)
      expect(storyboard.columns).to eq(3)
      expect(storyboard.rows).to eq(3)
      expect(storyboard.count).to eq(-1)
      expect(storyboard.interval).to eq(0)
      expect(storyboard.images_count).to eq(-1)
    end
  end
end
