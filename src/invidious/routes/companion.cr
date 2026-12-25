module Invidious::Routes::Companion
  extend self

  # GET /companion
  def get_companion(env)
    url = make_url(env)
    proxy_companion(env, "GET", url)
  end

  # POST /companion
  def post_companion(env)
    url = make_url(env)
    proxy_companion(env, "POST", url)
  end

  # OPTIONS /companion
  def options_companion(env)
    url = make_url(env)
    proxy_companion(env, "OPTIONS", url)
  end

  private def make_url(env)
    url = env.request.path
    if env.request.query
      url += "?#{env.request.query}"
    end
    url
  end

  private def proxy_companion(env, method, url)
    started = false
    begin
      COMPANION_POOL.client do |wrapper|
        wrapper.client.exec(method, url, env.request.headers, (env.request.body if method == "POST")) do |resp|
          env.response.status_code = resp.status_code
          resp.headers.each do |key, value|
            env.response.headers[key] = value
          end

          # If the companion's upstream fetch fails, its body ends before the forwarded
          # Content-Length. IO.copy treats that as a normal EOF, so on a keep-alive
          # connection the browser would wait forever for the missing bytes. Closing
          # the connection after each media response makes a short body fail instantly.
          env.response.headers["Connection"] = "close" if env.request.path.ends_with?("/videoplayback")

          started = true
          return IO.copy resp.body_io, env.response
        end
      end
    rescue
      # Part of the body may already be sent: an error can't be appended to it
      return if started

      env.response.headers.clear
      return Errors.error_json(502, "Couldn't proxy request to Invidious Companion.")
    end
  end
end
