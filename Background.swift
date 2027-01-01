import SwiftUI
import BackgroundTasks
import UserNotifications
import ImageIO

enum Notices {
    static func enable() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])) == true
    }
    static func send(_ id:String,_ title:String,_ message:String) {
        guard !Privacy.isOn else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:id,content:content,trigger:nil)) { error in
            Task { @MainActor in
                if let error { EventLog.shared.write(.alerts,"Не удалось запланировать уведомление",error:error) }
                else { EventLog.shared.write(.alerts,"Уведомление передано iOS") }
            }
        }
    }
}

final class LifeCycle:NSObject,UIApplicationDelegate,UNUserNotificationCenterDelegate {
    static let refreshID = "io.github.maksim-katafalk.RanobeLibApp.updates"
    static let directID = "io.github.maksim-katafalk.RanobeLibApp.direct"
    static let statsID = "io.github.maksim-katafalk.RanobeLibApp.statistics"
    static func planStats() {
        let defaults = UserDefaults.standard
        let key = SyncStore.key(defaults.integer(forKey:"lastAccount"))
        let scheduler = BGTaskScheduler.shared
        guard !Privacy.isOn, defaults.bool(forKey:key+"enabled"), !defaults.bool(forKey:key+"folder"),
              GoogleClient.validated(defaults.string(forKey:key+"client")) != nil else {
            scheduler.cancel(taskRequestWithIdentifier:statsID)
            return
        }
        let last = defaults.double(forKey:key+"statsLast")
        let now = Date().timeIntervalSince1970
        // Leave the single app-refresh slot to chapter alerts.
        let request = BGProcessingTaskRequest(identifier:statsID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSince1970:StatsSchedule.due(last:last,now:now) ? now+900 : last+StatsSchedule.period)
        do { try scheduler.submit(request) }
        catch { EventLog.shared.write(.sync,"Фоновый обмен со статистикой не запланирован",error:error) }
    }
    static var finish:[String:()->Void] = [:]
    static func plan() {
        planStats()
        let scheduler = BGTaskScheduler.shared
        scheduler.cancel(taskRequestWithIdentifier:refreshID)
        guard !Privacy.isOn, UserDefaults.standard.bool(forKey:"chapterAlerts") else { return }
        let request = BGAppRefreshTaskRequest(identifier:refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow:2*3600)
        do { try scheduler.submit(request) }
        catch { EventLog.shared.write(.alerts,"Не удалось запланировать проверку глав",error:error) }
    }
    func application(_ application:UIApplication, didFinishLaunchingWithOptions options:[UIApplication.LaunchOptionsKey:Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier:Self.refreshID,using:.main) { task in
            let job = Task { @MainActor in
                Self.plan()
                await Following.shared.check()
                task.setTaskCompleted(success:!Task.isCancelled)
            }
            task.expirationHandler = { job.cancel() }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier:Self.statsID,using:.main) { task in
            let job = Task { @MainActor in
                var ok = false
                if UIApplication.shared.isProtectedDataAvailable && !Task.isCancelled {
                    Service.main.unlockIfNeeded()
                    ok = await SyncStore.shared.daily(Service.main)
                }
                Self.planStats()
                task.setTaskCompleted(success:ok && !Task.isCancelled)
            }
            task.expirationHandler = { job.cancel() }
        }
        DirectRuntime.shared.register()
        _ = Shelf.shared
        return true
    }
    func application(_ application:UIApplication,handleEventsForBackgroundURLSession identifier:String,completionHandler:@escaping ()->Void) {
        guard Transfer.shared.backgrounds.contains(where:{$0.configuration.identifier == identifier}) else { completionHandler(); return }
        Self.finish[identifier] = completionHandler
    }
    func userNotificationCenter(_ center:UNUserNotificationCenter,willPresent notification:UNNotification,withCompletionHandler completionHandler:@escaping (UNNotificationPresentationOptions)->Void) {
        completionHandler([.banner,.sound])
    }
}

struct Followed:Equatable,Codable,Identifiable {
    var id:String { book.id }
    let book:Book
    let owner:Int
    var last:Int
    var unseen:Int?
    var latestNumber:String?
    var checkedAt:Date?
    var count:Int { unseen ?? 0 }
    var awaitingReview:[Int]?
    mutating func publications(_ list:[Edition]) -> [Edition] {
        let released = Edition.preferred(list.filter { !$0.underReview })
        let available = Set(released.map(\.order))
        var waiting = Set(awaitingReview ?? [])
        waiting.formUnion(list.filter { $0.underReview }.map(\.order))
        let fresh = released.filter { $0.order > last || waiting.contains($0.order) }
        waiting.subtract(available)
        awaitingReview = waiting.isEmpty ? nil : waiting.sorted()
        if let newest = fresh.last {
            if newest.order >= last { latestNumber = newest.num }
            last = max(last,newest.order)
        }
        return fresh
    }
}
@MainActor final class Following:ObservableObject {
    static let shared = Following()
    @Published var entries:[Followed] = [] {
        didSet { if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data,forKey:"following.v1") } }
    }
    @Published private(set) var checking = false
    @Published private(set) var incomplete = false
    init() {
        if let data = UserDefaults.standard.data(forKey:"following.v1") { entries = (try? JSONDecoder().decode([Followed].self,from:data)) ?? [] }
    }
    func contains(_ book:Book,_ owner:Int) -> Bool { entries.contains{$0.owner == owner && $0.id == book.id} }
    func toggle(_ book:Book,_ owner:Int,_ list:[Edition]) async -> Bool {
        if contains(book,owner) {
            entries.removeAll{$0.id == book.id && $0.owner == owner}
            return true
        }
        guard !Privacy.isOn else { return false }
        let allowed = await Notices.enable()
        guard !Privacy.isOn, Service().owner == owner else { return false }
        let last = list.filter{!$0.underReview}.map(\.order).max() ?? Int.min
        if !contains(book,owner) {
            var watch = Followed(book:book,owner:owner,last:last)
            _ = watch.publications(list)
            entries.append(watch)
        }
        if allowed { UserDefaults.standard.set(true,forKey:"chapterAlerts") }
        LifeCycle.plan()
        return true
    }
    func acknowledge(_ owner:Int,_ slugs:Set<String>) {
        guard !Privacy.isOn else { return }
        var copy = entries
        for i in copy.indices where copy[i].owner == owner && slugs.contains(copy[i].id) { copy[i].unseen = 0 }
        entries = copy
    }
    func check(manual:Bool = false) async {
        let defaults = UserDefaults.standard
        guard !checking,!Privacy.isOn,manual || defaults.bool(forKey:"chapterAlerts") else { return }
        let api = Service()
        let owner = api.owner
        checking = true; incomplete = false
        defer { checking = false }
        for item in entries where item.owner == owner {
            guard !Task.isCancelled, !Privacy.isOn, manual || defaults.bool(forKey:"chapterAlerts") else { return }
            guard let response = try? await api.request("/manga/\(item.id)/chapters",auth:false),
                  let rows = Edition.unpack(response["data"]) else { incomplete = true; continue }
            guard let i = entries.firstIndex(where:{$0.owner == owner && $0.id == item.id}),
                  !Task.isCancelled, !Privacy.isOn, Service().owner == owner else { continue }
            var value = entries[i]
            let fresh = value.publications(Edition.parse(rows))
            guard let newest = fresh.last else {
                if entries[i] != value { entries[i] = value }
                continue
            }
            value.unseen = value.count + fresh.count
            value.checkedAt = Date()
            entries[i] = value
            if defaults.bool(forKey:"chapterAlerts") {
                let body = fresh.count == 1 ? "Вышла новая глава · \(newest.num)" : "Новых глав — \(fresh.count) · Последняя \(newest.num)"
                Notices.send("new.\(owner).\(item.id)",item.book.title,body)
            }
        }
    }
}

struct SavedChapter:Codable,Identifiable {
    let id:UUID
    let owner:Int
    let book:Book
    let edition:Edition
    let leaves:[Leaf]
    var baseline:Mark? = nil
    var done:Set<Int> = []
    var failures:Set<Int> = []
    var direct:Bool? = nil
    var noSpace:Bool? = nil
    var complete:Bool { !leaves.isEmpty && done.count == leaves.count }
    var folder:URL { Self.root.appendingPathComponent(id.uuidString,isDirectory:true) }
    static let root = URL.applicationSupportDirectory.appendingPathComponent("Chapters",isDirectory:true)
    static func file(_ id:UUID,_ index:Int) -> URL {
        root.appendingPathComponent(id.uuidString,isDirectory:true).appendingPathComponent(String(index))
    }
    static func readText(_ url:URL) -> [Leaf]? {
        guard let data = try? Data(contentsOf:url,options:.mappedIfSafe),
              let rows = try? JSONDecoder().decode([Leaf].self,from:data),
              !rows.isEmpty,rows.enumerated().allSatisfy({ $0.element.page == $0.offset+1 && $0.element.prose != nil }) else { return nil }
        return rows
    }
    var local:[Leaf] {
        if leaves.first?.prose != nil {
            return Self.readText(Self.file(id,0)) ?? []
        }
        return leaves.enumerated().map { index,leaf in
            Leaf(copy:leaf,url:Self.file(id,index))
        }
    }
}

final class Transfer:NSObject,URLSessionDownloadDelegate,URLSessionDataDelegate {
    static let shared = Transfer()
    static let identifier = (Bundle.main.bundleIdentifier ?? "RanobeLib")+".offline.v1"
    private let queue:OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private func make(_ id:String?,wifi:Bool,serial:Bool = false) -> URLSession {
        let config:URLSessionConfiguration
        if let id {
            config = .background(withIdentifier:id)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
        } else { config = .ephemeral }
        config.allowsCellularAccess = !wifi
        config.httpMaximumConnectionsPerHost = serial ? 1 : 4
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration:config,delegate:self,delegateQueue:queue)
    }
    lazy var backgrounds = [make(Self.identifier,wifi:false),make(Self.identifier+".wifi",wifi:true),
        make(Self.identifier+".serial",wifi:false,serial:true),make(Self.identifier+".serial.wifi",wifi:true,serial:true)]
    lazy var foregrounds = [make(nil,wifi:false),make(nil,wifi:true)]
    // Both session types use the same serial delegate queue. Identifiers
    // assigned by different sessions can collide, so key by the task itself.
    private var streams:[ObjectIdentifier:PageStream] = [:]
    @MainActor var directSession:URLSession { foregrounds[DownloadPolicy.wifiOnly ? 1 : 0] }
    @MainActor var selected:URLSession {
        let index = DownloadPolicy.wifiOnly ? 1 : 0
        return DownloadPolicy.background ? backgrounds[index + (DownloadPolicy.parallel ? 0 : 2)] : foregrounds[index]
    }
    static func decode(_ task:URLSessionTask) -> (UUID,Int)? {
        let split = (task.taskDescription ?? "").components(separatedBy:":")
        guard (2...3).contains(split.count), let key = UUID(uuidString:split[0]),let index = Int(split[1]) else { return nil }
        return (key,index)
    }
    // Work on the serial delegate queue, retaining the original on any failure.
    // A numeric filename alone is not proof of a usable offline page.
    static func validPage(_ file:URL) -> Bool {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(file as CFURL,nil),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceGetStatus(source) == .statusComplete else { return false }
            let options:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceThumbnailMaxPixelSize:32,kCGImageSourceShouldCacheImmediately:true]
            return CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) != nil &&
                CGImageSourceGetStatusAtIndex(source,0) == .statusComplete
        }
    }
    private static func smallerCopy(_ source:CGImageSource,_ original:URL,_ file:URL) -> Bool {
        guard CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 8192, h <= 8192, w*h <= 8_000_000,
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let size = try? original.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 65536,
              let image = CGImageSourceCreateImageAtIndex(source,0,nil),
              [.none,.noneSkipFirst,.noneSkipLast].contains(image.alphaInfo) else { return false }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data,"public.jpeg" as CFString,1,nil) else { return false }
        CGImageDestinationAddImage(output,image,[kCGImageDestinationLossyCompressionQuality:0.87] as CFDictionary)
        guard CGImageDestinationFinalize(output), data.length < size*95/100,
              let check = CGImageSourceCreateWithData(data,nil), CGImageSourceGetStatus(check) == .statusComplete,
              CGImageSourceGetCount(check) == 1 else { return false }
        do { try (data as Data).write(to:file,options:.atomic); return true } catch { return false }
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {
        finish(downloadTask,location)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        guard let (key,index) = Self.decode(dataTask),
              let response = dataTask.response as? HTTPURLResponse,response.statusCode == 200,
              let url = response.url,Leaf.location(url.absoluteString) != nil else { return }
        let id = ObjectIdentifier(dataTask)
        let stream = streams[id] ?? PageStream(destination:SavedChapter.file(key,index))
        streams[id] = stream
        stream.append(data)
        if stream.failure != nil { dataTask.cancel() }
    }
    private func finish(_ downloadTask:URLSessionTask,_ location:URL?) {
        guard let (key,index) = Self.decode(downloadTask) else { return }
        let file = SavedChapter.file(key,index)
        var success = false
        var validImage = false
        var storageError:Error?
        if let location,let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200,
           let url = response.url, Leaf.location(url.absoluteString) != nil,
           let source = CGImageSourceCreateWithURL(location as CFURL,nil), CGImageSourceGetCount(source) > 0,
           CGImageSourceGetStatus(source) == .statusComplete {
            validImage = true
            do {
                if !DownloadPolicy.compress || !Self.smallerCopy(source,location,file) {
                    let fs = FileManager.default
                    if fs.fileExists(atPath:file.path) {
                        if !Self.validPage(file) { try Data(contentsOf:location,options:.mappedIfSafe).write(to:file,options:.atomic) }
                    } else { try fs.moveItem(at:location,to:file) }
                }
                success = true
            } catch {
                success = Self.validPage(file)
                if !success { storageError = error }
            }
        }
        let ok = success
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let retry = Pool.pages.retry(code) || (code == 200 && !validImage)
        let reason:StaticString = code != 200 ? "Страница не загрузилась · HTTP"
            : (validImage ? "Не удалось записать страницу на диск" : "Ответ не содержит допустимого изображения")
        let diagnostic = (storageError as NSError?)?.code ?? code
        let full = PageStream.outOfSpace(storageError)
        DispatchQueue.main.async { Shelf.shared.arrived(key,index,ok,downloadTask,retry:retry,reason:reason,code:diagnostic,full:full) }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        let stream = streams.removeValue(forKey:ObjectIdentifier(task))
        stream?.close()
        defer { stream?.discard() }
        guard let (key,index) = Self.decode(task) else { return }
        if let failure = stream?.failure {
            let code = (failure as NSError).code
            let full = PageStream.outOfSpace(failure)
            DispatchQueue.main.async {
                Shelf.shared.arrived(key,index,false,task,retry:false,reason:"Ошибка прямой записи на диск",code:code,full:full)
            }
            return
        }
        guard let error else {
            if task is URLSessionDataTask { finish(task,stream?.path) }
            return
        }
        let retry = Pool.retry(error)
        let issue = error as NSError
        let recover = task is URLSessionDownloadTask && issue.domain == NSURLErrorDomain &&
            issue.code == URLError.cannotCreateFile.rawValue
        let full = PageStream.outOfSpace(error)
        let cause = (issue.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        DispatchQueue.main.async {
            Shelf.shared.arrived(key,index,false,task,retry:retry,reason:"Ошибка загрузки страницы · URLSession",
                                 code:issue.code,recover:recover,full:full,cause:cause)
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session:URLSession) {
        DispatchQueue.main.async {
            if let id = session.configuration.identifier { LifeCycle.finish.removeValue(forKey:id)?() }
        }
    }
}

@MainActor final class Shelf:ObservableObject {
    static let shared = Shelf()
    @Published var items:[SavedChapter] = []
    @Published private(set) var restored = false
    @Published var wireless = false
    var pathAvailable:Bool?
    var pathKnown:Bool { pathAvailable != nil }
    private var directConnected:Bool {
        pathAvailable != false && (!DownloadPolicy.wifiOnly || wireless)
    }
    #if TRANSFER_TESTS
    var activeOwner = 7
    var probeIdle:Bool { running.isEmpty }
    #else
    private var activeOwner:Int { Service.main.owner }
    #endif
    private func stopInactiveTransfers() {
        let owner = activeOwner
        let live = Set(items.lazy.filter { $0.owner == owner }.map(\.id))
        for (tag,task) in running {
            if let (key,_) = Transfer.decode(task),live.contains(key) { continue }
            running.removeValue(forKey:tag)
            task.cancel()
        }
    }
    func pauseDirect() {
        guard restored else { return }
        for (tag,task) in running where task is URLSessionDataTask {
            running.removeValue(forKey:tag)
            task.cancel()
        }
        // Numeric files are authoritative on relaunch. Only partial pages retry.
        save()
    }
    private var running:[String:URLSessionTask] = [:]
    var permitted:Bool {
        DownloadPolicy.allowed(wifi:wireless,inBackground:UIApplication.shared.applicationState == .background) && !Privacy.isOn
    }
    private var index = LocalIndex<SavedChapter>(SavedChapter.root.appendingPathComponent("index.json"))
    private let fs = FileManager.default
    init() {
        var root = SavedChapter.root
        try? fs.createDirectory(at:root,withIntermediateDirectories:true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? root.setResourceValues(flags)
        do {
            let loaded = try index.load(accepting: { !$0.leaves.isEmpty })
            items = loaded.rows
            if loaded.repaired { EventLog.shared.write(.download,"Восстановлен индекс загрузок, глав",code:items.count) }
        } catch {
            EventLog.shared.write(.download,"Индекс недоступен. Запись приостановлена",error:error)
            return
        }
        Task { @MainActor in
            for session in Transfer.shared.backgrounds {
                let tasks = await session.allTasks
                for task in tasks {
                    guard let (key,j) = Transfer.decode(task),
                          let item = items.first(where:{$0.id == key}), item.leaves.indices.contains(j),
                          item.owner == activeOwner, !item.done.contains(j),
                          task.state != .completed, task.state != .canceling else { task.cancel(); continue }
                    running["\(key.uuidString):\(j)"] = task
                }
            }
            // Run ImageIO outside the main actor. Merge by UUID, since downloads
            // may finish and the user may remove chapters while we are checking.
            for snapshot in items {
                if snapshot.leaves.first?.prose != nil {
                    if SavedChapter.readText(SavedChapter.file(snapshot.id,0)) == nil {
                        items.removeAll{$0.id == snapshot.id}
                    }
                    continue
                }
                if snapshot.direct == true { PageStream.removeInterrupted(in:snapshot.folder) }
                let skip = Set(snapshot.leaves.indices.filter { running["\(snapshot.id.uuidString):\($0)"] != nil })
                let result = await Task.detached(priority:.utility) {
                    Self.inspect(snapshot,skipping:skip)
                }.value
                guard let i = items.firstIndex(where:{$0.id == snapshot.id}) else { continue }
                var chapter = items[i]
                for j in snapshot.leaves.indices where !skip.contains(j) {
                    if chapter.done.contains(j) != snapshot.done.contains(j) || chapter.failures.contains(j) != snapshot.failures.contains(j) { continue }
                    if result.valid.contains(j) {
                        chapter.done.insert(j)
                        chapter.failures.remove(j)
                    } else if chapter.done.remove(j) != nil || result.bad.contains(j) {
                        chapter.failures.insert(j)
                    }
                }
                if !result.bad.isEmpty { EventLog.shared.write(.download,"Повреждённых страниц при проверке",failed:true,code:result.bad.count) }
                items[i] = chapter
            }
            if !items.isEmpty { save() }
            restored = true
            DownloadQueue.shared.wake()
        }
    }
    nonisolated static func inspect(_ chapter:SavedChapter,skipping:Set<Int>) -> (valid:Set<Int>,bad:Set<Int>) {
        var valid = Set<Int>(), bad = Set<Int>()
        for j in chapter.leaves.indices where !skipping.contains(j) {
            let file = SavedChapter.file(chapter.id,j)
            guard FileManager.default.fileExists(atPath:file.path) else { continue }
            if chapter.leaves[j].prose != nil ? SavedChapter.readText(file) != nil : Transfer.validPage(file) { valid.insert(j) } else { bad.insert(j) }
        }
        return (valid,bad)
    }
    @discardableResult private func save() -> Bool {
        do { try index.save(items); return true }
        catch { EventLog.shared.write(.download,"Не удалось сохранить индекс загрузок",error:error); return false }
    }
    func entry(_ owner:Int,_ edition:Edition) -> SavedChapter? {
        items.first { $0.owner == owner && $0.edition.id == edition.id }
    }
    func remember(_ mark:Mark?,_ book:Book,_ owner:Int) {
        var changed = false
        for i in items.indices where items[i].owner == owner && items[i].book.id == book.id && items[i].baseline != mark {
            items[i].baseline = mark
            changed = true
        }
        if changed { save() }
    }
    func add(_ owner:Int,_ book:Book,_ edition:Edition,_ pages:[Leaf],mark:Mark?) throws {
        if pages.first?.prose != nil {
            guard !Privacy.isOn,entry(owner,edition) == nil else { return }
            let stub = Leaf(paragraph:1,item:edition.id,text:"")
            let row = SavedChapter(id:UUID(),owner:owner,book:book,edition:edition,leaves:[stub],baseline:mark,done:[0])
            try fs.createDirectory(at:row.folder,withIntermediateDirectories:true)
            do {
                try JSONEncoder().encode(pages).write(to:SavedChapter.file(row.id,0),options:.atomic)
                try index.save([row]+items)
            } catch { try? fs.removeItem(at:row.folder); throw error }
            items.insert(row,at:0)
            if let cover = book.cover { Task { await CoverCache.shared.warm([cover],maxRequests:1,wifi:DownloadPolicy.wifiOnly) } }
            return
        }
        guard !Privacy.isOn, !pages.isEmpty, pages.allSatisfy({Leaf.location($0.url.absoluteString) != nil}), entry(owner,edition) == nil else { return }
        let chapter = SavedChapter(id:UUID(),owner:owner,book:book,edition:edition,leaves:pages,baseline:mark)
        try fs.createDirectory(at:chapter.folder,withIntermediateDirectories:true)
        items.insert(chapter,at:0)
        guard save() else { items.removeFirst(); throw Problem("Не удалось сохранить список загрузок.") }
        if let cover = book.cover {
            let wifi = DownloadPolicy.wifiOnly
            Task(priority:.utility) { await CoverCache.shared.warm([cover],maxRequests:1,wifi:wifi) }
        }
        schedule()
    }
    func policyChanged() {
        // Keep completed files. Resubmit only unfinished pages using the new session.
        for task in running.values { task.cancel() }
        running.removeAll()
        DownloadQueue.shared.wake()
    }
    func schedule() {
        stopInactiveTransfers()
        guard restored else { return }
        let owner = activeOwner
        let allowed = permitted
        let foreground = UIApplication.shared.applicationState != .background
        let pending = items.contains { $0.owner == owner && $0.direct == true && $0.done.count + $0.failures.count < $0.leaves.count }
        let directAllowed = DirectRuntime.shared.permit(pending:pending,connected:directConnected,foreground:foreground)
        for task in running.values {
            let direct = task is URLSessionDataTask
            if allowed && (!direct || directAllowed) && task.state == .suspended { task.resume() }
            let pause = direct ? (!allowed || !directAllowed) : (!allowed && (!DownloadPolicy.background || Privacy.isOn))
            if pause && task.state == .running { task.suspend() }
        }
        guard allowed else { return }
        let parallel = DownloadPolicy.parallel || DownloadPolicy.background
        var slots = (DownloadPolicy.parallel ? 3 : 1) - running.values.filter { $0 is URLSessionDataTask }.count
        for chapter in items.reversed() where chapter.owner == owner && !chapter.complete {
            let direct = chapter.direct == true
            if direct && (!directAllowed || slots <= 0) { continue }
            for j in chapter.leaves.indices where !chapter.done.contains(j) && !chapter.failures.contains(j) {
                if !parallel && !running.isEmpty { return }
                let tag = "\(chapter.id.uuidString):\(j)"
                guard running[tag] == nil else { continue }
                if submit(chapter.leaves[j].url,tag:tag,attempted:[],direct:direct),direct {
                    slots -= 1
                    if slots == 0 { break }
                }
            }
        }
    }
    // Keep attempted hosts in iOS's task description across process relaunches.
    private func submit(_ source:URL,tag:String,attempted:Set<String>,direct:Bool) -> Bool {
        guard let target = Routes.shared.ordered(source).first(where:{!attempted.contains($0.host ?? "")}),
              let host = target.host, Leaf.location(target.absoluteString) != nil else { return false }
        var r = URLRequest(url:target)
        r.allowsCellularAccess = !DownloadPolicy.wifiOnly
        r.httpShouldHandleCookies = false
        r.setValue("https://ranobelib.me/",forHTTPHeaderField:"Referer")
        let task:URLSessionTask = direct ? Transfer.shared.directSession.dataTask(with:r)
                                          : Transfer.shared.selected.downloadTask(with:r)
        task.taskDescription = tag + ":" + attempted.union([host]).sorted().joined(separator:",")
        running[tag] = task
        task.resume()
        return true
    }
    func retry(_ chapter:SavedChapter) {
        guard let i = items.firstIndex(where:{$0.id == chapter.id}), !Privacy.isOn else { return }
        items[i].failures.removeAll()
        items[i].noSpace = nil
        save()
        DownloadQueue.shared.wake()
    }
    func arrived(_ key:UUID,_ index:Int,_ success:Bool,_ task:URLSessionTask,retry:Bool,reason:StaticString,code:Int?,
                 recover:Bool = false,full:Bool = false,cause:Int? = nil) {
        let tag = "\(key.uuidString):\(index)"
        if restored && running[tag] !== task { return }
        running.removeValue(forKey:tag)
        defer { if task is URLSessionDataTask || (!DownloadPolicy.parallel && !DownloadPolicy.background) { schedule() } }
        guard let i = items.firstIndex(where:{$0.id == key}),items[i].leaves.indices.contains(index), !items[i].done.contains(index) else { return }
        guard items[i].owner == activeOwner else { return }
        if full {
            let missing = Set(items[i].leaves.indices).subtracting(items[i].done)
            items[i].noSpace = true
            items[i].failures = missing
            for j in missing { running.removeValue(forKey:"\(key.uuidString):\(j)")?.cancel() }
            EventLog.shared.write(.download,"Недостаточно места для главы",failed:true,code:code)
            save()
            DownloadQueue.shared.wake()
            return
        }
        if recover {
            // Don't count this as an image/CDN failure. Retry through a
            // data task once, without changing the user's background setting.
            if items[i].direct != true {
                items[i].direct = true
                EventLog.shared.write(.download,"Не создан временный файл. Включена прямая загрузка",failed:true,code:code)
                if let cause { EventLog.shared.write(.download,"Причина ошибки временного файла",failed:true,code:cause) }
                save()
            }
            schedule()
            return
        }
        if !success,task is URLSessionDataTask,!directConnected,
           retry || code == NSURLErrorNotConnectedToInternet || code == NSURLErrorDataNotAllowed {
            // Path monitoring will resume this page when the allowed network returns.
            return
        }
        if let url = task.originalRequest?.url, let host = url.host, retry || success {
            let parts = (task.taskDescription ?? "").components(separatedBy:":")
            let tried = parts.count == 3 ? Set(parts[2].components(separatedBy:",")) : Set([host])
            Routes.shared.report(url,success:success,prefer:success && tried.count > 1,epoch:Routes.shared.epoch)
            if !success && permitted && submit(items[i].leaves[index].url,tag:tag,attempted:tried,direct:task is URLSessionDataTask) { return }
        }
        if success {
            items[i].done.insert(index)
            items[i].failures.remove(index)
        } else {
            items[i].failures.insert(index)
            EventLog.shared.write(.download,reason,failed:true,code:code)
        }
        let chapter = items[i]
        if chapter.done.count + chapter.failures.count == chapter.leaves.count {
            if chapter.complete && chapter.direct == true {
                EventLog.shared.write(.download,"Прямая загрузка завершена, страниц",code:chapter.done.count)
            }
            save()
            DownloadQueue.shared.wake()
        }
        else { DownloadQueue.shared.refreshProgress() }
    }
    @discardableResult func remove(_ ids:Set<UUID>,owner:Int,all:Bool = false) -> Bool {
        let removed = items.filter{$0.owner == owner && (all || ids.contains($0.id))}
        let keys = Set(removed.map(\.id))
        let remaining = items.filter{!keys.contains($0.id)}
        let saved = DownloadQueue.shared.discard(removed,owner:owner,all:all) {
            do { try index.save(remaining); return true }
            catch {
                EventLog.shared.write(.download,"Не удалось сохранить индекс загрузок",error:error)
                return false
            }
        }
        guard saved else { return false }
        items = remaining
        if !keys.isEmpty {
            for (tag,task) in running {
                if let (key,_) = Transfer.decode(task), keys.contains(key) {
                    task.cancel()
                    running.removeValue(forKey:tag)
                }
            }
            let folders = removed.map(\.folder)
            DispatchQueue.global(qos:.utility).async {
                for folder in folders { try? FileManager.default.removeItem(at:folder) }
            }
        }
        DownloadQueue.shared.wake()
        return true
    }
}

extension Service {
    func pages(_ book:Book,_ choice:Edition,wifiOnly:Bool = false) async throws -> [Leaf] {
        let initialOwner = owner
        let privateMode = Privacy.isOn
        try await waitForReaderProfile()
        guard owner == initialOwner,privateMode == Privacy.isOn else { throw CancellationError() }
        let member = user != nil && !privateMode
        let answer:Object
        do {
            answer = try await request("/manga/\(book.id)/chapter",query:choice.query,auth:member,wifiOnly:wifiOnly)
        } catch ChapterUnavailable.missing {
            try Task.checkCancellation()
            guard owner == initialOwner,privateMode == Privacy.isOn else { throw CancellationError() }
            if choice.underReview { EventLog.shared.write(.reader,"Перевод на модерации",code:404) }
            if !choice.underReview && choice.restricted == true { throw ChapterUnavailable.restricted }
            throw ChapterUnavailable.reason(pending:choice.underReview,privateMode:privateMode,member:member,hasLogin:hasLogin)
        }
        guard owner == initialOwner,privateMode == Privacy.isOn else { throw CancellationError() }
        guard let d = answer["data"] as? Object, number(d["id"]) == choice.id else { throw ChapterUnavailable.missing }
        if (d["restricted_view"] as? Object)?["is_open"] as? Bool == false { throw ChapterUnavailable.restricted }
        let parsed = NovelParser.parse(d,item:choice.id)
        guard !parsed.isEmpty else {
            throw choice.underReview ? ChapterUnavailable.pending : ChapterUnavailable.missing
        }
        return parsed
    }
}
