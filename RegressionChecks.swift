#if REGRESSION_TESTS
import SwiftUI
import Foundation

// Local doubles for network and logging only. ProgressWriter and OfflineSync are unchanged.
@MainActor final class EventLog {
    static let shared = EventLog()
    enum Area { case sync }
    func write(_ a:Area,_ message:StaticString,error:Error) {}
}
@MainActor final class Service {
    var user:Int? = 42
    var books:[Book] = []
    var warning:String?
    var online = false
    var attempts = 0
    var value = Mark(item:7,status:1,page:2,updated:nil)
    func mark(_ book:Book) async throws -> Mark { value }
    func update(_ book:Book,from:Mark,chapter:Chapter,to page:Int,item:Int,submitting:()->Void = {},valid:()->Bool = {true}) async throws -> Mark {
        attempts += 1
        guard online else { throw URLError(.notConnectedToInternet) }
        guard valid() else { throw CancellationError() }
        submitting()
        value = Mark(item:item,status:1,page:page,updated:nil)
        return value
    }
}

@main enum Probes {
    @MainActor static func main() async throws {
        let d = UserDefaults.standard
        for key in ["privateReading","manualOnly","pendingPositions.v1"] { d.removeObject(forKey:key) }
        let uid = 42, origin = UUID().uuidString
        let book = Book(["media":["slug_url":"1-A","name":"A"]])!
        let second = Book(["media":["slug_url":"2-B","name":"B"]])!
        let e = Edition(id:7,order:1,volume:"1",num:"1",branch:2,team:"test")
        let when = Date(timeIntervalSince1970:100)
        let a = Visit(book:book,edition:e,page:8,date:when)
        let b = Visit(book:second,edition:e,page:2,date:when)
        let spot = Spot(7,8)
        let key = CloudSnapshot.placeKey(uid,book.id)
        let writer = ProgressWriter(), api = Service(), old = api.value
        let mark = Binding<Mark?>.constant(old)
        spot.write(key)
        writer.offer(api,book,mark,e,spot,10)
        writer.flush(api,book,mark)
        for _ in 0..<100 where writer.note == nil { try await Task.sleep(for:.milliseconds(5)) }
        precondition(writer.note != nil && api.attempts == 1)
        precondition(OfflineSync.shared.entries.count == 1 && OfflineSync().entries.count == 1)
        precondition(ProgressWriter.temporary(URLError(.timedOut)) && !ProgressWriter.temporary(URLError(.cancelled)))
        api.online = true
        writer.flush(api,book,mark)
        try await Task.sleep(for:.milliseconds(1350))
        await OfflineSync.shared.drain(api)
        print("AUDIT 01 reconnect: calls",api.attempts,"local",Spot.read(key)?.page ?? -1,"server",api.value.page,"queued",OfflineSync.shared.entries.count)
        precondition(api.attempts == 2 && api.value.page == 8 && OfflineSync.shared.entries.isEmpty)
        // The same reply may already have reached the server. Never POST twice.
        OfflineSync.shared.record(uid,book,e,spot,old,10)
        await OfflineSync.shared.drain(api)
        precondition(api.attempts == 2)
        api.value = Mark(item:7,status:1,page:9,updated:nil)
        OfflineSync.shared.record(uid,book,e,spot,old,10)
        await OfflineSync.shared.drain(api)
        precondition(api.value.page == 9 && api.warning != nil && api.attempts == 2)
        api.value = old
        OfflineSync.shared.record(uid,book,e,spot,old,10)
        d.set(true,forKey:"privateReading")
        await OfflineSync.shared.drain(api)
        precondition(api.attempts == 2 && OfflineSync.shared.entries.count == 1)
        d.set(false,forKey:"privateReading")
        await OfflineSync.shared.drain(api)
        precondition(api.value.page == 8 && OfflineSync.shared.entries.isEmpty)
        print("AUDIT 02 control offline queue delivered page",api.value.page)
        let base = CloudSnapshot(owner:uid,values:[:],history:[],places:[:],pins:[],watches:[],stats:ReadingArchive(owner:uid,data:ActivityData(),origin:origin))
        var left = base, right = base
        left.history = [a]; left.places = [book.id:spot]; left.pins = [book.id]
        right.history = [b]; right.places = [second.id:Spot(7,2)]; right.pins = [second.id]
        let sentA = try left.combined(with:base,base:base,origin:origin)
        let sentB = try right.combined(with:base,base:base,origin:origin)
        let replay = try left.combined(with:sentB,base:sentA,origin:origin)
        let serial = try right.combined(with:sentA,base:base,origin:origin)
        precondition(serial.history.count == 2 && serial.pins.count == 2)
        print("AUDIT 03 serial history/pins",serial.history.count,serial.pins.count,"stale write then sync",replay.history.count,replay.pins.count,"kept A",replay.history.contains(a))
        let replayB = try right.combined(with:sentA,base:sentB,origin:origin)
        precondition(replay == serial && replayB == serial && replay.places[book.id] == spot)
        var removed = serial
        removed.history = [b]
        removed.places[book.id] = nil
        removed.pins.remove(book.id)
        removed.removedHistory = [book.id:when]
        let deletion = try removed.combined(with:serial,base:serial,origin:origin)
        let received = try serial.combined(with:deletion,base:serial,origin:origin)
        precondition(received.history == [b] && received.pins == [second.id] && received.places[book.id] == nil)
        var reread = received
        reread.history.append(Visit(book:book,edition:e,page:9,date:when.addingTimeInterval(1)))
        reread.pins.insert(book.id)
        let again = try reread.combined(with:deletion,base:received,origin:origin)
        let applied = try received.combined(with:again,base:received,origin:origin)
        precondition(applied.history.first?.page == 9 && applied.pins.count == 2)
        try CloudConflict.check(Data([1]),against:Data([1]))
        do { try CloudConflict.check(Data([2]),against:Data([1])); preconditionFailure("stale write") } catch is CloudConflict {}
        let saved = SavedChapter(id:UUID(),owner:uid,book:book,edition:e,leaves:[])
        let ok = try JSONEncoder().encode(saved)
        let arr = { (extra:String) in Data(("["+String(decoding:ok,as:UTF8.self)+extra+"]").utf8) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:work) }
        let manifest = work.appendingPathComponent("index.json")
        var index = LocalIndex<SavedChapter>(manifest)
        let emptyIndex = try index.load()
        precondition(!emptyIndex.repaired && emptyIndex.rows.isEmpty)
        try arr(",{}").write(to:manifest)
        let recovered = try index.load()
        let preserved = try Data(contentsOf:manifest.appendingPathExtension("damaged"))
        precondition(recovered.repaired && recovered.rows.first?.id == saved.id && preserved == arr(",{}"))
        try index.save(recovered.rows)
        try Data("[".utf8).write(to:manifest)
        let fromBackup = try index.load()
        precondition(fromBackup.repaired && fromBackup.rows.first?.id == saved.id)
        print("AUDIT 04 partial row, damaged original and backup recovery passed",recovered.rows.count)
        let job = DownloadBatch(id:UUID(),owner:uid,book:book,baseline:nil,pending:[],expected:[e.id])
        do {
            let other = Edition(id:8,order:1,volume:"1",num:"1",branch:3,team:"other")
            let remote = Mark(item:8,status:1,page:15,updated:nil)
            precondition(Mark.resume(8,remote:remote,saved:Spot(8,1)).page == 15)
            precondition(Mark.resume(7,remote:remote,saved:Spot(7,4)).page == 4)
            precondition(Mark.resume(7,remote:remote,saved:nil).page == 1)
            let catalogue = [e,other]
            let teams = TranslationGroup.groups(catalogue)
            precondition(teams.count == 2 && TranslationGroup.automatic(catalogue,groups:teams,preferred:e.translatorID).count == 1)
            var watch = Followed(book:book,owner:uid,last:0)
            var pending = e
            pending.pendingReview = true
            let newer = Edition(id:9,order:2,volume:"1",num:"2",branch:2,team:"test")
            precondition(watch.publications([pending,newer]) == [newer])
            watch = try JSONDecoder().decode(Followed.self,from:JSONEncoder().encode(watch))
            precondition(watch.publications([e,newer]) == [e])
            precondition(watch.last == 2 && watch.publications([e,other,newer]).isEmpty)
            var stale = base
            var previous = watch
            previous.unseen = 0
            previous.awaitingReview = [1]
            stale.watches = [previous]
            watch.checkedAt = Date(timeIntervalSince1970:100)
            watch.unseen = 1
            var live = base
            live.watches = [watch]
            for (a,b) in [(live,stale),(stale,live)] {
                let merged = try a.combined(with:b,base:stale,origin:origin)
                precondition(merged.watches.first == watch)
            }
            var acknowledged = live
            acknowledged.watches[0].unseen = 0
            let seen = try live.combined(with:acknowledged,base:live,origin:origin)
            precondition(seen.watches.first?.count == 0)
            precondition(DownloadBatch.currentEdition(catalogue,local:other.id,remote:e.id)?.id == other.id)
            precondition(DownloadBatch.currentEdition(catalogue,local:-1,remote:remote.item)?.id == other.id)
            let foreign = DownloadBatch(id:UUID(),owner:uid+1,book:book,baseline:nil,pending:[e])
            var queue = [job,foreign]
            do {
                queue = try DownloadBatch.clearing(owner:uid,in:queue) { _ in throw CocoaError(.fileWriteNoPermission) }
                preconditionFailure("Queue write failure ignored")
            } catch { precondition(queue.count == 2) }
            queue = try DownloadBatch.clearing(owner:uid,in:queue) { precondition($0.count == 1) }
            precondition(queue.first?.id == foreign.id)
            print("Watch merge, cross-team resume and queue removal checks passed")
            var jobs = [job]
            do {
                jobs = try DownloadBatch.cancelling(job.id,in:jobs) { _ in throw CocoaError(.fileWriteNoPermission) }
                preconditionFailure("Expected failed queue commit")
            } catch { precondition(jobs.first?.id == job.id) }
            jobs = try DownloadBatch.cancelling(job.id,in:jobs) { precondition($0.isEmpty) }
            precondition(jobs.isEmpty)
            var group = job
            group.finishPreparation(e,error:"HTTP 404")
            group.finishPreparation(newer,error:nil)
            precondition(group.message == "HTTP 404" && group.failed == [e])
            _ = group.requeue([],from:[])
            precondition(group.message == nil && group.preparationError == nil)
            print("Resume, translation catalogue, delayed publication and queue regression checks passed")
        }
        let p = job.progress([])
        print("AUDIT 05 missing chapter: active",p.active,"done",p.complete,"errors",p.failed,"pending",job.pending.count,"reserved",job.ids.contains(e.id))
        precondition(p.failed == 1 && !p.active && !p.complete && job.missing([]) == [e.id])
        var retried = job
        let lost = retried.requeue([],from:[e])
        precondition(lost.isEmpty && retried.pending == [e])
        var vanished = job
        let absent = vanished.requeue([],from:[])
        precondition(absent == [e.id] && vanished.ids.isEmpty)
        precondition(retried.progress([]).active && retried.progress([]).failed == 0 && retried.missing([]).isEmpty)
        retried.pending = []
        retried.failed = [e]
        precondition(retried.progress([]).failed == 1 && retried.missing([]).isEmpty)
        let clean = try JSONEncoder().encode([a])
        let history = Data((String(String(decoding:clean,as:UTF8.self).dropLast())+",{}]").utf8)
        let amended = b.prepending(to:history)
        precondition(amended?.repaired == true && Visit.decodeHistory(amended?.data) == [b,a])
        Visit.save(uid,[b,a])
        d.set(Data("[".utf8),forKey:Visit.key(uid))
        precondition(Visit.list(uid) == [b,a])
        Visit.erase(uid,book:book.id)
        precondition(Visit.list(uid) == [b] && Visit.cuts(uid)[book.id] == when)
        print("AUDIT 06 valid history preserved, backup restored, explicit removal passed")
        var trace = SwipeBuffer(origin:1)
        trace.record(.gesture(.begin,0,0,0,0),at:1)
        trace.record(.frame(.drag,1,1.008,0,0,1,2,0),at:1)
        trace.record(.gesture(.lift,100,0,100,200),at:1.049)
        trace.record(.frame(.glide,1.050,1.058,100,100,1,2,0),at:1.050)
        print("AUDIT 07 phase change 49ms drag + 1ms glide",String(decoding:trace.report(header:"test").data,as:UTF8.self).split(separator:"\n").first(where:{$0.hasPrefix("gapsOver")}) ?? "")
        let gaps = String(decoding:trace.report(header:"test").data,as:UTF8.self)
        precondition(gaps.contains("gapsOver33ms.drag=0 gapsOver33ms.glide=0 gapsOver33ms.boundary=1"))
        var checks = 0
        for count in 1...96 {
            for gap in 2...9 {
                var rows = [[String:Any]]()
                for n in 1...count {
                    var branches = [["id":n*10,"teams":[["name":"B"]]] as [String:Any]]
                    if n % gap != 0 { branches.append(["id":n*10+1,"teams":[["name":"A"]]]) }
                    rows.append(["item_number":n,"volume":"1","number":String(n),"branches":branches])
                }
                let editions = Edition.parse(rows)
                let groups = TranslationGroup.groups(editions)
                let chosen = TranslationGroup.automatic(editions,groups:groups,preferred:"team.a")
                precondition(chosen.map(\.order) == Array(1...count))
                precondition(chosen.allSatisfy{$0.team == ($0.order % gap == 0 ? "B" : "A")})
                checks += 1
            }
        }
        print("AUDIT 08 translation fallback and order combinations passed",checks)
        let settings = Set(CloudSnapshot.limits.keys).union(CloudSnapshot.switches)
        let keys = ["reader.mode","reader.noPrefetch","reader.noBackSwipe","reader.chapterArrows","reader.background","reader.gap","reader.tapEdges","reader.counter","reader.awake","reader.startHidden"]
        precondition(keys.allSatisfy{ settings.contains($0) })
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        for k in CloudSnapshot.readerKeys { prefs.set(1,forKey:k) }
        prefs.set(16,forKey:"reader.gap")
        prefs.set(3,forKey:"reader.background")
        var configured = base
        configured.readerOptions = CloudSnapshot.options(prefs)
        let encoded = try JSONEncoder().encode(configured)
        let validated = try CloudSnapshot.decode(encoded,owner:uid,origin:origin)
        let merged = try base.combined(with:validated,base:base,origin:origin)
        precondition(merged.readerOptions == configured.readerOptions && merged.readerOptions?.count == 12)
        configured.readerOptions?["reader.gap"] = 6
        let invalid = try JSONEncoder().encode(configured)
        precondition((try? CloudSnapshot.decode(invalid,owner:uid,origin:origin)) == nil)
        print("AUDIT 09 reader settings",keys.filter{settings.contains($0)}.count,"of",keys.count)
    }
}
#endif
