module Invidious::Routes::Notifications
  def self.modify(env)
    user = env.get? "user"
    referer = get_referer(env, "/")

    redirect = env.params.query["redirect"]?
    redirect ||= "false"
    redirect = redirect == "true"

    if !user
      if redirect
        return env.redirect referer
      else
        return Errors.error_json(403, "No such user")
      end
    end

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      "{}"
    end
  end
end
