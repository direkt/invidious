require "uri"

module Invidious::Frontend::Pagination
  extend self

  private def page_link(str : String::Builder, locale : String?, url : String, label : String, *, forward : Bool)
    str << %(<a href=") << url << %(" class="pure-button pure-button-secondary">)
    if forward != I18n.locale_is_rtl?(locale)
      str << I18n.translate(locale, label)
      str << "&nbsp;&nbsp;"
      str << %(<i class="icon ion-ios-arrow-forward"></i>)
    else
      str << %(<i class="icon ion-ios-arrow-back"></i>)
      str << "&nbsp;&nbsp;"
      str << I18n.translate(locale, label)
    end
    str << "</a>"
  end

  def nav_numeric(locale : String?, *, base_url : String | URI, current_page : Int, show_next : Bool = true, next_page : Int? = nil)
    return String.build do |str|
      str << %(<div class="h-box">\n)
      str << %(<div class="page-nav-container flexible">\n)

      str << %(<div class="page-prev-container flex-left">)

      if current_page > 1
        params_prev = URI::Params{"page" => (current_page - 1).to_s}
        url_prev = HttpServer::Utils.add_params_to_url(base_url, params_prev)

        page_link(str, locale, url_prev.to_s, "Previous page", forward: false)
      end

      str << %(</div>\n)
      str << %(<div class="page-next-container flex-right">)

      if show_next
        params_next = URI::Params{"page" => (next_page || current_page + 1).to_s}
        url_next = HttpServer::Utils.add_params_to_url(base_url, params_next)

        page_link(str, locale, url_next.to_s, "Next page", forward: true)
      end

      str << %(</div>\n)

      str << %(</div>\n)
      str << %(</div>\n\n)
    end
  end

  def nav_ctoken(locale : String?, *, base_url : String | URI, ctoken : String?, first_page : Bool, params : URI::Params)
    return String.build do |str|
      str << %(<div class="h-box">\n)
      str << %(<div class="page-nav-container flexible">\n)

      str << %(<div class="page-prev-container flex-left">)

      if !first_page
        page_link(str, locale, base_url.to_s, "First page", forward: false)
      end

      str << %(</div>\n)

      str << %(<div class="page-next-container flex-right">)

      if !ctoken.nil?
        params["continuation"] = ctoken
        url_next = HttpServer::Utils.add_params_to_url(base_url, params)

        page_link(str, locale, url_next.to_s, "Next page", forward: true)
      end

      str << %(</div>\n)

      str << %(</div>\n)
      str << %(</div>\n\n)
    end
  end
end
