require "file_utils"
require "spectator"
require "../../../src/invidious/helpers/build_info"

Spectator.describe Invidious::BuildInfo do
  let(dir) { File.join(Dir.tempdir, "invidious-build-info-#{Random::Secure.hex(6)}") }

  before_each { Dir.mkdir_p(File.join(dir, "js")) }
  after_each { FileUtils.rm_r(dir) }

  describe ".load" do
    it "reads the git fields, including an empty tag" do
      path = File.join(dir, "build_info.txt")
      File.write(path, "branch=feature/a=b\ncommit=abc1234\nversion=2026.12.25\ntag=\n")

      expect(Invidious::BuildInfo.load(path)).to eq({
        "branch" => "feature/a=b", "commit" => "abc1234", "version" => "2026.12.25", "tag" => "",
      })
    end

    it "names the fields that are missing" do
      path = File.join(dir, "build_info.txt")
      File.write(path, "branch=master\ncommit=abc1234\n")

      expect { Invidious::BuildInfo.load(path) }.to raise_error(/missing: version, tag/)
    end
  end

  describe ".asset_version" do
    it "changes only when a file's name or content changes" do
      file = File.join(dir, "js", "a.js")
      File.write(file, "one")
      original = Invidious::BuildInfo.asset_version(dir)

      File.touch(file, Time.utc(2020, 1, 1))
      expect(Invidious::BuildInfo.asset_version(dir)).to eq(original)

      File.write(file, "two")
      edited = Invidious::BuildInfo.asset_version(dir)
      expect(edited).not_to eq(original)

      File.rename(file, File.join(dir, "js", "b.js"))
      expect(Invidious::BuildInfo.asset_version(dir)).not_to eq(edited)
    end
  end

  describe ".licensed_scripts" do
    it "lists only Invidious' own scripts" do
      Dir.mkdir_p(File.join(dir, "videojs", "video.js"))
      {"js/watch.js", "js/embed.js", "js/sse.js", "videojs/video.js/video.js"}.each do |path|
        File.write(File.join(dir, path), "")
      end

      expect(Invidious::BuildInfo.licensed_scripts(dir)).to eq(["js/embed.js", "js/watch.js"])
    end
  end

  describe ".sabr_scripts" do
    it "lists the SABR libraries separately, with their version" do
      Dir.mkdir_p(File.join(dir, "js", "sabr", "googlevideo"))
      File.write(File.join(dir, "js", "sabr", "googlevideo", "googlevideo.js"), "")
      File.write(File.join(dir, "js", "sabr", "googlevideo", "versions.yml"), "version: 5.2.0")

      expect(Invidious::BuildInfo.licensed_scripts(dir)).to be_empty

      script = Invidious::BuildInfo.sabr_scripts(dir).first
      expect(script.path).to eq("js/sabr/googlevideo/googlevideo.js")
      expect(script.licence).to eq("MIT")
      expect(script.source).to eq("https://www.npmjs.com/package/googlevideo/v/5.2.0")
    end
  end
end
