require "digest/sha256"
require "yaml"

# Build metadata that is looked up at startup rather than compiled in, so that
# changing an asset or making a commit doesn't require recompiling Invidious.
module Invidious::BuildInfo
  extend self

  GIT_FIELDS = {"branch", "commit", "version", "tag"}

  # Reads the `key=value` lines written by the Dockerfile.
  def load(path : String) : Hash(String, String)
    info = File.read_lines(path).to_h do |line|
      key, _, value = line.partition('=')
      {key, value.strip}
    end

    missing = GIT_FIELDS.reject { |field| info.has_key?(field) }
    raise "#{path} is missing: #{missing.join(", ")}" if !missing.empty?

    info
  end

  # Fingerprint of every file in `assets_dir`, used to version asset URLs.
  def asset_version(assets_dir : String) : String
    digest = Digest::SHA256.new

    Dir.glob("#{assets_dir}/**/*").select { |file| File.file?(file) }.sort!.each do |file|
      digest.update(file.lchop("#{assets_dir}/"))
      digest.update("\0")
      digest.update(Digest::SHA256.hexdigest(File.read(file)))
      digest.update("\n")
    end

    digest.final.hexstring[0, 12]
  end

  # These have their own rows in licenses.ecr.
  THIRD_PARTY_SCRIPTS = {"sse.js", "silvermine-videojs-quality-selector.min.js", "videojs-youtube-annotations.min.js"}

  # Paths of Invidious' own scripts, for the JavaScript license page.
  def licensed_scripts(assets_dir : String) : Array(String)
    Dir.glob("#{assets_dir}/**/*.js")
      .map(&.lchop("#{assets_dir}/"))
      .reject { |path| path.starts_with?("videojs/") || path.starts_with?("js/sabr/") || THIRD_PARTY_SCRIPTS.includes?(File.basename(path)) }
      .sort!
  end

  # Third-party libraries of the SABR player, fetched into js/sabr/<package>/
  # by scripts/fetch-sabr-dependencies.cr: name => {licence, licence link}
  SABR_LIBRARIES = {
    "bgutils-js"   => {"MIT", "https://opensource.org/licenses/MIT"},
    "googlevideo"  => {"MIT", "https://opensource.org/licenses/MIT"},
    "shaka-player" => {"Apache-2.0", "https://www.apache.org/licenses/LICENSE-2.0"},
    "youtubei.js"  => {"MIT", "https://opensource.org/licenses/MIT"},
  }

  record ThirdPartyScript, path : String, licence : String, licence_link : String, source : String

  # Scripts of the SABR player's libraries, for the JavaScript license page.
  def sabr_scripts(assets_dir : String) : Array(ThirdPartyScript)
    SABR_LIBRARIES.flat_map do |name, (licence, licence_link)|
      directory = "#{assets_dir}/js/sabr/#{name}"
      versions = "#{directory}/versions.yml"
      version = YAML.parse(File.read(versions))["version"]?.try(&.as_s?) if File.exists?(versions)
      source = "https://www.npmjs.com/package/#{name}"
      source += "/v/#{version}" if version

      Dir.glob("#{directory}/**/*.js").select { |file| File.file?(file) }.sort!.map do |file|
        ThirdPartyScript.new(file.lchop("#{assets_dir}/"), licence, licence_link, source)
      end
    end
  end
end
