import Foundation

struct CloudConflict:Error {
    static func check(_ actual:Data?,against expected:Data?) throws {
        if actual != expected { throw CloudConflict() }
    }
}

enum StatsSchedule {
    static let period:TimeInterval = 24 * 3600
    static func due(last:Double,now:Double) -> Bool {
        last <= 0 || last > now || now-last >= period
    }
}

struct CloudSnapshot:Codable,Equatable {
    var schema = 1
    let owner:Int
    var reset:UUID?
    var values:[String:Int]
    var history:[Visit]
    var places:[String:Spot]
    var pins:Set<String>
    var watches:[Followed]
    var stats:ReadingArchive
    // Optional fields keep v1 backups readable in both directions. Missing
    // entries alone are never evidence of deletion by another device.
    var removedHistory:[String:Date]? = nil
    var pinVersions:[String:Int]? = nil
    var followVersions:[String:Int]? = nil
    var readerOptions:[String:Int]? = nil
    static let readerKeys:Set<String> = ["novel.size","novel.margin","novel.spacing","novel.font","reader.background","reader.gap","reader.chapterArrows",
        "reader.noBackSwipe","reader.tapEdges","reader.counter","reader.awake","reader.startHidden"]
    static let limits = ["novel.size":36,"novel.margin":48,"novel.spacing":22,"novel.font":3,"accent":7,"theme":2,"searchColumns":3,"chapterStyle":2,"reader.mode":2,"reader.background":3,"reader.gap":16,"library.sort":3,"library.filter":4]
    static let switches = ["searchList","library.rows","noAdvance","hideCredits","reader.noPrefetch","reader.noBackSwipe","reader.chapterArrows","reader.tapEdges","reader.counter","reader.awake","reader.startHidden","manualOnly","hideIsland","downloads.wifi","downloads.serial","downloads.foreground","downloads.compress"]
    static func legal(_ key:String,_ value:Int) -> Bool {
        if key == "reader.gap" { return [0,4,8,16].contains(value) }
        guard let limit = limits[key] ?? (switches.contains(key) ? 1 : nil) else { return false }
        return (0...limit).contains(value) && (key != "searchColumns" || value >= 2)
    }
    static func options(_ defaults:UserDefaults) -> [String:Int] {
        var result = [String:Int]()
        for k in readerKeys {
            let raw = (defaults.object(forKey:k) as? Int) ?? ["novel.size":20,"novel.margin":20,"novel.spacing":15,"reader.chapterArrows":1][k] ?? 0
            result[k] = legal(k,raw) ? raw : 0
        }
        return result
    }
    static func placeKey(_ uid:Int,_ id:String) -> String { "place.\(uid)."+id }
    static func pinKey(_ uid:Int) -> String { "library.pins.\(uid)" }
    static func decode(_ data:Data,owner:Int,origin:String) throws -> Self {
        guard data.count <= 16*1024*1024 else { throw Problem("Размер копии превышает 16 МБ.") }
        let v = try JSONDecoder().decode(Self.self,from:data)
        func valid(_ book:Book) -> Bool {
            !book.id.isEmpty && book.id.utf8.count < 1024 && !book.id.contains("/") && !book.id.contains("?") &&
                !book.id.contains("#") && (book.cover == nil || book.cover?.scheme == "https")
        }
        guard v.schema == 1,v.owner == owner,v.history.count <= 150,v.watches.count <= 20000,
              v.values.allSatisfy({ !readerKeys.contains($0.key) && legal($0.key,$0.value) }),
              (v.readerOptions ?? [:]).allSatisfy({ readerKeys.contains($0.key) && legal($0.key,$0.value) }),
              [v.pinVersions,v.followVersions].allSatisfy({ versions in
                  (versions ?? [:]).allSatisfy { !$0.key.isEmpty && (1...1_000_000_000).contains($0.value) }
              }),
              (v.removedHistory ?? [:]).allSatisfy({ !$0.key.isEmpty && $0.value.timeIntervalSince1970.isFinite }),
              Set(v.history.map(\.id)).count == v.history.count,Set(v.watches.map(\.id)).count == v.watches.count,
              v.watches.allSatisfy({ $0.owner == owner && valid($0.book) && (0...1_000_000).contains($0.count) }),
              v.history.allSatisfy({ visit in
                  guard valid(visit.book), (1...1_000_000).contains(visit.page) else { return false }
                  guard let spot = v.places[visit.id] else { return true }
                  return spot.item == visit.edition.id && spot.page == visit.page && (0...1).contains(spot.fraction)
              }) else { throw Problem("Копия повреждена или принадлежит другому профилю.") }
        _ = try v.stats.merged(into:ActivityData(),owner:owner,origin:origin)
        return v
    }
    #if !SYNC_TESTS
    @MainActor static func capture(_ uid:Int,origin:String,base:Self?) -> Self {
        let d = UserDefaults.standard
        var values = ["accent":3,"theme":0,"searchColumns":3,"chapterStyle":0,"reader.mode":0,"library.sort":0,"library.filter":0]
        for k in limits.keys where !readerKeys.contains(k) && d.object(forKey:k) != nil { values[k] = d.integer(forKey:k) }
        for k in switches where !readerKeys.contains(k) { values[k] = d.bool(forKey:k) ? 1 : 0 }
        let history = Visit.list(uid)
        var spots = [String:Spot]()
        for v in history {
            let key = placeKey(uid,v.id)
            if let p = Spot.read(key),p.item == v.edition.id,p.page == v.page { spots[v.id] = p }
        }
        let watches = Following.shared.entries.filter{$0.owner == uid}.sorted{$0.id < $1.id}
        let removed = Visit.cuts(uid)
        return Self(owner:uid,reset:base?.reset,values:values,history:history,places:spots,
                    pins:Set(d.stringArray(forKey:pinKey(uid)) ?? []),watches:watches,
                    stats:ReadingArchive(owner:uid,data:ReadingMeter.read(uid),origin:origin),
                    removedHistory:removed.isEmpty ? nil : removed,pinVersions:base?.pinVersions,
                    followVersions:base?.followVersions,readerOptions:options(d))
    }
    #endif
    // Advance a per-title generation only on an actual local change relative to
    // the last applied snapshot. Equal generations prefer presence over absence.
    private static func membership(_ local:Set<String>,_ remote:Set<String>,_ before:Set<String>,
                                   _ current:[String:Int]?,_ incoming:[String:Int]?,_ previous:[String:Int]?)
        -> (Set<String>,[String:Int]?) {
        var generations = (previous ?? [:]).merging(current ?? [:],uniquingKeysWith:max)
        for id in before.symmetricDifference(local) {
            let old = previous?[id] ?? 0
            generations[id] = max(generations[id] ?? 0,old+1)
        }
        let included = local.union(remote).filter { id in
            let l = generations[id] ?? 0, r = incoming?[id] ?? 0
            if l == r { return true }
            return l > r ? local.contains(id) : remote.contains(id)
        }
        generations.merge(incoming ?? [:],uniquingKeysWith:max)
        return (included,generations.isEmpty ? nil : generations)
    }
    func combined(with other:Self,base:Self?,origin:String) throws -> Self {
        if let base,other.reset != base.reset { return other }
        var result = self
        result.reset = other.reset
        for (k,v) in other.values where base == nil || values[k] == base?.values[k] { result.values[k] = v }
        var prefs = readerOptions ?? [:]
        for (k,v) in other.readerOptions ?? [:] {
            if base == nil || prefs[k] == base?.readerOptions?[k] ||
                (base?.readerOptions?[k] == nil && (prefs[k] ?? 0) == 0) {
                prefs[k] = v
            }
        }
        result.readerOptions = prefs.isEmpty ? nil : prefs
        (result.pins,result.pinVersions) = Self.membership(pins,other.pins,base?.pins ?? [],
            pinVersions,other.pinVersions,base?.pinVersions)
        let (following,generations) = Self.membership(Set(watches.map(\.id)),Set(other.watches.map(\.id)),
            Set((base?.watches ?? []).map(\.id)),followVersions,other.followVersions,base?.followVersions)
        result.followVersions = generations
        var joined = [String:Followed]()
        for w in watches + other.watches where following.contains(w.id) {
            if let local = joined[w.id] {
                if local.last > w.last { continue }
                if local.last == w.last {
                    // A chapter can leave moderation without moving the latest order.
                    let a = local.checkedAt ?? .distantPast
                    let b = w.checkedAt ?? .distantPast
                    if a > b || (a == b && local.count <= w.count) { continue }
                }
            }
            joined[w.id] = w
        }
        result.watches = joined.values.sorted{$0.id < $1.id}
        var cuts = (base?.removedHistory ?? [:]).merging(removedHistory ?? [:],uniquingKeysWith:max)
        cuts.merge(other.removedHistory ?? [:],uniquingKeysWith:max)
        result.removedHistory = cuts.isEmpty ? nil : cuts
        let local = Dictionary(history.map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        let remote = Dictionary(other.history.map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        var union = [Visit]()
        var spots = [String:Spot]()
        for id in Set(local.keys).union(remote.keys) {
            let left = local[id], right = remote[id]
            let useLocal = (left?.date ?? .distantPast) > (right?.date ?? .distantPast)
            guard let newest = useLocal ? left : right else { continue }
            if let removed = cuts[id], newest.date <= removed { continue }
            union.append(newest)
            spots[id] = useLocal ? places[id] : other.places[id]
        }
        result.history = Array(union.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }.prefix(150))
        result.places = spots.filter { pair in result.history.contains(where:{$0.id == pair.key}) }
        let merged = try other.stats.merged(into:stats.data,owner:owner,origin:origin)
        result.stats = ReadingArchive(owner:owner,data:merged,origin:origin)
        return result
    }
    #if !SYNC_TESTS
    @MainActor func apply(over local:Self,origin:String,replace:Bool) throws {
        let d = UserDefaults.standard
        if stats != local.stats {
            try ReadingMeter.replace(try stats.merged(into:ActivityData(),owner:owner,origin:origin),owner:owner)
        }
        if replace {
            OfflineSync.shared.forget(owner)
            Visit.erase(owner,explicit:false)
        } else {
            for visit in local.history where !history.contains(where:{$0.id == visit.id}) {
                Visit.erase(owner,book:visit.id,explicit:false)
            }
        }
        Visit.recordCuts(removedHistory ?? [:],owner)
        Visit.save(owner,history)
        for v in history {
            (places[v.id] ?? Spot(v.edition.id,v.page)).write(Self.placeKey(owner,v.id))
        }
        d.set(pins.sorted(),forKey:Self.pinKey(owner))
        if watches != local.watches {
            Following.shared.entries = Following.shared.entries.filter{$0.owner != owner} + watches
        }
        let settings = values.merging(readerOptions ?? [:],uniquingKeysWith:{ _,new in new })
        let oldSettings = local.values.merging(local.readerOptions ?? [:],uniquingKeysWith:{ _,new in new })
        for (k,v) in settings where oldSettings[k] != v {
            if Self.switches.contains(k) { d.set(v == 1,forKey:k) }
            else if Self.limits[k] != nil { d.set(v,forKey:k) }
        }
        if ["downloads.wifi","downloads.serial","downloads.foreground"].contains(where:{values[$0] != local.values[$0]}) {
            Shelf.shared.policyChanged()
        }
        NotificationCenter.default.post(name:.cloudApplied,object:nil)
    }
    #endif
}
extension Notification.Name {
    static let cloudApplied = Notification.Name("RanobeLib.CloudApplied")
}

#if SYNC_TESTS
@main enum SyncChecks {
    static func main() throws {
        precondition(StatsSchedule.due(last:0,now:123))
        precondition(!StatsSchedule.due(last:123,now:123+86399))
        precondition(StatsSchedule.due(last:123,now:123+86400))
        precondition(StatsSchedule.due(last:123,now:120))
        let uid = 42,device = UUID().uuidString
        let stats = ReadingArchive(owner:uid,data:ActivityData(),origin:device)
        let book = Book(["media":["slug_url":"1-title","name":"Title"]])!
        let edition = Edition(id:7,order:1,volume:"1",num:"1",branch:2,team:"test")
        let past = Visit(book:book,edition:edition,page:2,date:Date(timeIntervalSince1970:100))
        let recent = Visit(book:book,edition:edition,page:8,date:Date(timeIntervalSince1970:200))
        let original = CloudSnapshot(owner:uid,values:["theme":0,"accent":3],history:[past],
             places:[book.id:Spot(7,2)],pins:["a","b"],watches:[],stats:stats)
        var a = original,b = original
        a.pins.remove("a")
        a.values["theme"] = 1
        b.history = [recent]
        b.places[book.id] = Spot(7,8)
        b.values["accent"] = 2
        b.pins.insert("c")
        let result = try a.combined(with:b,base:original,origin:device)
        precondition(result.history.first?.page == 8 && result.places[book.id]?.page == 8)
        precondition(result.pins == ["b","c"] && result.values == ["theme":1,"accent":2])
        let repeated = try result.combined(with:result,base:result,origin:device)
        precondition(result == repeated)
        let data = try JSONEncoder().encode(result)
        let copy = try CloudSnapshot.decode(data,owner:uid,origin:device)
        precondition(copy == result)
        precondition((try? CloudSnapshot.decode(data,owner:11,origin:device)) == nil)
        b.values["privateReading"] = 1
        let bad = try JSONEncoder().encode(b)
        precondition((try? CloudSnapshot.decode(bad,owner:uid,origin:device)) == nil)
        var restored = original
        restored.reset = UUID()
        let rollback = try result.combined(with:restored,base:result,origin:device)
        precondition(rollback == restored)
        let empty = try BookmarkRecord.parse(["data":NSNull()],owner:7)
        let historyOnly = try BookmarkRecord.parse(["data":["id":102,"status":0,"progress":6]],owner:7)
        precondition(empty == nil && historyOnly == nil)
        let entry = try BookmarkRecord.parse(["data":["id":102,"status":2,"item_id":902,"user_id":7]],owner:7)
        precondition(entry?.id == 102 && entry?.mark.item == 902 && entry?.mark.status == 2)
        do {
            _ = try BookmarkRecord.parse(["data":["id":102,"status":2,"user_id":8]],owner:7)
            preconditionFailure("Accepted another account")
        } catch is Problem {}
        let payload = BookmarkRecord.addition(slug:"test",folder:3)
        let addition = payload["bookmark"] as? Object
        precondition(addition?.count == 1 && addition?["status"] as? Int == 3)
        print("Sync and bookmark checks passed")
    }
}
#endif
