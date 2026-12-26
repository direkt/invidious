require "json"

module Invidious::JSONify::APIv1
  extend self

  def author_thumbnails(json : JSON::Builder, url : String)
    json.field "authorThumbnails" do
      json.array do
        {32, 48, 76, 100, 176, 512}.each do |quality|
          json.object do
            json.field "url", url.gsub(/=s\d+/, "=s#{quality}")
            json.field "width", quality
            json.field "height", quality
          end
        end
      end
    end
  end

  def thumbnails(json : JSON::Builder, id : String)
    json.array do
      build_thumbnails(id).each do |thumbnail|
        json.object do
          json.field "quality", thumbnail[:name]
          json.field "url", "#{thumbnail[:host]}/vi/#{id}/#{thumbnail["url"]}.jpg"
          json.field "width", thumbnail[:width]
          json.field "height", thumbnail[:height]
        end
      end
    end
  end
end
