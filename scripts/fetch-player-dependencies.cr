require "http"
require "file_utils"
require "digest/sha1"
require "yaml"
require "option_parser"
require "colorize"

# Taken from https://crystal-lang.org/api/1.1.1/OptionParser.html
minified = false
OptionParser.parse do |parser|
  parser.banner = "Usage: Fetch VideoJS dependencies [arguments]"
  parser.on("-m", "--minified", "Use minified versions of VideoJS dependencies (performance and bandwidth benefit)") { minified = true }

  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit
  end

  parser.invalid_option do |flag|
    STDERR.puts "ERROR: #{flag} is not a valid option."
    STDERR.puts parser
    exit(1)
  end
end

required_dependencies = File.open("videojs-dependencies.yml") do |file|
  YAML.parse(file).as_h
end

def update_versions_yaml(required_dependencies, minified, dep_name)
  File.open("assets/videojs/#{dep_name}/versions.yml", "w") do |io|
    YAML.build(io) do |builder|
      builder.mapping do
        builder.scalar "version"
        builder.scalar "#{required_dependencies[dep_name]["version"]}"

        builder.scalar "minified"
        builder.scalar minified
      end
    end
  end
end

# The first step is to check which dependencies we'll need to install.
# If the version we have requested in `videojs-dependencies.yml` is the
# same as what we've installed, we shouldn't do anything. Likewise, if it's
# different or the requested dependency just isn't present, then it needs to be
# installed.

def script_name(dep)
  dep == "video.js" ? "video" : dep
end

def installed?(path, dep, version, minified)
  marker = "#{path}/versions.yml"
  return false unless File.file?(marker) && File.file?("#{path}/#{script_name(dep)}.js")

  config = YAML.parse(File.read(marker)).as_h?
  config && config["version"]? == version && config["minified"]? == minified
rescue YAML::ParseException
  false
end

dependencies_to_install = [] of String

required_dependencies.keys.each do |dep|
  dep = dep.to_s
  path = "assets/videojs/#{dep}"
  next if installed?(path, dep, required_dependencies[dep]["version"], minified)

  Dir.mkdir_p(path)
  dependencies_to_install << dep
end

tmp_dir_path = File.tempname("invidious-videojs")
Dir.mkdir(tmp_dir_path)
at_exit { FileUtils.rm_rf(tmp_dir_path) }

channel = Channel(String | Exception).new

dependencies_to_install.each do |dep|
  spawn do
    dep_name = dep
    download_path = "#{tmp_dir_path}/#{dep}"
    dest_path = "assets/videojs/#{dep}"

    HTTP::Client.get("https://registry.npmjs.org/#{dep}/-/#{dep}-#{required_dependencies[dep]["version"]}.tgz") do |response|
      raise "Download for #{dep} failed (#{response.status_code})" unless response.status_code == 200
      Dir.mkdir(download_path)
      data = response.body_io.gets_to_end
      File.write("#{download_path}/package.tgz", data)

      # https://github.com/iv-org/invidious/pull/2397#issuecomment-922375908
      if Digest::SHA1.hexdigest(data) != required_dependencies[dep]["shasum"]
        raise Exception.new("Checksum for '#{dep}' failed")
      end
    end

    # Unless we install an external dependency, crystal provides no way of extracting a tarball.
    # Thus we'll go ahead and call a system command.
    unless Process.run("tar", ["-xzf", "#{download_path}/package.tgz", "-C", download_path]).success?
      raise "Extraction for #{dep} failed"
    end

    # Invalidate the marker until every required file has been copied.
    File.delete?("#{dest_path}/versions.yml")
    Dir.glob("#{dest_path}/*.js", "#{dest_path}/*.css") { |path| File.delete(path) }
    dep = script_name(dep)

    # This dep nests everything under an additional JS or CSS folder
    if dep == "silvermine-videojs-quality-selector"
      js_path = "js/"

      # It also stores their quality selector as `quality-selector.css`
      File.copy("#{download_path}/package/dist/css/quality-selector.css", "#{dest_path}/quality-selector.css")
    else
      js_path = ""
    end

    if minified && File.exists?("#{download_path}/package/dist/#{js_path}#{dep}.min.js")
      File.copy("#{download_path}/package/dist/#{js_path}#{dep}.min.js", "#{dest_path}/#{dep}.js")
    else
      File.copy("#{download_path}/package/dist/#{js_path}#{dep}.js", "#{dest_path}/#{dep}.js")
    end

    # Fetch CSS which isn't guaranteed to exist
    #
    # Also, video JS changes structure here once again...
    dep = "video-js" if dep == "video"

    # VideoJS marker uses a dot on the CSS files.
    dep = "videojs.markers" if dep == "videojs-markers"

    if File.exists?("#{download_path}/package/dist/#{dep}.css")
      if minified && File.exists?("#{download_path}/package/dist/#{dep}.min.css")
        File.copy("#{download_path}/package/dist/#{dep}.min.css", "#{dest_path}/#{dep}.css")
      else
        File.copy("#{download_path}/package/dist/#{dep}.css", "#{dest_path}/#{dep}.css")
      end
    end

    update_versions_yaml(required_dependencies, minified, dep_name)

    channel.send(dep_name)
  rescue ex
    channel.send(ex)
  end
end

if dependencies_to_install.empty?
  puts "#{"Player".colorize(:blue)} #{"dependencies".colorize(:green)} are satisfied"
else
  puts "#{"Resolving".colorize(:green)} #{"player".colorize(:blue)} dependencies"
  dependencies_to_install.size.times do
    result = channel.receive

    if result.is_a? Exception
      raise result
    end

    puts "#{"Fetched".colorize(:green)} #{result.colorize(:blue)}"
  end
end
