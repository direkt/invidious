module Invidious::Search::Processors
  extend self

  # Regular search (`/search` endpoint)
  def regular(query : Query) : Array(SearchItem)
    search_params = query.filters.to_yt_params(page: query.page)

    client_config = YoutubeAPI::ClientConfig.new(region: query.region)
    initial_data = YoutubeAPI.search(query.text, search_params, client_config: client_config)

    items, continuation = extract_items(initial_data)
    query.has_next_page = !continuation.nil?
    items.reject!(Category)
    items.reject! { |item| item.is_a?(SearchVideo) && short_form_video?(item) }
    return items
  end

  # Search a youtube channel
  # TODO: clean code, and rely more on YoutubeAPI
  def channel(query : Query) : Array(SearchItem)
    response = YT_POOL.client &.get("/channel/#{query.channel}")

    if response.status_code == 404
      response = YT_POOL.client &.get("/user/#{query.channel}")
      response = YT_POOL.client &.get("/c/#{query.channel}") if response.status_code == 404
      initial_data = Invidious::Helpers.extract_initial_data(response.body)
      ucid = initial_data.dig?("header", "c4TabbedHeaderRenderer", "channelId").try(&.as_s?)
      raise ChannelSearchException.new(query.channel) if !ucid
    else
      ucid = query.channel
    end

    continuation = Invidious::Search::CToken.produce_channel_search_continuation(ucid, query.text, query.page)
    response_json = YoutubeAPI.browse(continuation)

    items, continuation = extract_items(response_json, "", ucid)
    query.has_next_page = !continuation.nil?
    items.reject!(Category)
    items.reject! { |item| item.is_a?(SearchVideo) && short_form_video?(item) }
    return items
  end

  # Search inside of user subscriptions
  def subscriptions(query : Query, user : Invidious::User) : Array(ChannelVideo)
    videos = PG_DB.query_all(<<-SQL,
      SELECT * FROM #{Invidious::User::Users.subscription_videos_sql}
      WHERE (to_tsvector(title) || to_tsvector(author)) @@ plainto_tsquery($2)
        AND ucid = ANY($4)
      ORDER BY published DESC, id DESC
      LIMIT 20 OFFSET $3
      SQL
      user.preferences.shorts_threshold, query.text, pagination_offset(query.page, 20), user.subscriptions,
      as: ChannelVideo
    )

    query.has_next_page = videos.size >= 20
    return videos
  end
end
