import Foundation
import UIKit
import AuthenticationServices
import CryptoKit
import Security

@MainActor final class GoogleAccess:NSObject,ASWebAuthenticationPresentationContextProviding {
    static let shared = GoogleAccess()
    private var browser:ASWebAuthenticationSession?
    private let http = URLSession(configuration:.ephemeral,delegate:RedirectGuard(),delegateQueue:nil)
    private var cache:(account:String,access:String,until:Date)?
    func presentationAnchor(for session:ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }
    private func key(_ account:String) -> Object {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "RanobeLib")+".Drive",
         kSecAttrAccount as String:account]
    }
    private func stored(_ account:String) -> String? {
        var query = key(account)
        query[kSecReturnData as String] = true
        var item:CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary,&item) == errSecSuccess,let data = item as? Data else { return nil }
        return String(data:data,encoding:.utf8)
    }
    func disconnect(_ account:String) throws {
        cache = nil
        let status = SecItemDelete(key(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem("Не удалось отключить Google в связке ключей.") }
    }
    private func token(_ fields:[String:String],account:String) async throws -> String {
        var request = URLRequest(url:URL(string:"https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        var form = URLComponents()
        form.queryItems = fields.map { URLQueryItem(name:$0.key,value:$0.value) }
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B").data(using:.utf8)
        let (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        guard !Privacy.isOn else { throw CancellationError() }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let value = try? JSONSerialization.jsonObject(with:data) as? Object,
              let access = value["access_token"] as? String else {
            throw Problem("Google не подтвердил доступ. Проверьте Client ID и войдите повторно.")
        }
        if let refresh = value["refresh_token"] as? String, !refresh.isEmpty {
            let attributes:Object = [kSecValueData as String:Data(refresh.utf8),
                kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            let query = key(account)
            var status = SecItemUpdate(query as CFDictionary,attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(attributes){_,v in v} as CFDictionary,nil)
            }
            guard status == errSecSuccess else { throw Problem("Не удалось сохранить вход в Google в связке ключей.") }
        } else if fields["grant_type"] == "authorization_code" { throw Problem("Google не выдал длительный доступ. Повторите вход.") }
        cache = (account,access,Date().addingTimeInterval((value["expires_in"] as? Double ?? 3600) - 90))
        return access
    }
    func connected(_ account:String) -> Bool { stored(account) != nil }
    func access(_ client:String,account:String) async throws -> String {
        if let cache,cache.account == account,cache.until > Date() { return cache.access }
        guard let refresh = stored(account) else { throw Problem("Войдите через Google.") }
        return try await token(["client_id":client,"grant_type":"refresh_token","refresh_token":refresh],account:account)
    }
    func login(_ client:String,account:String) async throws {
        guard browser == nil,GoogleClient.validated(client) == client
        else { throw Problem("Вставьте полный Client ID для iOS из Google Cloud.") }
        let scheme = client.split(separator:".").reversed().joined(separator:".")
        let redirect = scheme + ":/oauthredirect"
        let state = UUID().uuidString
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data:Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        let fields = ["client_id":client,"redirect_uri":redirect,"response_type":"code","state":state,
            "code_challenge":challenge,"code_challenge_method":"S256","prompt":"consent select_account",
            "access_type":"offline","scope":"https://www.googleapis.com/auth/drive.appdata"]
        let url = URL(string:"https://accounts.google.com/o/oauth2/v2/auth")!.appending(queryItems:fields.map { URLQueryItem(name:$0.key,value:$0.value) })
        defer { browser = nil }
        let callback:URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url:url,callback:.customScheme(scheme)) { result,_ in
                if let result { continuation.resume(returning:result) }
                else { continuation.resume(throwing:Problem("Вход в Google отменён.")) }
            }
            session.presentationContextProvider = self
            browser = session
            if !session.start() { continuation.resume(throwing:Problem("Не удалось открыть вход в Google.")) }
        }
        try Task.checkCancellation()
        guard !Privacy.isOn,callback.scheme == scheme,callback.host == nil,callback.path == "/oauthredirect",
            let parts = URLComponents(url:callback,resolvingAgainstBaseURL:false)?.queryItems,
            parts.first(where:{$0.name == "state"})?.value == state,
            let code = parts.first(where:{$0.name == "code"})?.value else { throw Problem("Google не разрешил доступ к папке приложения.") }
        _ = try await token(["client_id":client,"grant_type":"authorization_code","code":code,
                             "redirect_uri":redirect,"code_verifier":verifier],account:account)
    }
}

@MainActor final class DriveFiles {
    private let access:String
    private let http = URLSession(configuration:.ephemeral,delegate:RedirectGuard(),delegateQueue:nil)
    private var ids:[String:String] = [:]
    private var responseTag:String?
    init(_ access:String) { self.access = access }
    deinit { http.finishTasksAndInvalidate() }
    private func send(_ url:URL,method:String = "GET",type:String = "application/json",body:Data? = nil,matching:String? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard !Privacy.isOn else { throw CancellationError() }
        var request = URLRequest(url:url,timeoutInterval:35)
        request.httpMethod = method
        request.setValue("Bearer "+access,forHTTPHeaderField:"Authorization")
        request.setValue(type,forHTTPHeaderField:"Content-Type")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let matching { request.setValue(matching,forHTTPHeaderField:"If-Match") }
        request.httpBody = body
        let (data,response) = try await http.data(for:request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        responseTag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField:"ETag")
        if status == 412 { throw CloudConflict() }
        if status == 401 { throw Problem("Требуется повторный вход в Google.") }
        if status == 403 { throw Problem("Google Drive отказал в доступе. Проверьте, включён ли Drive API.") }
        guard (200...299).contains(status) else { throw Problem("Ошибка Google Drive (HTTP \(status)).") }
        return data
    }
    private let api = URL(string:"https://www.googleapis.com/drive/v3/files")!
    private let upload = URL(string:"https://www.googleapis.com/upload/drive/v3/files")!
    func list(_ prefix:String) async throws -> [String] {
        var page:String?
        repeat {
            var query = ["spaces":"appDataFolder","q":"trashed = false and name contains '\(prefix)'",
                         "fields":"nextPageToken,files(id,name)","pageSize":"1000"]
            query["pageToken"] = page
            let data = try await send(api.appending(queryItems:query.map { URLQueryItem(name:$0.key,value:$0.value) }))
            guard let obj = try JSONSerialization.jsonObject(with:data) as? Object,
                  let rows = obj["files"] as? [[String:String]] else { throw Problem("Не удалось прочитать список Google Drive.") }
            for row in rows {
                guard let name = row["name"],name.hasPrefix(prefix),let id = row["id"] else { continue }
                // Concurrent initial creates may produce two files. All clients
                // select the same canonical ID and keep both originals intact.
                ids[name] = min(ids[name] ?? id,id)
            }
            page = obj["nextPageToken"] as? String
        } while page != nil
        return Array(ids.keys)
    }
    func read(_ name:String) async throws -> Data {
        guard let id = ids[name] else { throw Problem("Версия не найдена.") }
        return try await send(api.appendingPathComponent(id).appending(queryItems:[URLQueryItem(name:"alt",value:"media")]))
    }
    func write(_ data:Data,name:String,expected:Data?) async throws {
        if let id = ids[name] {
            guard let expected else { throw CloudConflict() }
            let latest = try await read(name)
            try CloudConflict.check(latest,against:expected)
            let tag = responseTag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
            _ = try await send(upload.appendingPathComponent(id).appending(queryItems:[.init(name:"uploadType",value:"media")]),method:"PATCH",body:data,matching:tag)
            let saved = try await read(name)
            try CloudConflict.check(saved,against:data)
            return
        }
        guard expected == nil else { throw CloudConflict() }
        let boundary = UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(try JSONSerialization.data(withJSONObject:["name":name,"parents":["appDataFolder"]] as Object))
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let reply = try await send(upload.appending(queryItems:[.init(name:"uploadType",value:"multipart")]),method:"POST",
            type:"multipart/related; boundary="+boundary,body:body)
        guard let obj = try JSONSerialization.jsonObject(with:reply) as? Object,let id = obj["id"] as? String else { throw Problem("Не удалось подтвердить запись на Диск.") }
        ids[name] = id
        if name.hasSuffix("-current.json") {
            _ = try await list(name)
            guard ids[name] == id else { throw CloudConflict() }
        }
    }
}
