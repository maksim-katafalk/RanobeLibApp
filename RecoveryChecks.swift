#if RECOVERY_TESTS
import SwiftUI
import Foundation

@MainActor final class EventLog {
    static let shared = EventLog()
    enum Area { case sync }
    func write(_ a:Area,_ message:StaticString,error:Error) {}
}
@MainActor final class Shelf {
    static let shared = Shelf()
    func remember(_ mark:Mark?,_ book:Book,_ uid:Int){}
}
// Only the HTTP service is simulated. The actual request sequence and guards
// are the app's Service.update, .mark, .bookmark and .reserveBookmark.
@MainActor final class Service {
    var user:Int? = 42
    var books:[Book] = []
    var bookmarkWrites = Set<String>()
    var warning:String?
    var page = 2, status = 1, remoteItem = 7
    var failRead = false
    var writes = 0
    var failBefore = false, failAfter = false
    func request(_ path:String,body:Object? = nil) async throws -> Object {
        if path == "/auth/me" { return ["data":["id":42]] }
        if path.hasSuffix("/bookmark") {
            if failRead { failRead = false; throw URLError(.timedOut) }
            return ["data":["user_id":42,"item_id":remoteItem,"status":status,"progress":page,"updated_at":"p\(page)"] as Object]
        }
        precondition(path == "/bookmarks")
        if failBefore { failBefore = false; throw Problem("503",retryable:true) }
        let params = body!["bookmark"] as! Object
        page = number(params["progress"])!
        writes += 1
        if failAfter { failAfter = false; throw URLError(.networkConnectionLost) }
        return [:]
    }
}
@MainActor final class Box {
    var value:Mark? = Mark(item:7,status:1,page:2,updated:"p2")
    var binding:Binding<Mark?> { Binding(get:{self.value},set:{self.value = $0}) }
}
@main enum FinalCheck {
    @MainActor static func main() async throws {
        let d = UserDefaults.standard
        for key in ["privateReading","manualOnly","pendingPositions.v1"] { d.removeObject(forKey:key) }
        let uid = 42, origin = UUID().uuidString
        let book = Book(["media":["slug_url":"1-A","name":"A"]])!
        let e = Edition(id:7,order:1,volume:"1",num:"1",branch:2,team:"test")
        let key = CloudSnapshot.placeKey(uid,book.id)
        let q = OfflineSync.shared
        for mode in 0...8 {
            q.forget(uid)
            let writer = ProgressWriter(), api = Service(), box = Box()
            let mark = box.binding
            let p = Spot(7,8)
            p.write(key)
            api.failBefore = mode == 0
            api.failAfter = mode != 0
            writer.offer(api,book,mark,e,p,10)
            writer.flush(api,book,mark)
            for _ in 0..<100 where writer.note == nil { try await Task.sleep(for:.milliseconds(10)) }
            precondition(q.entries.count == 1)
            if mode == 0 {
                for _ in 0..<55 where !q.entries.isEmpty { try await Task.sleep(for:.milliseconds(100)) }
                print("FINAL auto retry 503, no manual drain. Server",api.page,"writes",api.writes,"queue",q.entries.count)
                precondition(api.page == 8 && api.writes == 1 && q.entries.isEmpty && box.value?.page == 8)
            } else if mode == 1 {
                await q.drain(api)
                print("FINAL lost reply, same page. Server",api.page,"writes",api.writes,"queue",q.entries.count)
                precondition(api.writes == 1 && q.entries.isEmpty && box.value?.page == 8)
            } else if mode == 2 {
                // Next settled turn before the first timer, same order as Reading.change
                q.forget(uid,book.id)
                let p9 = Spot(7,9)
                p9.write(key)
                writer.offer(api,book,mark,e,p9,10)
                try await Task.sleep(for:.milliseconds(1700))
                print("FINAL lost reply + advance before retry. Local",Spot.read(key)?.page ?? -1,"server",api.page,"queue",q.entries.count,"notice",writer.note ?? "none")
                let p10 = Spot(7,10)
                p10.write(key)
                writer.offer(api,book,mark,e,p10,10)
                writer.flush(api,book,mark)
                try await Task.sleep(for:.milliseconds(100))
                print("FINAL following turn. Local",Spot.read(key)?.page ?? -1,"server",api.page,"queue",q.entries.count,"writes",api.writes)
                precondition(api.page == 10 && api.writes == 3 && q.entries.isEmpty && box.value?.page == 10)
            } else if mode >= 4 {
                q.forget(uid,book.id)
                if mode == 4 { api.page = 4 }
                if mode == 6 { api.failRead = true }
                if mode == 7 { api.status = 2 }
                if mode == 8 { api.remoteItem = 8 }
                let next = Spot(7,mode == 5 ? 2 : 9)
                next.write(key)
                writer.offer(api,book,mark,e,next,10)
                writer.flush(api,book,mark)
                for _ in 0..<100 where writer.note == nil && api.writes == 1 { try await Task.sleep(for:.milliseconds(10)) }
                switch mode {
                case 5:
                    precondition(api.page == 2 && api.writes == 2)
                    print("FINAL lost reply then return to original position passed")
                case 6:
                    precondition(q.entries.first?.unconfirmed?.page == 8 && q.entries.first?.spot.page == 9)
                    let restored = OfflineSync()
                    q.forget(uid)
                    await restored.drain(api)
                    precondition(api.page == 9 && api.writes == 2 && restored.entries.isEmpty)
                    print("FINAL lost reply, failed verification, queue reload and recovery passed")
                default:
                    precondition(api.writes == 1 && api.page == (mode == 4 ? 4 : 8) && writer.note != nil)
                    print("FINAL remote page, folder or edition edit protected",mode)
                }
            } else {
                api.page = 4
                await q.drain(api)
                precondition(api.writes == 1 && api.page == 4 && q.entries.isEmpty && api.warning != nil)
                print("FINAL protected remote edit and no duplicate POST")
            }
        }
        let stats = ReadingArchive(owner:uid,data:ActivityData(),origin:origin)
        let base = CloudSnapshot(owner:uid,values:[:],history:[],places:[:],pins:[],watches:[],stats:stats)
        let oldBytes = try JSONEncoder().encode(base)
        let old = try CloudSnapshot.decode(oldBytes,owner:uid,origin:origin)
        precondition(old.readerOptions == nil && old.pinVersions == nil && old.removedHistory == nil)
        var a = base, b = base
        for n in 1...180 {
            let item = Book(["media":["slug_url":"\(n)-test","name":"test"]])!
            let v = Visit(book:item,edition:e,page:2,date:Date(timeIntervalSince1970:Double(n)))
            if n % 2 == 0 { a.history.append(v); a.pins.insert(item.id) }
            else { b.history.append(v); b.pins.insert(item.id) }
        }
        let aSent = try a.combined(with:base,base:base,origin:origin)
        let bSent = try b.combined(with:base,base:base,origin:origin)
        let merged = try a.combined(with:bSent,base:base,origin:origin)
        let reverse = try b.combined(with:aSent,base:base,origin:origin)
        precondition(merged == reverse && merged.history.count == 150 && merged.pins.count == 180)
        precondition(merged.history.last?.date == Date(timeIntervalSince1970:31))
        let same = try merged.combined(with:merged,base:merged,origin:origin)
        precondition(same == merged)
        print("FINAL legacy v1 read, two-way merge, newest 150 of 180 retained, 180 pins, idempotent")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:work) }
        var invalid = LocalIndex<DownloadBatch>(work)
        do { _ = try invalid.load(); preconditionFailure("directory should not decode") } catch {}
        do { try invalid.save([]); preconditionFailure("write after read failure") } catch {}
        print("FINAL blocked writes after read error")
        let url = work.appendingPathComponent("jobs.json")
        var index = LocalIndex<DownloadBatch>(url)
        _ = try index.load()
        let job = DownloadBatch(id:UUID(),owner:uid,book:book,baseline:nil,pending:[],expected:[e.id])
        try index.save([job])
        try Data("[".utf8).write(to:url)
        var after = LocalIndex<DownloadBatch>(url)
        let restored = try after.load()
        precondition(restored.repaired && restored.rows.count == 1)
        var retry = restored.rows[0]
        precondition(retry.missing([]) == [7])
        _ = retry.requeue([],from:[e])
        try after.save([retry])
        let pending = try after.load()
        precondition(pending.rows[0].pending == [e])
        print("FINAL damaged queue, restart and retry retained edition",pending.rows[0].pending[0].id)
        let empty = SavedChapter(id:UUID(),owner:uid,book:book,edition:e,leaves:[])
        let record = try JSONDecoder().decode(SavedChapter.self,from:JSONEncoder().encode(empty))
        print("FINAL zero-page index row. Errors",job.progress([record]).failed,"missing",job.missing([record]).count,"failed jobs",job.failed.count,"pending",job.pending.count)
        precondition(job.missing([record]) == [e.id] && job.progress([record]).failed == 1)
        let validLeaf = Leaf(["chapter_id":7,"slug":1,"id":1,"width":100,"height":120,"url":"/manga/test/p.jpg"],index:0,item:7)!
        let good = SavedChapter(id:empty.id,owner:uid,book:book,edition:e,leaves:[validLeaf])
        let otherEdition = Edition(id:8,order:2,volume:"1",num:"2",branch:2,team:"test")
        let neighbor = SavedChapter(id:UUID(),owner:uid,book:book,edition:otherEdition,leaves:[validLeaf])
        let path = work.appendingPathComponent("index.json")
        var chapters = LocalIndex<SavedChapter>(path)
        _ = try chapters.load()
        try chapters.save([good,neighbor])
        let broken = try JSONEncoder().encode([record,neighbor])
        try broken.write(to:path)
        let fixed = try chapters.load(accepting:{ !$0.leaves.isEmpty })
        let quarantined = try Data(contentsOf:path.appendingPathExtension("damaged"))
        precondition(fixed.repaired && quarantined == broken && fixed.rows.count == 2 && job.missing(fixed.rows).isEmpty)
        try chapters.save([record,neighbor])
        let partial = try chapters.load(accepting:{ !$0.leaves.isEmpty })
        precondition(partial.rows.map(\.id) == [neighbor.id] && job.missing(partial.rows) == [e.id])
        var recoveredJob = job
        let absent = recoveredJob.requeue(partial.rows,from:[otherEdition,e])
        precondition(absent.isEmpty && recoveredJob.pending == [e])
        try after.save([recoveredJob])
        let reloaded = try after.load()
        precondition(reloaded.rows.first?.pending == [e])
        print("FINAL empty chapter recovered or requeued, valid neighbor preserved")
        print("FINAL completed deterministic probes")
    }
}
#endif
