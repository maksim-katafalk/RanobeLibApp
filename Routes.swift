import Foundation
import ImageIO

// Public endpoints only. No account data, signed image paths or arbitrary proxy URLs.
enum Pool:String,CaseIterable {
    case api = "API RanobeLib", covers = "Обложки", pages = "Страницы"
    var hosts:[String] {
        switch self {
        case .api:return ["api.cdnlibs.org","api.imglib.info"]
        case .covers:return ["cover.cdnlibs.org","cover.cdnrulib.link","cover.imglib.info"]
        case .pages:return ["img3.cdnlibs.org","img3.cdnrulib.link","img2.imglib.info"]
        }
    }
    static func group(_ u:URL) -> Pool? {
        guard u.scheme == "https", u.port == nil, u.user == nil, u.password == nil, u.fragment == nil,
              let host = u.host, u.standardized.path == u.path else { return nil }
        let p = u.path
        if Pool.covers.hosts.contains(host), p.hasPrefix("/uploads/cover/") { return .covers }
        if Pool.pages.hosts.contains(host), p.hasPrefix("/manga/") { return .pages }
        guard Pool.api.hosts.contains(host) else { return nil }
        if ["/api/media/top-views","/api/latest-updates","/api/manga","/api/news","/api/constants"].contains(p) { return .api }
        let parts = p.components(separatedBy:"/")
        guard (4...5).contains(parts.count), parts[1] == "api", parts[2] == "manga",
              !parts[3].isEmpty, parts.count == 4 || ["chapters","chapter"].contains(parts[4]) else { return nil }
        return .api
    }
    func replacing(_ url:URL,by host:String) -> URL? {
        guard hosts.contains(host), Self.group(url) == self, self == .api || url.query == nil,
              var c = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        c.host = host
        return c.url
    }
    static func retry(_ error:Error?) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .timedOut,.networkConnectionLost,.cannotConnectToHost,.cannotFindHost,.dnsLookupFailed,
             .badServerResponse,.cannotParseResponse,.cannotDecodeContentData: return true
        default:return false
        }
    }
    func retry(_ status:Int) -> Bool {
        status == 408 || (500...599).contains(status) || (self != .api && status == 404)
    }
    func valid(_ bytes:Data) -> Bool {
        if self == .api {
            guard let obj = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { return false }
            return obj["data"] != nil
        }
        guard let image = CGImageSourceCreateWithData(bytes as CFData,nil) else { return false }
        return CGImageSourceGetCount(image) > 0 && CGImageSourceGetStatus(image) == .statusComplete
    }
}

// Synchronous snapshots can also be used when handing hundreds of transfers to URLSession.
final class Routes:@unchecked Sendable {
    static let shared = Routes()
    private let lock = NSLock()
    private var revision = 0
    private var good = [Pool:(host:String,until:TimeInterval)]()
    private var bad = [String:TimeInterval]()
    private var clock:TimeInterval { ProcessInfo.processInfo.systemUptime }
    var manual:String? {
        let host = UserDefaults.standard.string(forKey:"network.apiHost") ?? ""
        return Pool.api.hosts.contains(host) ? host : nil
    }
    var epoch:Int { lock.withLock { revision } }
    func reset() { lock.withLock { revision += 1; good.removeAll(); bad.removeAll() } }
    func ordered(_ url:URL) -> [URL] {
        guard let group = Pool.group(url), let original = url.host,
              group == .api || url.query == nil else { return [url] }
        if group == .api, let manual, let fixed = group.replacing(url,by:manual) { return [fixed] }
        let names = lock.withLock { () -> [String] in
            var hosts = [original] + group.hosts.filter{$0 != original}
            if let choice = good[group], choice.until > clock {
                hosts.removeAll{$0 == choice.host}
                hosts.insert(choice.host,at:0)
            }
            let now = clock
            return hosts.filter{(bad[$0] ?? 0) <= now} + hosts.filter{(bad[$0] ?? 0) > now}
        }
        return names.compactMap { group.replacing(url,by:$0) }
    }
    func report(_ url:URL,success:Bool,prefer:Bool = false,epoch:Int) {
        guard let group = Pool.group(url), let host = url.host else { return }
        lock.withLock {
            guard revision == epoch else { return }
            if success {
                bad.removeValue(forKey:host)
                if prefer { good[group] = (host,clock + 600) }
            } else {
                bad[host] = clock + 90
                if good[group]?.host == host { good[group] = nil }
            }
        }
    }
    func get(_ request:URLRequest,using send:(URLRequest) async throws -> (Data,URLResponse)) async throws -> (Data,URLResponse) {
        guard let url = request.url, let group = Pool.group(url), request.httpMethod == "GET",
              request.httpBody == nil, request.httpBodyStream == nil else { return try await send(request) }
        let authenticated = request.value(forHTTPHeaderField:"Authorization") != nil
        if authenticated && !(group == .api && (url.path.hasSuffix("/chapter") || url.path.hasSuffix("/chapters"))) {
            return try await send(request)
        }
        let ticket = epoch
        var urls = ordered(url)
        // Try the member view first. Only the public chapter can be retried anonymously.
        if authenticated {
            urls = [url] + urls.filter{$0 != url}
        }
        for (i,target) in urls.enumerated() {
            try Task.checkCancellation()
            guard ticket == epoch else { throw CancellationError() }
            var next = URLRequest(url:target,cachePolicy:.reloadIgnoringLocalCacheData,
                                  timeoutInterval:min(request.timeoutInterval,group == .api ? 8 : 14))
            next.allowsCellularAccess = request.allowsCellularAccess
            next.httpShouldHandleCookies = false
            for key in ["Accept","Site-Id","Origin","Referer"] {
                next.setValue(request.value(forHTTPHeaderField:key),forHTTPHeaderField:key)
            }
            if authenticated && target == url { next = request; next.timeoutInterval = 10 }
            let result:(Data,URLResponse)
            do { result = try await send(next) }
            catch {
                guard !Task.isCancelled, Pool.retry(error) else { throw error }
                report(target,success:false,epoch:ticket)
                if i+1 == urls.count { throw error }
                continue
            }
            try Task.checkCancellation()
            let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
            let broken = status == 200 && !group.valid(result.0)
            if group.retry(status) || broken {
                report(target,success:false,epoch:ticket)
                if i+1 < urls.count { continue }
                if broken { throw URLError(.cannotParseResponse) }
            } else if status == 200 {
                report(target,success:true,prefer:i > 0,epoch:ticket)
            }
            return result
        }
        throw URLError(.cannotConnectToHost)
    }
}

#if ROUTE_TESTS
@main enum RouteChecks {
    static func main() async throws {
        let routes = Routes()
        try await CoverCache.checks()
        let url = URL(string:"https://api.cdnlibs.org/api/manga/123/chapters?page=2")!
        var request = URLRequest(url:url)
        request.allowsCellularAccess = false
        request.setValue("Bearer local",forHTTPHeaderField:"Authorization")
        func response(_ r:URLRequest,_ status:Int,_ content:String = "{}") -> (Data,URLResponse) {
            (Data(content.utf8),HTTPURLResponse(url:r.url!,statusCode:status,httpVersion:nil,headerFields:nil)!)
        }
        var calls = 0
        let result = try await routes.get(request) { r in
            calls += 1
            if calls == 1 { precondition(r.url == url); throw URLError(.timedOut) }
            precondition(!r.allowsCellularAccess && !r.httpShouldHandleCookies)
            precondition(r.value(forHTTPHeaderField:"Authorization") == nil && r.url?.query == "page=2")
            return response(r,200,"{\"data\":[]}")
        }
        precondition(calls == 2 && result.1.url?.host == "api.imglib.info")
        precondition(routes.ordered(url).first?.host == "api.imglib.info")
        routes.reset()
        precondition(routes.ordered(url).first == url)
        for path in ["auth/me","auth/oauth/token","bookmarks","manga/a/bookmark","user/1/view-statistics"] {
            precondition(Pool.group(URL(string:"https://api.cdnlibs.org/api/"+path)!) == nil)
        }
        for code in [401,403,429] {
            calls = 0
            _ = try await routes.get(request) { r in calls += 1; return response(r,code) }
            precondition(calls == 1)
        }
        precondition(!Pool.retry(URLError(.cancelled)) && !Pool.retry(URLError(.notConnectedToInternet)))
        for link in ["https://img3.cdnlibs.org/manga/1?sig=a","http://img3.cdnlibs.org/manga/page","https://other.invalid/manga/a","https://a@cover.cdnlibs.org/uploads/cover/x"] {
            precondition(routes.ordered(URL(string:link)!).count == 1)
        }
        calls = 0
        _ = try await routes.get(URLRequest(url:url)) { r in
            calls += 1
            return response(r,200,calls == 1 ? "<html>" : "{\"data\":[]}")
        }
        precondition(calls == 2)
        UserDefaults.standard.set("api.imglib.info",forKey:"network.apiHost")
        defer { UserDefaults.standard.removeObject(forKey:"network.apiHost") }
        calls = 0
        _ = try await routes.get(request) { r in
            calls += 1
            precondition(r.url == url && r.value(forHTTPHeaderField:"Authorization") == "Bearer local")
            return response(r,200,"{\"data\":[]}")
        }
        precondition(calls == 1)
        var guest = request
        guest.setValue(nil,forHTTPHeaderField:"Authorization")
        calls = 0
        _ = try await routes.get(guest) { r in
            calls += 1
            precondition(r.url?.host == "api.imglib.info" && r.value(forHTTPHeaderField:"Authorization") == nil)
            return response(r,503)
        }
        precondition(calls == 1)
        var chapter = request
        chapter.url = URL(string:"https://api.cdnlibs.org/api/manga/123/chapter?volume=1&number=1")!
        calls = 0
        _ = try await routes.get(chapter) { r in
            calls += 1
            precondition(r.url == chapter.url && r.value(forHTTPHeaderField:"Authorization") == "Bearer local")
            return response(r,404)
        }
        precondition(calls == 1)
        calls = 0
        _ = try await routes.get(chapter) { r in
            calls += 1
            if calls == 1 { return response(r,503) }
            precondition(r.url?.host == "api.imglib.info" && r.value(forHTTPHeaderField:"Authorization") == nil)
            return response(r,200,"{\"data\":{}}")
        }
        precondition(calls == 2)
        request.httpMethod = "POST"
        calls = 0
        _ = try await routes.get(request) { r in calls += 1; return response(r,503) }
        precondition(calls == 1)
        print("Route checks passed")
    }
}
#endif
