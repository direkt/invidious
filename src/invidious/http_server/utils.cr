require "uri"

module Invidious::HttpServer
  module Utils
    extend self

    def valid_video_playback_host?(host : String) : Bool
      /\A[a-zA-Z0-9_-]+\.(?:googlevideo|c\.youtube)\.com\z/i.matches?(host)
    end

    # Internal follow-up requests to YouTube should use the redirect target
    # verbatim. Proxy-only params such as `host=` are for browser-facing URLs
    # and break signed path-style HLS segment URLs.
    def redirect_request_target(raw_url : String) : String
      redirect_request_target(URI.parse(raw_url))
    end

    def redirect_request_target(raw_url : URI) : String
      raw_url.request_target
    end

    def proxy_video_url(raw_url : String, *, region : String? = nil, absolute : Bool = false)
      url = URI.parse(raw_url)

      # Add some URL parameters
      params = url.query_params
      params["host"] = url.host.not_nil! # Should never be nil, in theory
      params["region"] = region if !region.nil?
      url.query_params = params

      if absolute
        return "#{HOST_URL}#{url.request_target}"
      else
        return url.request_target
      end
    end

    def add_params_to_url(url : String | URI, params : URI::Params) : URI
      url = URI.parse(url) if url.is_a?(String)

      url_query = url.query || ""

      # Append the parameters
      url.query = String.build do |str|
        if !url_query.empty?
          str << url_query
          str << '&'
        end

        str << params
      end

      return url
    end
  end
end
