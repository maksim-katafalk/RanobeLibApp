import SwiftUI
import UniformTypeIdentifiers

private struct SyncFolder:Sendable {
    let bookmark:Data
    private func coordinate<T>(name:String?,write:Bool = false,work:@escaping (URL)throws->T) throws -> T {
        var stale = false
        let root = try URL(resolvingBookmarkData:bookmark,options:[],relativeTo:nil,bookmarkDataIsStale:&stale)
        guard root.startAccessingSecurityScopedResource() else { throw Problem("Выберите папку повторно в приложении «Файлы».") }
        defer { root.stopAccessingSecurityScopedResource() }
        let target = name.map { root.appendingPathComponent($0) } ?? root
        var issue:NSError?
        var outcome:Result<T,Error>?
        let perform:(URL)->Void = { url in outcome = Result { try work(url) } }
        let coordinator = NSFileCoordinator()
        if write { coordinator.coordinate(writingItemAt:target,options:.forReplacing,error:&issue,byAccessor:perform) }
        else { coordinator.coordinate(readingItemAt:target,options:[],error:&issue,byAccessor:perform) }
        if let issue { throw issue }
        guard let outcome else { throw Problem("Папка недоступна.") }
        return try outcome.get()
    }
    func list() async throws -> [String] {
        try coordinate(name:nil) { url in try FileManager.default.contentsOfDirectory(atPath:url.path) }
    }
    func read(_ name:String) async throws -> Data {
        try coordinate(name:name) { url in
            guard (try url.resourceValues(forKeys:[.isSymbolicLinkKey])).isSymbolicLink != true else { throw Problem("Недопустимый файл.") }
            let handle = try FileHandle(forReadingFrom:url)
            defer { try? handle.close() }
            return try handle.read(upToCount:16*1024*1024+1) ?? Data()
        }
    }
    func write(_ data:Data,name:String,expected:Data?) async throws {
        try coordinate(name:name,write:true) { url in
            guard !Privacy.isOn else { throw CancellationError() }
            if FileManager.default.fileExists(atPath:url.path) {
                guard (try url.resourceValues(forKeys:[.isSymbolicLinkKey])).isSymbolicLink != true else { throw Problem("Недопустимый файл.") }
                guard expected != nil else { throw CloudConflict() }
                try CloudConflict.check(Data(contentsOf:url),against:expected)
            } else if expected != nil { throw CloudConflict() }
            try data.write(to:url,options:.atomic)
        }
    }
}
@MainActor private enum SyncFiles {
    case folder(SyncFolder),drive(DriveFiles)
    func list(_ prefix:String) async throws -> [String] {
        switch self {
        case .folder(let f): return try await f.list().filter { $0.hasPrefix(prefix) }
        case .drive(let d): return try await d.list(prefix)
        }
    }
    func read(_ name:String) async throws -> Data {
        switch self {
        case .folder(let f): return try await f.read(name)
        case .drive(let d): return try await d.read(name)
        }
    }
    func write(_ data:Data,name:String,expected:Data? = nil) async throws {
        guard data.count <= 16*1024*1024 else { throw Problem("Размер копии превышает 16 МБ.") }
        switch self {
        case .folder(let f): try await f.write(data,name:name,expected:expected)
        case .drive(let d): try await d.write(data,name:name,expected:expected)
        }
    }
}

@MainActor final class SyncStore:ObservableObject {
    static let shared = SyncStore()
    private let defaults = UserDefaults.standard
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var versions:[String] = []
    @Published private(set) var displayedOwner:Int?
    private var active:Task<Void,Never>?
    private var queued = false
    var reading = false
    private var origin:String {
        let key = "stats.installation.uuid"
        if let id = defaults.string(forKey:key) { return id }
        let id = UUID().uuidString
        defaults.set(id,forKey:key)
        return id
    }
    static func key(_ uid:Int) -> String { "cloud.\(uid)." }
    static func account(_ uid:Int,_ client:String) -> String { "\(uid)."+client }
    private func baseURL(_ uid:Int) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("CloudBase-\(uid).json")
    }
    func resetTarget(_ uid:Int) {
        try? FileManager.default.removeItem(at:baseURL(uid))
        defaults.removeObject(forKey:Self.key(uid)+"last")
        defaults.removeObject(forKey:Self.key(uid)+"statsLast")
        versions = []
        status = ""
    }
    func stop() {
        active?.cancel()
        queued = false
        versions = []
        status = ""
    }
    func connect(_ api:Service,_ client:String) {
        guard !busy,!Privacy.isOn else { return }
        let uid = api.owner, k = Self.key(api.owner)
        busy = true
        displayedOwner = uid
        status = "Вход в Google…"
        active = Task {
            defer { busy = false }
            do {
                try await GoogleAccess.shared.login(client,account:Self.account(uid,client))
                guard uid == api.owner,!Privacy.isOn,!Task.isCancelled else { return }
                resetTarget(uid)
                defaults.set(client,forKey:k+"client")
                LifeCycle.planStats()
                try await exchange(api,uid:uid,restore:nil)
            } catch { failure(error) }
        }
    }
    func failure(_ error:Error) {
        guard !Privacy.isOn,!Task.isCancelled else { return }
        if let problem = error as? Problem { status = problem.message }
        else if error is URLError { status = "Не удалось связаться с Google Drive. Проверьте сеть." }
        else if error is DecodingError || error is ReadingArchive.Invalid { status = "Формат копии не поддерживается. Проверьте сохранённые версии." }
        else { status = "Не удалось синхронизировать данные. Проверьте доступ к хранилищу." }
        EventLog.shared.write(.sync,"Ошибка обмена с хранилищем",error:error)
    }
    func run(_ api:Service,restore:String? = nil,automatic:Bool = true) {
        let uid = api.owner,k = Self.key(uid)
        guard uid != 0 || UserDefaults.standard.integer(forKey:"lastAccount") == 0 else { return }
        guard !Privacy.isOn,!reading,defaults.bool(forKey:k+"enabled"),!api.hasLogin || uid > 0 else { return }
        if busy { if automatic { queued = true }; return }
        if automatic && (!defaults.bool(forKey:k+"folder") && GoogleClient.validated(defaults.string(forKey:k+"client")) == nil ||
                         defaults.bool(forKey:k+"folder") && defaults.data(forKey:k+"bookmark") == nil) { return }
        if displayedOwner != uid { versions = [] }
        displayedOwner = uid
        busy = true
        active = Task {
            defer {
                busy = false
                if queued { queued = false; run(api) }
            }
            do { try await exchange(api,uid:uid,restore:restore,automatic:automatic) }
            catch { failure(error) }
        }
    }
    func daily(_ api:Service) async -> Bool {
        let id = api.owner, k = Self.key(id)
        guard !Privacy.isOn,api.online != false,!reading,!busy,!Task.isCancelled,
              defaults.integer(forKey:"lastAccount") == id,
              defaults.bool(forKey:k+"enabled"), !defaults.bool(forKey:k+"folder"),
              GoogleClient.validated(defaults.string(forKey:k+"client")) != nil else { return false }
        let last = defaults.double(forKey:k+"statsLast")
        guard StatsSchedule.due(last:last,now:Date().timeIntervalSince1970) else { return true }
        run(api)
        guard busy,let job = active else { return false }
        await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
        return !Task.isCancelled && defaults.double(forKey:k+"statsLast") != last
    }
    private func exchange(_ api:Service,uid:Int,restore:String?,automatic:Bool = false) async throws {
        for attempt in 0...2 {
            do {
                try await exchangeOnce(api,uid:uid,restore:restore,automatic:automatic)
                return
            } catch is CloudConflict {
                guard attempt < 2,restore == nil else {
                    throw Problem("Данные изменились на другом устройстве. Повторите синхронизацию.")
                }
                EventLog.shared.write(.sync,"Общая копия изменилась. Повторяем объединение")
                try await Task.sleep(for:.milliseconds(350*(attempt+1)))
            }
        }
    }
    private func exchangeOnce(_ api:Service,uid:Int,restore:String?,automatic:Bool) async throws {
        let k = Self.key(uid),device = origin
        func check() throws {
            guard api.owner == uid, !Task.isCancelled, !Privacy.isOn, !reading,
                  defaults.bool(forKey:k+"enabled") else { throw CancellationError() }
        }
        try check()
        status = "Синхронизация…"
        let files:SyncFiles
        if defaults.bool(forKey:k+"folder") {
            guard let bookmark = defaults.data(forKey:k+"bookmark") else { throw Problem("Выберите папку.") }
            files = .folder(SyncFolder(bookmark:bookmark))
        } else {
            guard let client = GoogleClient.validated(defaults.string(forKey:k+"client")) else { throw Problem("Сначала войдите через Google.") }
            let token = try await GoogleAccess.shared.access(client,account:Self.account(uid,client))
            files = .drive(DriveFiles(token))
        }
        try check()
        let prefix = "RanobeLib-\(uid)-", current = "RanobeLib-\(uid)-current.json"
        let today = prefix + String(ActivityData.key(Date())) + ".json"
        let names = try await files.list(prefix)
        try check()
        let pattern = "^RanobeLib-\(uid)-([0-9]{8}|before-[0-9]+)[.]json$"
        versions = names.filter { $0.range(of:pattern,options:.regularExpression) != nil }.sorted(by:>)
        guard restore == nil || versions.contains(restore!) else { throw Problem("Эта версия больше недоступна.") }
        let base = try? CloudSnapshot.decode(Data(contentsOf:baseURL(uid)),owner:uid,origin:device)
        let source = restore ?? current
        var remote:CloudSnapshot?
        var original:Data?
        if restore != nil,names.contains(current) {
            original = try await files.read(current)
            try check()
        }
        if names.contains(source) {
            let bytes = try await files.read(source)
            try check()
            if source == current { original = bytes }
            remote = try CloudSnapshot.decode(bytes,owner:uid,origin:device)
        } else if base != nil || !versions.isEmpty {
            throw Problem("Основная копия не найдена. Проверьте папку или восстановите сохранённую версию.")
        }
        let local = CloudSnapshot.capture(uid,origin:device,base:base)
        var merged = local
        if let remote {
            if restore != nil { merged = remote; merged.reset = UUID() }
            else { merged = try local.combined(with:remote,base:base,origin:device) }
        }
        let drive = !defaults.bool(forKey:k+"folder")
        let includeStats = !drive || !automatic || restore != nil || base == nil || remote == nil ||
            remote?.reset != base?.reset || StatsSchedule.due(last:defaults.double(forKey:k+"statsLast"),now:Date().timeIntervalSince1970)
        // The file is shared by all settings. Between daily merges neither side
        // should overwrite the other's reading counters.
        var onDevice = merged
        if !includeStats, let remote {
            merged.stats = remote.stats
            onDevice.stats = local.stats
        }
        let encoder = JSONEncoder()
        let result = try encoder.encode(merged)
        _ = try CloudSnapshot.decode(result,owner:uid,origin:device)
        let replacing = restore != nil || (base != nil && merged.reset != base?.reset)
        if replacing {
            let backup = prefix+"before-"+String(Int(Date().timeIntervalSince1970*1000))+".json"
            try await files.write(try encoder.encode(local),name:backup)
            try check()
            versions.insert(backup,at:0)
        }
        if merged != remote {
            guard local == CloudSnapshot.capture(uid,origin:device,base:base) else {
                queued = true
                throw Problem("Данные изменились во время обмена. Повторяем…")
            }
            try await files.write(result,name:current,expected:original)
            try check()
        }
        // Avoid overwriting changes made while an upload was in progress.
        guard local == CloudSnapshot.capture(uid,origin:device,base:base) else {
            queued = true
            throw Problem("Данные изменились во время обмена. Повторяем…")
        }
        if onDevice != local { try onDevice.apply(over:local,origin:device,replace:replacing) }
        var url = baseURL(uid)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try result.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? url.setResourceValues(flags)
        if includeStats && !names.contains(today) {
            try check()
            try await files.write(result,name:today)
            try check()
            versions.insert(today,at:0)
        }
        try check()
        let now = Date().timeIntervalSince1970
        defaults.set(now,forKey:k+"last")
        if drive && includeStats {
            defaults.set(now,forKey:k+"statsLast")
            LifeCycle.planStats()
        }
        status = restore != nil ? "Версия восстановлена" : includeStats ? "Данные синхронизированы" : "История и настройки синхронизированы"
        EventLog.shared.write(.sync,"Обмен с хранилищем завершён")
    }
}
