require "../spec_helper"
require "../../src/invidious/http_server/utils"

Spectator.describe "Utils" do
  describe "Invidious::HttpServer::Utils.valid_video_playback_host?" do
    it "allows only complete Google video hostnames" do
      expect(Invidious::HttpServer::Utils.valid_video_playback_host?("rr3---sn-test.googlevideo.com")).to be_true
      expect(Invidious::HttpServer::Utils.valid_video_playback_host?("rr3---sn-test.c.youtube.com")).to be_true
      ["rr3.googlevideo.com.attacker.test", "rr3.googlevideo.com@127.0.0.1", "127.0.0.1/rr3.googlevideo.com", "rr3.googlevideo.com:8443", "rr3.googlevideo.com\n"].each do |host|
        expect(Invidious::HttpServer::Utils.valid_video_playback_host?(host)).to be_false
      end
    end
  end

  describe "pagination" do
    it "returns only the requested page and accepts empty and exhausted feeds" do
      expect(paginate_items([1, 2, 3, 4, 5], 2, 2)).to eq([3, 4])
      expect(paginate_items([1, 2, 3], 3, 2)).to eq([] of Int32)
      expect(paginate_items([] of String, 1, 40)).to eq([] of String)
      expect(paginate_items([1], 1, 0)).to eq([] of Int32)
    end

    it "normalizes nonpositive pages and avoids overflow on very large pages" do
      expect(paginate_items([1, 2, 3], 0, 2)).to eq([1, 2])
      expect(paginate_items([1, 2, 3], -10, 2)).to eq([1, 2])
      expect(paginate_items([1, 2, 3], Int32::MAX, 1500)).to eq([] of Int32)
    end
  end

  describe "decode_date" do
    it "parses short dates (en-US)" do
      expect(decode_date("1s ago")).to be_close(Time.utc - 1.second, 500.milliseconds)
      expect(decode_date("2min ago")).to be_close(Time.utc - 2.minutes, 500.milliseconds)
      expect(decode_date("3h ago")).to be_close(Time.utc - 3.hours, 500.milliseconds)
      expect(decode_date("4d ago")).to be_close(Time.utc - 4.days, 500.milliseconds)
      expect(decode_date("5w ago")).to be_close(Time.utc - 5.weeks, 500.milliseconds)
      expect(decode_date("6mo ago")).to be_close(Time.utc - 6.months, 500.milliseconds)
      expect(decode_date("7y ago")).to be_close(Time.utc - 7.years, 500.milliseconds)
    end

    it "parses short dates (en-GB)" do
      expect(decode_date("55s ago")).to be_close(Time.utc - 55.seconds, 500.milliseconds)
      expect(decode_date("44min ago")).to be_close(Time.utc - 44.minutes, 500.milliseconds)
      expect(decode_date("22hr ago")).to be_close(Time.utc - 22.hours, 500.milliseconds)
      expect(decode_date("1day ago")).to be_close(Time.utc - 1.day, 500.milliseconds)
      expect(decode_date("2days ago")).to be_close(Time.utc - 2.days, 500.milliseconds)
      expect(decode_date("3wk ago")).to be_close(Time.utc - 3.weeks, 500.milliseconds)
      expect(decode_date("11mo ago")).to be_close(Time.utc - 11.months, 500.milliseconds)
      expect(decode_date("11yr ago")).to be_close(Time.utc - 11.years, 500.milliseconds)
    end

    it "parses long forms (singular)" do
      expect(decode_date("1 second ago")).to be_close(Time.utc - 1.second, 500.milliseconds)
      expect(decode_date("1 minute ago")).to be_close(Time.utc - 1.minute, 500.milliseconds)
      expect(decode_date("1 hour ago")).to be_close(Time.utc - 1.hour, 500.milliseconds)
      expect(decode_date("1 day ago")).to be_close(Time.utc - 1.day, 500.milliseconds)
      expect(decode_date("1 week ago")).to be_close(Time.utc - 1.week, 500.milliseconds)
      expect(decode_date("1 month ago")).to be_close(Time.utc - 1.month, 500.milliseconds)
      expect(decode_date("1 year ago")).to be_close(Time.utc - 1.year, 500.milliseconds)
    end

    it "parses long forms (plural)" do
      expect(decode_date("5 seconds ago")).to be_close(Time.utc - 5.seconds, 500.milliseconds)
      expect(decode_date("17 minutes ago")).to be_close(Time.utc - 17.minutes, 500.milliseconds)
      expect(decode_date("23 hours ago")).to be_close(Time.utc - 23.hours, 500.milliseconds)
      expect(decode_date("3 days ago")).to be_close(Time.utc - 3.days, 500.milliseconds)
      expect(decode_date("2 weeks ago")).to be_close(Time.utc - 2.weeks, 500.milliseconds)
      expect(decode_date("9 months ago")).to be_close(Time.utc - 9.months, 500.milliseconds)
      expect(decode_date("8 years ago")).to be_close(Time.utc - 8.years, 500.milliseconds)
    end
  end

  describe "Invidious::HttpServer::Utils.redirect_request_target" do
    it "preserves query-style redirect targets" do
      location = URI.parse("https://rr1---sn-a5mekn7r.googlevideo.com/videoplayback?expire=1&itag=18")

      expect(Invidious::HttpServer::Utils.redirect_request_target(location)).to eq("/videoplayback?expire=1&itag=18")
    end

    it "preserves path-style HLS segment redirect targets without proxy params" do
      location = URI.parse("https://rr3---sn-o097znse.c.youtube.com/videoplayback/id/iLNXliI0dAI.2/itag/95/sq/840725/goap/lmt%3D95/govp/lmt%3D95/dur/5.000/file/seg.ts")

      expect(Invidious::HttpServer::Utils.redirect_request_target(location)).to eq("/videoplayback/id/iLNXliI0dAI.2/itag/95/sq/840725/goap/lmt%3D95/govp/lmt%3D95/dur/5.000/file/seg.ts")
    end
  end
end
