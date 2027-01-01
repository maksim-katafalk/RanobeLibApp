#if TRANSFER_TESTS
import Foundation

// macOS test adapters. All sessions use a local URLProtocol, including retries.
@MainActor final class UIApplication {
    enum State { case active,background }
    static let shared = UIApplication()
    var applicationState:State = .active
    var granted = true
    var timer:(()->Void)?
    var started = 0, ended = 0
    func beginBackgroundTask(withName:String,expirationHandler:@escaping ()->Void) -> UIBackgroundTaskIdentifier {
        guard granted else { return .invalid }
        precondition(timer == nil)
        timer = expirationHandler
        started += 1
        return .active
    }
    func endBackgroundTask(_ id:UIBackgroundTaskIdentifier) {
        precondition(timer != nil && id == .active)
        timer = nil
        ended += 1
    }
}
enum UIBackgroundTaskIdentifier { case invalid,active }
class BGTask {
    var expirationHandler:(()->Void)?
    var result:Bool?
    func setTaskCompleted(success:Bool) { precondition(result == nil); result = success }
}
final class BGProcessingTask:BGTask {}
final class BGProcessingTaskRequest {
    let identifier:String
    var requiresNetworkConnectivity = false
    var requiresExternalPower = true
    init(identifier:String) { self.identifier = identifier }
}
@MainActor final class BGTaskScheduler {
    static let shared = BGTaskScheduler()
    var scheduled = false
    var denyNext = false
    var launch:((BGTask)->Void)?
    func register(forTaskWithIdentifier:String,using queue:DispatchQueue?,launchHandler:@escaping (BGTask)->Void) -> Bool {
        launch = launchHandler
        return true
    }
    func submit(_ request:BGProcessingTaskRequest) throws {
        precondition(request.identifier == LifeCycle.directID && request.requiresNetworkConnectivity && !request.requiresExternalPower)
        precondition(!scheduled)
        if denyNext { denyNext = false; throw URLError(.timedOut) }
        scheduled = true
    }
    func cancel(taskRequestWithIdentifier:String) { scheduled = false }
    func resume() -> BGProcessingTask {
        precondition(scheduled)
        scheduled = false
        let job = BGProcessingTask()
        launch!(job)
        return job
    }
}
@MainActor enum LifeCycle {
    static let directID = "test.direct"
    static var finish:[String:()->Void] = [:] }
@MainActor final class EventLog {
    enum Area { case download }
    static let shared = EventLog()
    func write(_ area:Area,_ message:StaticString,failed:Bool = false,code:Int? = nil,error:Error? = nil) {
        print(message,code ?? 0)
    }
}
@MainActor final class DownloadQueue {
    static let shared = DownloadQueue()
    func wake() { Shelf.shared.schedule() }
    func refreshProgress() {}
    func discard(_ items:[SavedChapter],owner:Int,all:Bool,commit:() -> Bool) -> Bool { commit() }
}
actor CoverCache {
    static let shared = CoverCache()
    func warm(_ urls:[URL],maxRequests:Int,wifi:Bool) {}
}
final class PageFixture:URLProtocol,@unchecked Sendable {
    static let lock = NSLock()
    static var gate = true
    static var held = false
    static var firstCount = 0
    static let image = try! Data(contentsOf:URL(fileURLWithPath:"Icon.png"))
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let name = url.lastPathComponent
        if name == "full.png" {
            let full = NSError(domain:NSPOSIXErrorDomain,code:Int(ENOSPC))
            let e = NSError(domain:NSURLErrorDomain,code:-3000,userInfo:[NSUnderlyingErrorKey:full])
            client?.urlProtocol(self,didFailWithError:e)
            return
        }
        if request.value(forHTTPHeaderField:"X-Fixture") == "system" || name == "reject.png" {
            client?.urlProtocol(self,didFailWithError:URLError(.cannotCreateFile))
            return
        }
        let hold = Self.lock.withLock {
            if name == "first44.png" { Self.firstCount += 1 }
            return name == "hold44.png" && Self.gate
        }
        let bytes = name == "bad.png" ? Data("<html>error</html>".utf8) : Self.image
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"image/png","Content-Length":String(hold ? 524288 : bytes.count)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(bytes.prefix(17)))
        if hold {
            client?.urlProtocol(self,didLoad:Data(repeating:0,count:262144))
            Self.lock.withLock { Self.held = true }
            return
        }
        client?.urlProtocol(self,didLoad:Data(bytes.dropFirst(17)))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main enum TransferChecks {
    @MainActor static func wait(_ message:String,_ predicate:() -> Bool) async throws {
        for _ in 0..<1200 {
            if predicate() { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        fatalError(message)
    }
    @MainActor static func main() async throws {
        precondition(URLError.cannotCreateFile.rawValue == -3000)
        precondition(!PageStream.outOfSpace(URLError(.cannotCreateFile)))
        precondition(PageStream.outOfSpace(NSError(domain:NSCocoaErrorDomain,code:NSFileWriteOutOfSpaceError)))
        let defaults = UserDefaults.standard
        defaults.set(true,forKey:"downloads.foreground")
        for key in ["downloads.serial","downloads.wifi","downloads.compress","privateReading"] {
            defaults.set(false,forKey:key)
        }
        DirectRuntime.shared.register()
        Transfer.shared.backgrounds = []
        let shelf = Shelf.shared
        try await wait("Shelf restoration") { shelf.restored }
        let book = Book(["media":["slug_url":"1-test","name":"Fixture"]])!
        func add(_ id:Int,_ names:[String]) throws {
            let edition = Edition(id:id,order:id,volume:"1",num:String(id),branch:nil,team:"test")
            let pages = names.enumerated().map { j,name in
                Leaf(["chapter_id":id,"slug":j+1,"id":j+1,"width":100,"height":120,
                      "url":"/manga/test/\(id)/\(name)"],index:j,item:id)!
            }
            try shelf.add(7,book,edition,pages,mark:nil)
        }
        for (i,count) in [44,39,44].enumerated() {
            try add(i+1,(0..<count).map { "\($0).png" })
        }
        UIApplication.shared.applicationState = .background
        try await wait("Missing fallback") { shelf.items.count == 3 && shelf.items.allSatisfy{$0.direct == true} }
        precondition(shelf.items.allSatisfy{$0.done.isEmpty && $0.failures.isEmpty})
        UIApplication.shared.applicationState = .active
        shelf.schedule()
        try await wait("Missing pages") { shelf.items.allSatisfy{$0.complete} }
        let fs = FileManager.default
        var verified = 0
        for item in shelf.items {
            precondition(item.failures.isEmpty && item.noSpace != true)
            for leaf in item.local {
                let actual = try Data(contentsOf:leaf.url)
                precondition(actual == PageFixture.image)
                verified += 1
            }
            let files = try fs.contentsOfDirectory(atPath:item.folder.path)
            precondition(files.count == item.leaves.count)
        }
        precondition(verified == 127)
        print("DOWNLOAD -3000: 127/127 local images byte verified across 44 + 39 + 44, background pause and resume passed")
        defaults.set(true,forKey:"downloads.serial")
        try add(4,["0.png","bad.png","reject.png","3.png"])
        try await wait("Unbounded retry or lost page") { shelf.items[0].done.count + shelf.items[0].failures.count == 4 }
        let mixed = shelf.items[0]
        precondition(mixed.done == [0,3] && mixed.failures == [1,2])
        let files = try fs.contentsOfDirectory(atPath:mixed.folder.path)
        precondition(Set(files) == ["0","3"])
        let interrupted = PageStream(destination:SavedChapter.file(mixed.id,1))
        interrupted.append(Data([0,1,2]))
        interrupted.close()
        precondition(fs.fileExists(atPath:interrupted.path.path))
        PageStream.removeInterrupted(in:mixed.folder)
        precondition(!fs.fileExists(atPath:interrupted.path.path))
        precondition(fs.fileExists(atPath:SavedChapter.file(mixed.id,0).path))
        try add(5,["full.png","unused.png"])
        try await wait("ENOSPC not surfaced") { shelf.items[0].noSpace == true }
        precondition(shelf.items[0].failures.count == 2 && shelf.items[0].direct != true)
        print("DOWNLOAD serial queue, invalid images, repeated error, interrupted file cleanup and ENOSPC passed")
        let app = UIApplication.shared
        let scheduler = BGTaskScheduler.shared
        precondition(app.started == 0 && !scheduler.scheduled)
        defaults.set(false,forKey:"downloads.foreground")
        defaults.set(false,forKey:"downloads.serial")
        shelf.pathAvailable = true
        // Model the system -3000 callback after the user has left the app.
        Transfer.shared.backgrounds = Transfer.shared.foregrounds + Transfer.shared.foregrounds
        try add(6,(1...31).map { "\($0).png" })
        app.applicationState = .background
        try await wait("Failed to complete in background") { shelf.items[0].complete }
        precondition(app.started == 1 && app.ended == 1 && !scheduler.scheduled)
        precondition(shelf.items[0].done.count == 31)
        print("BACKGROUND 31/31 fallback pages completed while in background, single assertion released")
        // Hold connectivity to make expiration deterministic before the first byte.
        shelf.pathAvailable = false
        try add(7,(1...26).map { "\($0).png" })
        try await wait("Missing queued retry") { shelf.items[0].direct == true && scheduler.scheduled }
        precondition(app.timer == nil && shelf.items[0].done.isEmpty)
        defaults.set(true,forKey:"downloads.wifi")
        shelf.pathAvailable = true
        shelf.wireless = false
        shelf.schedule()
        precondition(app.timer == nil)
        shelf.wireless = true
        shelf.schedule()
        precondition(app.timer != nil)
        app.timer?()
        shelf.schedule()
        precondition(app.timer == nil && scheduler.scheduled && shelf.items[0].failures.isEmpty)
        let job = scheduler.resume()
        try await wait("Scheduled resume did not finish") { job.result != nil }
        precondition(job.result == true && shelf.items[0].complete && !scheduler.scheduled)
        precondition(app.started == app.ended && app.timer == nil)
        print("BACKGROUND Wi-Fi gate, expiration, scheduled network resume 26/26 and cleanup passed")
        app.granted = false
        try add(8,["one.png"])
        try await wait("Missing request after denial") { scheduler.scheduled }
        precondition(shelf.items[0].done.isEmpty && app.timer == nil)
        defaults.set(true,forKey:"privateReading")
        shelf.schedule()
        precondition(!scheduler.scheduled && shelf.items[0].done.isEmpty)
        defaults.set(false,forKey:"privateReading")
        app.applicationState = .active
        shelf.schedule()
        try await wait("Missing foreground recovery") { shelf.items[0].complete }
        precondition(!scheduler.scheduled && app.timer == nil)
        print("BACKGROUND denied assertion, privacy cancellation and foreground recovery passed")
        app.granted = true
        app.applicationState = .background
        scheduler.denyNext = true
        defaults.set(true,forKey:"downloads.serial")
        // Let all -3000 callbacks settle before allowing the serial retry.
        // URLSession delivers the system callbacks in arbitrary order.
        shelf.pathAvailable = false
        try add(9,["first44.png","hold44.png","last44.png"])
        let folder = shelf.items[0].folder
        try await wait("Initial callbacks did not drain") { shelf.items[0].direct == true && shelf.probeIdle }
        shelf.pathAvailable = true
        shelf.schedule()
        try await wait("First page did not finish") { shelf.items[0].done == [0] }
        try await wait("Missing second page request") { PageFixture.lock.withLock { PageFixture.held } }
        try await wait("Failed to reach partial page") {
            shelf.items[0].done == [0] && (try? fs.contentsOfDirectory(atPath:folder.path))?.contains(where:{$0.hasSuffix(".part")}) == true
        }
        try await wait("Scheduler did not retry after denial") { scheduler.scheduled }
        precondition(app.timer != nil)
        app.timer?()
        try await wait("Partial file not cleaned up") { (try? fs.contentsOfDirectory(atPath:folder.path)) == ["0"] }
        precondition(shelf.items[0].done == [0] && shelf.items[0].failures.isEmpty)
        PageFixture.lock.withLock { PageFixture.gate = false }
        let resumed = scheduler.resume()
        try await wait("Interrupted chapter failed to resume") { resumed.result != nil }
        precondition(resumed.result == true && shelf.items[0].complete)
        precondition(PageFixture.lock.withLock { PageFixture.firstCount == 1 })
        print("RESUME scheduler retry, partial page interrupted, first page downloaded once, 3/3 finished")
        let old = shelf.items[0]
        let broken = SavedChapter.file(old.id,1)
        try Data(PageFixture.image.prefix(17)).write(to:broken,options:.atomic)
        let check = Shelf.inspect(old,skipping:[])
        precondition(check.bad == [1] && check.valid == [0,2])
        shelf.items[0].done = check.valid
        shelf.items[0].failures = check.bad
        shelf.retry(shelf.items[0])
        try await wait("Retry did not replace corrupt file") { shelf.items[0].complete }
        let repaired = try Data(contentsOf:broken)
        precondition(repaired == PageFixture.image && PageFixture.lock.withLock { PageFixture.firstCount == 1 })
        print("RESTORE truncated image detected, repaired without reloading good pages")
        PageFixture.lock.withLock { PageFixture.gate = true; PageFixture.held = false }
        shelf.pathAvailable = false
        try add(10,["hold44.png","last44.png"])
        let other = shelf.items[0].folder
        try await wait("Initial logout callbacks did not drain") { shelf.items[0].direct == true && shelf.probeIdle }
        shelf.pathAvailable = true
        shelf.schedule()
        try await wait("Transfer not started") {
            (try? fs.contentsOfDirectory(atPath:other.path))?.contains(where:{$0.hasSuffix(".part")}) == true
        }
        shelf.activeOwner = 0
        shelf.schedule()
        try await wait("Old account transfer not cancelled") { (try? fs.contentsOfDirectory(atPath:other.path))?.isEmpty == true }
        precondition(!scheduler.scheduled && app.timer == nil && shelf.items[0].failures.isEmpty)
        PageFixture.lock.withLock { PageFixture.gate = false }
        shelf.schedule()
        precondition(!scheduler.scheduled && app.timer == nil)
        shelf.activeOwner = 7
        shelf.schedule()
        try await wait("Account resume") { shelf.items[0].complete }
        precondition(app.started == app.ended && !scheduler.scheduled)
        print("OWNER logout cancelled active transfer, resumed only for original profile")
    }
}
#endif
