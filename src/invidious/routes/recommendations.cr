{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Recommendations
  extend self

  def diagnostics(env)
    locale = env.get("preferences").as(Preferences).locale
    user = env.get? "user"

    unless user
      return env.redirect "/login?referer=#{URI.encode_path_segment(env.request.resource)}"
    end

    user = user.as(User)
    diagnostics = Invidious::Recommendations.diagnostics(user)
    cached_items = diagnostics.cached.try(&.items) || [] of Invidious::Recommendations::Video
    top_items = cached_items.first(12)

    templated "user/recommendation_diagnostics"
  end

  def update_feedback(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/feed/for_you")

    redirect = env.params.query["redirect"]?
    redirect ||= "true"
    redirect = redirect == "true"

    if !user
      return redirect ? env.redirect(referer) : Errors.error_json(403, "No such user")
    end

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return redirect ? Errors.error_template(400, ex) : Errors.error_json(400, ex)
    end

    previous_action = ""
    case action = env.params.query["action"]?
    when "visible"
      ids = (env.params.body["ids"]? || "").split(',')
      return Errors.error_json(400, "Invalid video IDs.") unless ids.size <= 50 && ids.all? { |id| validate_video_id(id) }
      if user.preferences.use_watch_history_for_recommendations
        Invidious::Database::RecommendationImpressions.visible(user.email, ids.uniq)
      end
    when "ignore_watch", "use_watch", "less_like", "undo_less"
      id = env.params.query["id"]?
      return Errors.error_json(400, "Invalid video id.") unless id && validate_video_id(id)
      watch = {"ignore_watch", "use_watch"}.includes?(action)
      enabled = {"ignore_watch", "less_like"}.includes?(action)
      Invidious::Database::RecommendationFeedback.set_video_preference(user.email, id, watch ? "ignore" : "less", enabled)
      Invidious::Database::RecommendationCaches.forget_generations(user.email) if watch
    when "record_watch"
      video_id = env.params.query["id"]?
      return Errors.error_json(400, "Missing video id.") if video_id.nil?
      return Errors.error_json(400, "Invalid video id.") unless validate_video_id(video_id)

      video = Invidious::Database::Videos.select(video_id) || get_playable_video(video_id, region: user.preferences.region)
      # Older player tabs and API clients report a qualifying watch without
      # progress. Preserve that signal with neutral weight during the upgrade.
      progress = env.params.body["watched_seconds"]?
      seconds = progress.try(&.to_i?) || 0
      seconds = seconds.clamp(0, video.length_seconds.clamp(0, 604800))
      threshold = {60, {15, (video.length_seconds * 0.2).to_i}.max}.min
      return Errors.error_json(400, "Insufficient playback time.") if progress && seconds < threshold
      if Invidious::Recommendations.record_watch(user, video, user.preferences, seconds) == :failed
        return Errors.error_json(503, "Unable to save watch progress.")
      end
    when "hide_video"
      video_id = env.params.query["id"]?
      return Errors.error_json(400, "Missing video id.") if video_id.nil?
      return Errors.error_json(400, "Invalid video id.") unless validate_video_id(video_id)

      Invidious::Database::RecommendationFeedback.set_hidden_video(user.email, video_id)
    when "unhide_video"
      video_id = env.params.query["id"]?
      return Errors.error_json(400, "Missing video id.") if video_id.nil?
      return Errors.error_json(400, "Invalid video id.") unless validate_video_id(video_id)

      Invidious::Database::RecommendationFeedback.unset_hidden_video(user.email, video_id)
    when "block_channel", "demote_channel", "boost_channel", "reset_channel", "restore_channel"
      ucid = env.params.query["ucid"]?
      return Errors.error_json(400, "Missing channel id.") if ucid.nil?
      return Errors.error_json(400, "Invalid channel id.") unless Invidious::Recommendations.valid_channel_id?(ucid)
      previous_action = Invidious::Database::RecommendationFeedback.select(user.email)
        .find { |entry| entry.target_type == "channel" && entry.target_id == ucid }.try(&.action) || ""
      preference = case action
                   when "block_channel"   then "block"
                   when "demote_channel"  then "demote"
                   when "boost_channel"   then "boost"
                   when "restore_channel" then env.params.query["preference"]? || ""
                   else                        ""
                   end
      return Errors.error_json(400, "Invalid channel preference.") unless {"", "block", "boost", "demote"}.includes?(preference)
      if preference.empty?
        Invidious::Database::RecommendationFeedback.clear_channel_preference(user.email, ucid)
      else
        Invidious::Database::RecommendationFeedback.set_channel_preference(user.email, ucid, preference)
      end
    else
      return Errors.error_json(400, "Unsupported action #{action}")
    end

    Invidious::Database::RecommendationCaches.delete(user.email) unless {"visible", "record_watch"}.includes?(action)

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      {previousAction: previous_action}.to_json
    end
  end
end
