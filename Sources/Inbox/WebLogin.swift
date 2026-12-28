import SwiftUI
import WebKit

@MainActor final class WebLogin: NSObject, WKNavigationDelegate {
  let view: WKWebView
  let host: String
  init(_ p: String) {
    host =
      ["facebook.com", "messenger.com"].contains(p)
      ? p : p == "X" ? "x.com" : p == "Instagram" ? "instagram.com" : "linkedin.com"
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    view = WKWebView(frame: .zero, configuration: config)
    super.init()
    view.navigationDelegate = self
    reload()
  }
  func reload() {
    let link: String
    if host == "facebook.com" {
      link = "https://www.facebook.com/"
    } else if host == "messenger.com" {
      link = "https://www.messenger.com/?no_redirect=true"
    } else {
      link =
        host == "x.com"
        ? "https://x.com/i/flow/login"
        : host == "instagram.com"
          ? "https://www.instagram.com/accounts/login/" : "https://www.linkedin.com/login/"
    }
    view.load(URLRequest(url: URL(string: link)!))
  }
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    guard let url = action.request.url, url.scheme == "https", let h = url.host,
      url.port == nil || url.port == 443, h == host || h.hasSuffix("." + host)
    else { return .cancel }
    return .allow
  }
  // Only this user's explicit Connect action is allowed to finish sign-in.
  func verifiedSession() async -> [String: String]? {
    guard !view.isLoading, let url = view.url, url.scheme == "https", let h = url.host,
      [host, "www." + host].contains(h),
      !["/checkpoint", "/challenge", "/accounts/login/two_factor", "/consent"].contains(where: {
        url.path.hasPrefix($0)
      })
    else { return nil }
    if ["facebook.com", "messenger.com"].contains(host) {
      guard !view.isLoading,
        !["/login", "/recover", "/two_step_verification", "/auth_platform", "/confirm"].contains(
          where: { url.path.hasPrefix($0) })
      else { return nil }
      var result = [String: String]()
      for cookie in await view.configuration.websiteDataStore.httpCookieStore.allCookies()
      where [host, "." + host, "www." + host].contains(cookie.domain) && cookie.isSecure
        && cookie.path == "/"
        && ["xs", "c_user", "datr"].contains(cookie.name) && !cookie.value.isEmpty
      {
        result[cookie.name] = cookie.value
      }
      return result.count == 3 ? result : nil
    }
    if host == "x.com" {
      guard !view.isLoading, url.host == "x.com",
        !["/account/access", "/login", "/i/flow", "/i/oauth", "/logout"].contains(where: {
          url.path.hasPrefix($0)
        })
      else { return nil }
      var result = [String: String]()
      for cookie in await view.configuration.websiteDataStore.httpCookieStore.allCookies()
      where ["x.com", ".x.com"].contains(cookie.domain) && cookie.isSecure && cookie.path == "/"
        && ["auth_token", "ct0"].contains(cookie.name) && !cookie.value.isEmpty
      {
        result[cookie.name] = cookie.value
      }
      return result.count == 2 ? result : nil
    }
    let ig = host == "instagram.com"
    let required = ig ? ["ds_user_id", "sessionid", "csrftoken"] : ["li_at", "JSESSIONID"]
    let names =
      required
      + (ig
        ? ["mid", "ig_did", "rur", "shbid", "shbts"]
        : ["liap", "bcookie", "bscookie", "lidc", "lang"])
    var result = [String: String]()
    for cookie in await view.configuration.websiteDataStore.httpCookieStore.allCookies()
    where [host, "." + host, "www." + host].contains(cookie.domain) && names.contains(cookie.name)
      && !cookie.value.isEmpty
    {
      result[cookie.name] = cookie.value
    }
    return required.allSatisfy { result[$0] != nil } ? result : nil
  }
}

struct LoginPage: NSViewRepresentable {
  var web: WebLogin
  func makeNSView(context: Context) -> WKWebView { web.view }
  func updateNSView(_ nsView: WKWebView, context: Context) {}
}
