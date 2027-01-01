import SwiftUI
import CryptoKit
import Security
import WebKit
import Network

typealias Object = [String: Any]
struct Problem: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    let retryable:Bool
    init(_ message: String,retryable:Bool = false) { self.message = message; self.retryable = retryable }
}
struct Session: Codable {
    let access: String
    let refresh: String?
    static var key: Object {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "RanobeLib",
         kSecAttrAccount as String: "LibSocial-v1"]
    }
    static func restore() -> Session? {
        var query = key
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    func save() throws {
        let changes: Object = [kSecValueData as String: try JSONEncoder().encode(self),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(Self.key as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.key.merging(changes) { _, b in b } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Problem("Keychain \(status). Сеанс действует до закрытия приложения.") }
    }
}

struct Login: Identifiable {
    static let redirect = LoginRoute.redirect
    static let client = "1"
    let id = UUID()
    let secret = UUID().uuidString + UUID().uuidString
    var url: URL {
        let hash = Data(SHA256.hash(data: Data(secret.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let fields = ["response_type":"code", "client_id":Self.client, "redirect_uri":Self.redirect,
                      "scope":"", "state":id.uuidString, "code_challenge":hash, "code_challenge_method":"S256", "iframe":"false"]
        return URL(string:"https://auth.lib.social/auth/oauth/authorize")!.appending(queryItems: fields.map { URLQueryItem(name:$0.key,value:$0.value) })
    }
}
@MainActor
private final class LoginBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let web: WKWebView
    private let flow: Login
    private var route: LoginRoute
    private var done = false
    private var started = false
    private var current: WKNavigation?
    private var lastURL: URL?
    private let finish: (Result<String,Problem>) -> Void
    @Published var notice: String?
    @Published var loading = true

    init(flow: Login, finish: @escaping (Result<String,Problem>) -> Void) {
        self.flow = flow
        self.finish = finish
        route = LoginRoute(state: flow.id.uuidString)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Apply to the isolated sign-in window only, including VK redirects.
        if UIDevice.current.userInterfaceIdiom == .pad {
            config.defaultWebpagePreferences.preferredContentMode = .mobile
        }
        config.upgradeKnownHostsToHTTPS = true
        if #available(iOS 18.2, *) {
            config.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = .errorOnFailure
        }
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
    }

    func begin() {
        guard !started else { return }
        started = true
        authorize()
    }

    // Reuse the same isolated data store and the original PKCE / state pair.
    private func authorize() {
        var request = URLRequest(url: flow.url)
        request.setValue("https://ranobelib.me/", forHTTPHeaderField: "Referer")
        load(request)
    }

    func resume() {
        guard !done else { return }
        route.manualRetry()
        web.stopLoading()
        authorize()
    }

    private func load(_ request: URLRequest) {
        guard !done else { return }
        notice = nil
        loading = true
        lastURL = request.url
        current = web.load(request)
    }

    private func complete(_ result: Result<String,Problem>) {
        guard !done else { return }
        done = true
        loading = false
        web.stopLoading()
        finish(result)
    }

    private func interrupt(_ message: String) {
        guard !done else { return }
        loading = false
        notice = message
    }

    private func blocked(_ url: URL?, code: Int) {
        if route.resumeAutomatically() {
            authorize()
        } else {
            interrupt("Защищённый переход не удался.\n" + route.diagnostic(url, code: code))
        }
    }

    // The delegate may receive a server redirect as a navigation action or
    // directly as an ATS failure. Both paths use the same bounded recovery.
    private func apply(_ decision: LoginRoute.Decision, url: URL) {
        guard !done else { return }
        switch decision {
        case .code(let code):
            complete(.success(code))
        case .invalid:
            complete(.failure(Problem("LibSocial не подтвердил вход. Начните заново.")))
        case .secure(let target):
            // Do not load a final callback into a page or disclose it to a server.
            switch route.decide(target) {
            case .allow:
                load(URLRequest(url: target))
            case .code(let code):
                complete(.success(code))
            default:
                complete(.failure(Problem("Проверьте вход в LibSocial и попробуйте ещё раз.")))
            }
        case .blocked:
            blocked(url, code: NSURLErrorAppTransportSecurityRequiresSecureConnection)
        case .allow:
            break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !done else { decisionHandler(.cancel); return }
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url else {
            decisionHandler(.allow)
            return
        }
        lastURL = url
        let decision = route.decide(url, method: action.request.httpMethod ?? "GET")
        if decision == .allow {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            apply(decision, url: url)
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !done, let url = webView.url else { return }
        route.note(url)
        lastURL = url
        guard url.scheme?.lowercased() == "https" else { return }
        let decision = route.decide(url)
        if decision != .allow { apply(decision, url: url) }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if !done, action.targetFrame == nil, let url = action.request.url {
            let decision = route.decide(url, method: action.request.httpMethod ?? "GET")
            if decision == .allow { load(action.request) }
            else { apply(decision, url: url) }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !done else { return }
        current = navigation
        loading = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // The form is usable even if a subresource is slow to finish.
        guard !done, current === navigation else { return }
        loading = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !done, current === navigation else { return }
        loading = false
        if let url = webView.url, url.scheme == "https" {
            let decision = route.decide(url)
            if decision != .allow { apply(decision, url: url) }
        }
    }

    private func failure(_ navigation: WKNavigation?, _ error: Error) {
        guard !done, current == nil || navigation == nil || current === navigation else { return }
        let e = error as NSError
        if (e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) ||
           (e.domain == "WebKitErrorDomain" && e.code == 102) {
            if !web.isLoading { loading = false }
            return
        }
        let url = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (e.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap { URL(string: $0) }
        let ats = e.domain == NSURLErrorDomain && e.code == NSURLErrorAppTransportSecurityRequiresSecureConnection
        if let url, url.scheme?.lowercased() == "https" || (ats && url.scheme?.lowercased() == "http") {
            let decision = route.decide(url)
            if decision != .allow {
                apply(decision, url: url)
                return
            }
        }
        EventLog.shared.write(.account,"Ошибка страницы входа",error:error)
        if ats {
            blocked(url ?? lastURL, code: e.code)
        } else {
            interrupt("Страница входа недоступна.\n" + route.diagnostic(url ?? lastURL, code: e.code))
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failure(navigation, error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failure(navigation, error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        interrupt("Окно входа было перезапущено. Попробуйте ещё раз.")
    }
}

private struct LoginWebView: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct LoginPage: View {
    @StateObject private var browser: LoginBrowser
    init(flow: Login, finish: @escaping (Result<String,Problem>) -> Void) {
        _browser = StateObject(wrappedValue: LoginBrowser(flow: flow, finish: finish))
    }
    var body: some View {
        LoginWebView(web: browser.web)
            .frame(maxWidth: UIDevice.current.userInterfaceIdiom == .pad ? 430 : .infinity)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .top) {
                if browser.loading {
                    ProgressView().padding(10).appPanel(.regularMaterial, in: Capsule()).allowsHitTesting(false)
                }
            }
            .alert("Вход прерван", isPresented: Binding(
                get: { browser.notice != nil },
                set: { if !$0 { browser.notice = nil } }
            )) {
                Button("Повторить") { browser.resume() }
                Button("Отмена", role: .cancel) {}
            } message: { Text(browser.notice ?? "") }
            .onAppear { browser.begin() }
    }
}

final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class Service: ObservableObject {
    static let main = Service()
    @Published private(set) var network = NetworkCycle()
    var online:Bool? { network.online }
    @Published private(set) var restoring = false
    @Published var connectionError:String?
    private var monitor:NWPathMonitor?
    private var profileJob:Task<Void,Never>?
    private var retryProfile = false
    private var monitorID = 0
    private var wasWiFi = false

    private var checkedAt = Date.distantPast
    func checkOnReturn() {
        guard Date().timeIntervalSince(checkedAt) > 0.6 else { return }
        checkedAt = Date()
        if let path = monitor?.currentPath, path.status == .unsatisfied {
            pathChanged(false,wifi:false,force:false)
        }
        // The last NWPath event may have arrived while the process was suspended.
        // Recreate the observer, including when its last known state was online.
        watchNetwork(restart:true,forceRefresh:online != true || connectionError != nil)
    }
    private var forceNextPath = false
    func unlockIfNeeded() {
        guard session == nil, UIApplication.shared.isProtectedDataAvailable,
              UserDefaults.standard.integer(forKey:"lastAccount") > 0 else { return }
        session = Session.restore()
        if session != nil { objectWillChange.send(); requestProfile() }
    }
    func watchNetwork(restart:Bool = false,forceRefresh:Bool = false) {
        guard monitor == nil || restart else { return }
        monitor?.cancel()
        monitorID += 1
        let token = monitorID
        let pathMonitor = NWPathMonitor()
        monitor = pathMonitor
        forceNextPath = forceRefresh
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let wifi = available && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async {
                guard let self, self.monitorID == token else { return }
                self.pathChanged(available,wifi:wifi,force:self.forceNextPath)
                self.forceNextPath = false
            }
        }
        pathMonitor.start(queue:DispatchQueue(label:"RanobeLib.Network"))
    }
    private func pathChanged(_ available:Bool,wifi:Bool,force:Bool) {
        let old = network
        network.update(available,force:force || wifi != wasWiFi)
        wasWiFi = wifi
        Shelf.shared.pathAvailable = available
        Shelf.shared.wireless = wifi
        guard network.revision != old.revision else { return }
        Routes.shared.reset()
        profileJob?.cancel()
        restoring = false
        retryProfile = false
        connectionError = nil
        if !available {
            let revision = Routes.shared.epoch
            Task { await PageBytes.shared.interruptPending(before:revision) }
            EventLog.shared.write(.network,"Нет сети")
            Shelf.shared.schedule()
            return
        }
        EventLog.shared.write(.network,"Обновление после проверки сети")
        requestProfile()
        DownloadQueue.shared.wake(self)
        if old.online == false { SyncStore.shared.run(self) }
    }
    func requestProfile() {
        guard hasLogin, online == true else { return }
        if busy { retryProfile = true; return }
        profileJob?.cancel()
        let ticket = network.revision
        connectionError = nil
        restoring = true
        profileJob = Task {
            defer { if !Task.isCancelled && network.accepts(ticket) { restoring = false } }
            do { try await restore() }
            catch {
                guard !Task.isCancelled, network.accepts(ticket), !(error is CancellationError) else { return }
                connectionError = explain(error)
            }
        }
    }
    func retryConnection() {
        // Re-sample even an unchanged path (e.g. router reconnect or captive network).
        watchNetwork(restart:true,forceRefresh:true)
    }
    func explain(_ error:Error) -> String {
        ConnectionNotice.network(error,online:online) ?? error.localizedDescription
    }
    @Published var user: Int?
    @Published var name = ""
    @Published var busy = false {
        didSet {
            if !busy && retryProfile {
                retryProfile = false
                requestProfile()
            }
        }
    }
    @Published var issue: String?
    @Published var warning: String?
    @Published var folders = [0:"Все папки"]
    @Published var folder = 0
    @Published var books: [Book] = []
    @Published var libraryRevision = 0
    var bookmarkWrites = Set<String>()
    @Published var guestBooks = (try? JSONDecoder().decode([Book].self,from:UserDefaults.standard.data(forKey:"guest.books") ?? Data())) ?? []
    @Published var more = false
    @Published var avatar: URL?
    private var generation = 0
    private var refreshing: Task<Void,Error>?
    var owner:Int { user ?? (session == nil ? 0 : UserDefaults.standard.integer(forKey:"lastAccount")) }
    var hasLogin:Bool { session != nil }
    private var page = 0
    private var session = Session.restore()
    private let http:URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 26
        return URLSession(configuration:config,delegate:RedirectGuard(),delegateQueue:nil)
    }()
    func perform(_ job: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { try await job() }
            catch is CancellationError { return }
            catch { EventLog.shared.write(.account,"Операция профиля не завершена",error:error); issue = explain(error) }
        }
    }
    func logout() {
        profileJob?.cancel()
        restoring = false
        connectionError = nil
        retryProfile = false
        let result = SecItemDelete(Session.key as CFDictionary)
        OfflineSync.shared.forget(owner)
        CachedLibrary.clear(owner)
        ChapterCache.shared.clear()
        generation += 1
        refreshing?.cancel()
        refreshing = nil
        avatar = nil
        UserDefaults.standard.removeObject(forKey:"lastAccount")
        session = nil
        user = nil
        if self === Service.main { DownloadQueue.shared.wake(self) }
        name = ""
        warning = nil
        folder = 0
        books = []
        more = false
        folders = [0:"Все папки"]
        if result != errSecSuccess && result != errSecItemNotFound { issue = "Не удалось очистить Keychain (\(result))." }
    }
    func exchange(_ params: [String:String]) async throws {
        var fields = params
        fields["client_id"] = Login.client
        let result = try await request("/auth/oauth/token", body:fields, auth:false)
        let d = result["data"] as? Object ?? result
        guard let access = d["access_token"] as? String, !access.isEmpty else { throw Problem("LibSocial не вернул токен.") }
        let next = Session(access:access,refresh:d["refresh_token"] as? String ?? (fields["refresh_token"]))
        session = next
        do { try next.save(); warning = nil } catch { EventLog.shared.write(.account,"Не удалось сохранить сессию",error:error); warning = error.localizedDescription }
    }
    func request(_ path: String, query: [String:String] = [:], body: Object? = nil, auth: Bool = true, retry: Bool = true, fields:[String] = [], extra:[URLQueryItem] = [], wifiOnly:Bool = false, profileID:Int? = nil, jpeg:Data? = nil, deletingBookmark:Int? = nil) async throws -> Object {
        guard let base = URL(string:"https://api.cdnlibs.org/api"+path), base.host == "api.cdnlibs.org" else { throw Problem("Неверный адрес запроса.") }
        let began = ProcessInfo.processInfo.systemUptime
        if let uid = profileID {
            guard user == uid,auth,!Privacy.isOn,online == true,
                  (jpeg != nil && body == nil && path == "/upload/image/avatar") ||
                  (jpeg == nil && body != nil && path == "/user/\(uid)") else {
                throw Problem("Проверьте аккаунт и подключение к интернету.")
            }
        }
        let epoch = generation
        let sent = session?.access
        let items = extra + query.map{URLQueryItem(name:$0.key,value:$0.value)} + fields.map{URLQueryItem(name:"fields[]",value:$0)}
        var r = URLRequest(url:items.isEmpty ? base : base.appending(queryItems:items),cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:22)
        if body == nil && (path == "/auth/me" || !auth || path.hasPrefix("/bookmarks")) {
            r.timeoutInterval = 10
        }
        let discussion = path.hasPrefix("/news/") || path == "/comments" || path.hasPrefix("/comments/")
        if discussion && body == nil { r.timeoutInterval = 10 }
        if discussion && body != nil && Privacy.isOn { throw Problem("Включён приватный режим.") }
        if wifiOnly { r.allowsCellularAccess = false }
        r.allHTTPHeaderFields = ["Accept":"application/json","Site-Id":"3","Referer":"https://ranobelib.me/","Origin":"https://ranobelib.me"]
        if auth {
            guard let s = session else { throw Problem("Нужно войти снова.") }
            r.setValue("Bearer "+s.access, forHTTPHeaderField:"Authorization")
        }
        if let jpeg,profileID != nil {
            let boundary = "Avatar-"+UUID().uuidString
            r.httpMethod = "POST"
            r.setValue("multipart/form-data; boundary="+boundary,forHTTPHeaderField:"Content-Type")
            r.httpBody = ProfileFields.multipart(jpeg,boundary:boundary)
        } else if let body {
            r.httpMethod = profileID == nil ? "POST" : "PUT"
            r.httpBody = try JSONSerialization.data(withJSONObject:body)
            r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        if let id = deletingBookmark {
            guard id > 0,auth,user != nil,online == true,!Privacy.isOn,path == "/bookmarks/\(id)",
                  body?["media_type"] as? String == "manga",jpeg == nil,profileID == nil else {
                throw Problem("Удалить закладку сейчас нельзя. Проверьте подключение и профиль.")
            }
            r.httpMethod = "DELETE"
        }
        try Task.checkCancellation()
        if online == false && body == nil { throw URLError(.notConnectedToInternet) }
        if path == "/bookmarks", body != nil, Privacy.isOn { throw Problem("Включён приватный режим.") }
        let area:LogArea = (profileID != nil || path.hasPrefix("/auth/") || path.hasPrefix("/user/")) ? .account : path.hasPrefix("/bookmarks") ? .sync : discussion ? .news : .network
        let operation:StaticString
        if deletingBookmark != nil { operation = "Удаление закладки" }
        else if jpeg != nil { operation = "Загрузка аватара" }
        else if profileID != nil { operation = "Изменение профиля" }
        else if path.hasSuffix("/chapters") { operation = "Оглавление" }
        else if path.hasSuffix("/chapter") { operation = "Страницы главы" }
        else if path.hasSuffix("/vote") { operation = "Оценка" }
        else if path == "/comments" { operation = body == nil ? "Обсуждение" : "Отправка комментария" }
        else if discussion { operation = "Новости" }
        else { operation = "Запрос к API" }
        let bytes:Data, response:URLResponse
        do { (bytes,response) = try await Routes.shared.get(r) { try await self.http.data(for:$0) } }
        catch {
            EventLog.shared.write(area,operation,error:error)
            throw error
        }
        if body == nil { try Task.checkCancellation() }
        guard generation == epoch else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let ms = Int((ProcessInfo.processInfo.systemUptime-began)*1000)
        if !(200...299).contains(status) || ms > 2500 || profileID != nil || discussion || path.hasSuffix("/chapters") {
            EventLog.shared.write(area,operation,failed:!(200...299).contains(status),code:status,duration:ms)
        }
        if profileID != nil && status == 422 {
            throw Problem(jpeg == nil ? "RanobeLib отклонил изменения. Проверьте имя и описание." : "RanobeLib отклонил фото. Выберите другое изображение.")
        }
        if status == 401 && auth && retry, let token = session?.refresh {
            if sent == session?.access {
                if let refreshing { try await refreshing.value }
                else {
                    let task = Task { @MainActor in
                        defer { if self.generation == epoch { self.refreshing = nil } }
                        try await self.exchange(["grant_type":"refresh_token","refresh_token":token,"scope":""])
                    }
                    refreshing = task
                    try await task.value
                }
            }
            guard generation == epoch else { throw CancellationError() }
            return try await request(path,query:query,body:body,auth:true,retry:false,fields:fields,extra:extra,wifiOnly:wifiOnly,profileID:profileID,jpeg:jpeg,deletingBookmark:deletingBookmark)
        }
        if status == 403 && path.hasSuffix("/chapter") && body == nil { throw ChapterUnavailable.restricted }
        if status == 404 && path.hasSuffix("/chapter") && body == nil {
            if auth && response.url?.host != base.host { throw ChapterUnavailable.fallback }
            if sent != nil && auth && response.url?.host == base.host {
                EventLog.shared.write(.reader,"Глава не найдена в запросе с авторизацией",failed:true,code:404)
            } else {
                EventLog.shared.write(.reader,"Глава не найдена без авторизации",failed:true,code:404)
            }
            throw ChapterUnavailable.missing
        }
        if let message = ConnectionNotice.http(status) {
            EventLog.shared.write(area,"Ошибка HTTP",failed:true,code:status)
            throw Problem(message,retryable:status == 429 || (500...599).contains(status))
        }
        let stage: String
        switch path {
        case "/auth/oauth/token": stage = "Получение сессии"
        case "/auth/me": stage = "Профиль"
        case "/bookmarks": stage = body == nil ? "Библиотека" : "Сохранение"
        default: stage = profileID != nil ? "Профиль" : discussion ? "Новости" : (path.hasPrefix("/bookmarks/folder/") ? "Папки" : "Чтение")
        }
        guard (200...299).contains(status) else { EventLog.shared.write(area,"Ошибка HTTP",failed:true,code:status); throw Problem("\(stage) · HTTP \(status). " + ([400,401].contains(status) ? "Войдите заново." : "Обновите данные и проверьте соединение.")) }
        if deletingBookmark != nil { return [:] } // Caller verifies the resulting membership with GET.
        if discussion && body != nil && bytes.isEmpty { return [:] }
        guard let result = (try? JSONSerialization.jsonObject(with:bytes)) as? Object else { EventLog.shared.write(area,"Неизвестный формат ответа",failed:true); throw Problem("\(stage) · неожиданный ответ. Проверьте данные на сайте.") }
        return result
    }
    func waitForReaderProfile() async throws {
        if !Privacy.isOn,user == nil,hasLogin,restoring,let task = profileJob {
            await task.value
            try Task.checkCancellation()
        }
    }
    func restore() async throws {
        guard session != nil else { return }
        let response = try await request("/auth/me")
        guard let d = response["data"] as? Object, let id = number(d["id"]) else { throw Problem("Не удалось подтвердить профиль.") }
        UserDefaults.standard.set(id,forKey:"lastAccount")
        connectionError = nil
        user = id
        if self === Service.main { DownloadQueue.shared.wake(self) }
        let pictures = d["avatar"] as? Object
        avatar = (pictures?["url"] as? String ?? pictures?["default"] as? String ?? pictures?["thumbnail"] as? String).flatMap { $0.hasPrefix("https://") ? URL(string:$0) : nil }
        name = d["username"] as? String ?? "Профиль \(id)"
        try await reload()
    }
    func reload() async throws {
        guard let user else { return }
        let ticket = network.revision
        let response = try await request("/bookmarks/folder/\(user)")
        var map = [0:"Все папки"]
        for row in response["data"] as? [Object] ?? [] {
            let sites = (row["site_ids"] as? [Any] ?? []).compactMap(number)
            if let id = number(row["id"]), sites.isEmpty || sites.contains(3) { map[id] = row["name"] as? String ?? "Папка \(id)" }
        }
        guard ticket == network.revision else { throw CancellationError() }
        folders = map
        try await load(map[folder] == nil ? 0 : folder)
        await OfflineSync.shared.drain(self)
    }
    func load(_ selected: Int, append: Bool = false) async throws {
        guard let user else { return }
        let ticket = network.revision
        let revision = libraryRevision
        let p = append ? page+1 : 1
        let result = try await request("/bookmarks",query:["user_id":String(user),"page":String(p),"status":String(selected),"sort_by":"updated_at","sort_type":"desc"])
        guard let rows = result["data"] as? [Object] else { throw Problem("Изменился формат библиотеки.") }
        var list = append ? books : []
        let incoming = rows.filter { (number($0["status"]) ?? 1) > 0 }.compactMap(Book.init)
        if rows.contains(where:{(number($0["status"]) ?? 1) > 0}) && incoming.isEmpty { throw Problem("Не удалось прочитать тайтлы.") }
        for book in incoming where !list.contains(where:{$0.id == book.id}) { list.append(book) }
        guard ticket == network.revision,revision == libraryRevision,self.user == user else { throw CancellationError() }
        connectionError = nil
        folder = selected
        page = p
        books = list
        more = !rows.isEmpty && (result["links"] as? Object)?["next"] is String
        if selected == 0 && !Privacy.isOn { CachedLibrary.store(list,owner:user,partial:more) }
    }
}
