module Invidious::Routes::Subscriptions
  def self.toggle_subscription(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/")

    redirect = env.params.query["redirect"]?
    redirect ||= "true"
    redirect = redirect == "true"

    if !user
      if redirect
        return env.redirect referer
      else
        return Errors.error_json(403, "No such user")
      end
    end

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      if redirect
        return Errors.error_template(400, ex)
      else
        return Errors.error_json(400, ex)
      end
    end

    channel_id = env.params.query["c"]?
    channel_id ||= ""

    case action = env.params.query["action"]?
    when "create_subscription_to_channel", "add_must_watch"
      begin
        subscribed = user.subscriptions.includes?(channel_id)
        Invidious::Channels::Channels.get_channel(channel_id) unless subscribed
        if action == "add_must_watch"
          Invidious::Database::SubscriptionGroups.add_must_watch(user, channel_id)
        elsif !subscribed
          Invidious::Database::Users.subscribe_channel(user, channel_id)
        end
      rescue ex
        if redirect
          return Errors.error_template(500, ex)
        else
          return Errors.error_json(500, ex)
        end
      end
    when "remove_must_watch"
      Invidious::Database::SubscriptionGroups.remove_channel(user.email, Invidious::Database::SubscriptionGroups::MUST_WATCH, channel_id)
    when "remove_subscriptions"
      Invidious::Database::Users.unsubscribe_channel(user, channel_id)
    else
      return Errors.error_json(400, "Unsupported action #{action}")
    end

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      "{}"
    end
  end

  def self.subscription_manager(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    if !user
      return env.redirect referer
    end

    user = user.as(User)
    sid = sid.as(String)

    action_takeout = env.params.query["action_takeout"]?.try &.to_i?
    action_takeout ||= 0
    action_takeout = action_takeout == 1

    format = env.params.query["format"]?
    format ||= "rss"

    subscriptions = Invidious::Database::Channels.select(user.subscriptions)
    subscriptions.sort_by!(&.author.downcase)

    if action_takeout
      if format == "json"
        env.response.content_type = "application/json"
        env.response.headers["content-disposition"] = "attachment"

        return Invidious::User::Export.to_invidious(user)
      else
        env.response.content_type = "application/xml"
        env.response.headers["content-disposition"] = "attachment"
        export = XML.build do |xml|
          xml.element("opml", version: "1.1") do
            xml.element("body") do
              if format == "newpipe"
                title = "YouTube Subscriptions"
              else
                title = "Invidious Subscriptions"
              end

              xml.element("outline", text: title, title: title) do
                subscriptions.each do |channel|
                  if format == "newpipe"
                    xml_url = "https://www.youtube.com/feeds/videos.xml?channel_id=#{channel.id}"
                  else
                    xml_url = "#{HOST_URL}/feed/channel/#{channel.id}"
                  end

                  xml.element("outline", text: channel.author, title: channel.author,
                    "type": "rss", xmlUrl: xml_url)
                end
              end
            end
          end
        end

        return export.gsub(%(<?xml version="1.0"?>\n), "")
      end
    end

    groups = Invidious::Database::SubscriptionGroups.list(user.email)
    templated "user/subscription_manager"
  end

  def self.groups(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect referer if !user
    user = user.as(User)

    groups = Invidious::Database::SubscriptionGroups.list(user.email)
    subscriptions = Invidious::Database::Channels.select(user.subscriptions)
    subscriptions.sort_by!(&.author.downcase)

    templated "user/subscription_groups"
  end

  def self.groups_ajax(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"

    if !user
      return Errors.error_json(403, "No such user")
    end

    user = user.as(User)
    sid = sid.as(String)

    token = env.params.body["csrf_token"]?
    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return Errors.error_template(400, ex)
    end

    action = env.params.query["action"]? || env.params.body["action"]?
    name = env.params.body["name"]?.to_s.strip
    ucid = env.params.body["ucid"]?.to_s.strip

    case action
    when "save_must_watch"
      Invidious::Database::SubscriptionGroups.save_must_watch(user, env.params.body.fetch_all("channel"))
      return env.redirect "/feed/must_watch"
    when "create"
      Invidious::Database::SubscriptionGroups.create(user.email, name) if !name.empty?
    when "delete"
      Invidious::Database::SubscriptionGroups.delete(user.email, name) if !name.empty?
    when "add_channel"
      if !name.empty? && !ucid.empty?
        Invidious::Database::SubscriptionGroups.add_channel(user.email, name, ucid)
      end
    when "remove_channel"
      if !name.empty? && !ucid.empty?
        Invidious::Database::SubscriptionGroups.remove_channel(user.email, name, ucid)
      end
    else
      return Errors.error_template(400, "Unsupported action #{action}")
    end

    env.redirect "/subscription_groups"
  end
end
