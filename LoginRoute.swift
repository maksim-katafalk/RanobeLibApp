import Foundation

/// Shared by the WebKit delegate and the offline checks run on the build Mac.
struct LoginRoute {
    static let redirect = "https://ranobelib.me/ru/front/auth/oauth/callback"
    static let vkHosts: Set<String> = [
        "vk.com", "vk.ru", "m.vk.com", "m.vk.ru",
        "oauth.vk.com", "oauth.vk.ru", "id.vk.com", "id.vk.ru",
        "login.vk.com", "login.vk.ru", "id.vk.team"
    ]
    private static let serviceHosts: Set<String> = [
        "auth.lib.social", "lib.social", "ranobelib.me", "api.cdnlibs.org"
    ]

    enum Decision: Equatable {
        case allow
        case secure(URL)
        case code(String)
        case invalid
        case blocked
    }

    let state: String
    private(set) var stage = "Вход в LibSocial"
    private(set) var visitedVK = false
    private var automaticResume = false
    private var converted = Set<URL>()

    init(state: String) { self.state = state }

    mutating func note(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        if Self.vkHosts.contains(host) {
            visitedVK = true
            stage = "Вход через VK"
        } else if host == "auth.lib.social" {
            stage = visitedVK ? "Возврат из VK в LibSocial" : "Вход в LibSocial"
        } else if host == "ranobelib.me" {
            stage = "Возврат в RanobeLib"
        }
    }

    mutating func resumeAutomatically() -> Bool {
        guard visitedVK, !automaticResume else { return false }
        automaticResume = true
        return true
    }

    mutating func manualRetry() {
        converted.removeAll()
        automaticResume = true
    }

    /// Never show a query, path, OAuth value, or arbitrary text from a server.
    func diagnostic(_ url: URL?, code: Int) -> String {
        let host = url?.host?.lowercased() ?? ""
        let label = (Self.serviceHosts.contains(host) || Self.vkHosts.contains(host)) ? host : "домен не определён"
        return "\(stage) · \(label) · \(code)"
    }

    mutating func decide(_ url: URL, method: String = "GET") -> Decision {
        note(url)
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .blocked }
        let scheme = parts.scheme?.lowercased()
        let host = parts.host?.lowercased() ?? ""
        if scheme == "http" {
            // Only a new GET is allowed. Never copy a POST body, cookies or headers.
            guard method == "GET", parts.user == nil, parts.password == nil,
                  parts.port == nil || parts.port == 80 || parts.port == 443,
                  Self.serviceHosts.contains(host) || Self.vkHosts.contains(host)
            else { return .blocked }
            parts.scheme = "https"
            parts.port = nil
            guard let next = parts.url, next.host?.lowercased() == host,
                  converted.count < 5, converted.insert(next).inserted else { return .blocked }
            return .secure(next)
        }
        // The VK provider callback belongs to LibSocial and must finish in WebKit.
        // Consume only the exact HTTPS redirect registered for RanobeLib.
        guard scheme == "https", host == "ranobelib.me" else { return .allow }
        let query = parts.queryItems ?? []
        parts.query = nil
        parts.fragment = nil
        guard parts.string == Self.redirect else { return .allow }
        let states = query.filter { $0.name == "state" }
        let codes = query.filter { $0.name == "code" }
        guard method == "GET", states.count == 1, states.first?.value == state,
              codes.count == 1, let value = codes.first?.value, !value.isEmpty,
              !query.contains(where: { $0.name == "error" }) else { return .invalid }
        return .code(value)
    }
}

#if LOGIN_TESTS
@main enum LoginRouteChecks {
    static func main() {
        let callback = LoginRoute.redirect
        let testURL = "http://auth.lib.social/auth/oauth/callback/vkontakte?code=dummy%2B1&state=inner"
        let secure = URL(string: "https" + testURL.dropFirst(4))!
        var route = LoginRoute(state: "outer")
        var count = 0
        func check(_ condition: Bool, _ line: Int = #line) {
            precondition(condition, "Login route check failed on line \(line)")
            count += 1
        }
        func request(_ s: String, _ method: String = "GET") -> LoginRoute.Decision {
            route.decide(URL(string: s)!, method: method)
        }
        check(!route.resumeAutomatically())
        check(request("https://oauth.vk.com/authorize") == .allow)
        check(request(testURL) == .secure(secure))
        check(route.decide(secure) == .allow)
        check(route.diagnostic(secure, code: -1022) == "Возврат из VK в LibSocial · auth.lib.social · -1022")
        check(request(testURL) == .blocked)
        check(route.resumeAutomatically())
        check(!route.resumeAutomatically())
        route.manualRetry()
        check(request(testURL, "POST") == .blocked)
        check(request(testURL) == .secure(secure))
        check(request("http://auth.lib.social.example.org/") == .blocked)
        check(request("http://fake@auth.lib.social/") == .blocked)
        check(request("http://auth.lib.social:8123/") == .blocked)
        check(request("http://id.vk.com:80/signin") == .secure(URL(string: "https://id.vk.com/signin")!))
        check(request(callback + "?state=outer&code=ok%2B1") == .code("ok+1"))
        check(request(callback + "?state=inside&code=ok") == .invalid)
        check(request(callback + "?state=outer&state=outer&code=a") == .invalid)
        check(request(callback + "?state=outer&code=a&code=b") == .invalid)
        check(request(callback + "?state=outer&error=access_denied&code=x") == .invalid)
        check(request(callback + "?state=outer&code=") == .invalid)
        check(request(callback + "/suffix?state=outer&code=a") == .allow)
        check(request(callback + "?state=outer&code=ok", "POST") == .invalid)
        check(request("http://ranobelib.me/ru/front/auth/oauth/callback?state=outer&code=x") ==
              .secure(URL(string: callback + "?state=outer&code=x")!))
        print("LoginRoute: \(count) checks passed")
    }
}
#endif
