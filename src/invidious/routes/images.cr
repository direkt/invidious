module Invidious::Routes::Images
  private COVER_THUMBNAIL_NAMES         = ["maxres", "maxresdefault", "sddefault", "hqdefault", "mqdefault", "default"] of String
  private MISSING_THUMBNAIL_PLACEHOLDER = <<-SVG
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 180" width="320" height="180" preserveAspectRatio="none" role="img" aria-label="Thumbnail unavailable">
      <rect width="320" height="180" fill="#e5e7eb"/>
      <rect x="1.5" y="1.5" width="317" height="177" rx="10" fill="none" stroke="#9ca3af" stroke-width="3" stroke-dasharray="8 7"/>
      <path d="M132 66v48l42-24z" fill="#6b7280"/>
    </svg>
    SVG

  # Avatars, banners and other large image assets.
  def self.ggpht(env)
    url = env.request.path.lchop("/ggpht")

    headers = HTTP::Headers.new

    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    begin
      GGPHT_POOL.client &.get(url, headers) do |resp|
        return self.proxy_image(env, resp)
      end
    rescue
    end
  end

  def self.options_storyboard(env)
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.response.headers["Access-Control-Allow-Methods"] = "GET, OPTIONS"
    env.response.headers["Access-Control-Allow-Headers"] = "Content-Type, Range"
  end

  def self.get_storyboard(env)
    authority = env.params.url["authority"]
    id = env.params.url["id"]
    storyboard = env.params.url["storyboard"]
    index = env.params.url["index"]

    url = "/sb/#{id}/#{storyboard}/#{index}?#{env.params.query}"

    headers = HTTP::Headers.new

    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    begin
      get_ytimg_pool(authority).client &.get(url, headers) do |resp|
        env.response.headers["Connection"] = "close"
        return self.proxy_image(env, resp)
      end
    rescue
    end
  end

  # ??? maybe also for storyboards?
  def self.s_p_image(env, authority = "i9")
    id = env.params.url["id"]
    name = env.params.url["name"]
    url = env.request.resource

    headers = HTTP::Headers.new

    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    begin
      get_ytimg_pool(authority).client &.get(url, headers) do |resp|
        return self.proxy_image(env, resp)
      end
    rescue
    end
  end

  # Both pl_c and tvfilm_banner use the same logic used in s_p_image(env)
  # just with a different authority ("i").
  def self.pl_c_image(env)
    self.s_p_image(env, "i")
  end

  def self.tvfilm_banner_image(env)
    self.s_p_image(env, "i")
  end

  def self.yts_image(env)
    headers = HTTP::Headers.new
    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    begin
      YT_POOL.client &.get(env.request.resource, headers) do |response|
        env.response.status_code = response.status_code
        response.headers.each do |key, value|
          if !RESPONSE_HEADERS_BLACKLIST.includes?(key.downcase)
            env.response.headers[key] = value
          end
        end

        env.response.headers["Access-Control-Allow-Origin"] = "*"

        if response.status_code >= 300 && response.status_code != 404
          env.response.headers.delete("Transfer-Encoding")
          break
        end

        Invidious::Helpers.proxy_file(response, env)
      end
    rescue
    end
  end

  def self.thumbnails(env)
    id = env.params.url["id"]
    name = env.params.url["name"]

    headers = HTTP::Headers.new

    REQUEST_HEADERS_WHITELIST.each do |header|
      if env.request.headers[header]?
        headers[header] = env.request.headers[header]
      end
    end

    begin
      fallback_names = thumbnail_fallback_names(name)
      fallback_names.each_with_index do |thumbnail_name, index|
        url = "/vi/#{id}/#{thumbnail_name}"

        get_ytimg_pool("i").client &.get(url, headers) do |resp|
          next if resp.status_code == 404 && index < fallback_names.size - 1
          return self.missing_thumbnail(env) if resp.status_code == 404 && fallback_names.size > 1

          return self.proxy_image(env, resp)
        end
      end
    rescue
    end
  end

  private def self.thumbnail_fallback_names(name : String) : Array(String)
    return [name] of String unless name.ends_with?(".jpg")

    requested_name = name.rchop(".jpg")
    requested_index = COVER_THUMBNAIL_NAMES.index(requested_name)
    return [name] of String unless requested_index

    fallbacks = [name]

    if requested_index > 0
      COVER_THUMBNAIL_NAMES[0, requested_index].reverse_each do |thumbnail_name|
        fallbacks << "#{thumbnail_name}.jpg"
      end
    end

    remaining = COVER_THUMBNAIL_NAMES.size - requested_index - 1
    if remaining > 0
      COVER_THUMBNAIL_NAMES[requested_index + 1, remaining].each do |thumbnail_name|
        fallbacks << "#{thumbnail_name}.jpg"
      end
    end

    fallbacks
  end

  private def self.missing_thumbnail(env)
    env.response.status_code = 200
    env.response.content_type = "image/svg+xml"
    env.response.headers["Access-Control-Allow-Origin"] = "*"
    env.response.headers["Cache-Control"] = "public, max-age=7200"
    env.response.print MISSING_THUMBNAIL_PLACEHOLDER
  end

  private def self.proxy_image(env, response)
    env.response.status_code = response.status_code
    response.headers.each do |key, value|
      if !RESPONSE_HEADERS_BLACKLIST.includes?(key.downcase)
        env.response.headers[key] = value
      end
    end

    env.response.headers["Access-Control-Allow-Origin"] = "*"

    return Invidious::Helpers.proxy_file(response, env)
  end
end
