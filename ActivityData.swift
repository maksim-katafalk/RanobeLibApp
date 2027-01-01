import Foundation

struct ActivityDay:Equatable,Codable {
    var pages = Set<Int>()
    var chapters = Set<Int>()
    var books = Set<String>()
    var seconds = 0
    var sources:[String:Int]?
    func counters(_ origin:String) -> [String:Int] {
        var result = sources ?? [:]
        let remainder = seconds - result.values.reduce(0,+)
        if remainder > 0 { result[origin,default:0] += remainder }
        return result
    }
}

struct ActivityData:Equatable,Codable {
    var days = [Int:ActivityDay]()
    static var calendar:Calendar {
        var c = Calendar(identifier:.gregorian)
        c.timeZone = .current
        c.firstWeekday = 2
        return c
    }
    static func key(_ date:Date) -> Int {
        let c = calendar.dateComponents([.year,.month,.day],from:date)
        return (c.year ?? 0)*10000 + (c.month ?? 0)*100 + (c.day ?? 0)
    }
    static func shift(_ date:Date,_ days:Int) -> Date {
        calendar.date(byAdding:.day,value:days,to:date) ?? date
    }
    mutating func record(_ date:Date,book:String,chapter:Int,page:Int,seconds:Int = 0) {
        let k = Self.key(date)
        days[k,default:ActivityDay()].books.insert(book)
        days[k,default:ActivityDay()].chapters.insert(chapter)
        days[k,default:ActivityDay()].pages.insert(page)
        days[k,default:ActivityDay()].seconds += max(0,seconds)
    }
    func streak(_ now:Date) -> (current:Int,best:Int) {
        var previous:Int?
        var run = 0
        var best = 0
        for k in days.keys.sorted() where k <= Self.key(now) {
            var date = DateComponents()
            date.year = k/10000; date.month = k/100%100; date.day = k%100
            guard let day = Self.calendar.date(from:date) else { continue }
            run = previous == Self.key(Self.shift(day,-1)) ? run+1 : 1
            previous = k
            best = max(best,run)
        }
        let current = previous == Self.key(now) || previous == Self.key(Self.shift(now,-1))
        return (current ? run : 0,best)
    }
    func totals(year:Int) -> ActivityDay {
        var total = ActivityDay()
        for (k,v) in days where k/10000 == year {
            total.pages.formUnion(v.pages)
            total.chapters.formUnion(v.chapters)
            total.books.formUnion(v.books)
            total.seconds += v.seconds
        }
        return total
    }
    func months(year:Int) -> [Int] {
        var seen = Set<Int>()
        var counts = Array(repeating:0,count:12)
        for k in days.keys.sorted() where k/10000 == year {
            let month = k/100%100 - 1
            guard counts.indices.contains(month),let entry = days[k] else { continue }
            for item in entry.chapters where seen.insert(item).inserted { counts[month] += 1 }
        }
        return counts
    }
}
struct ReadingArchive:Equatable,Codable {
    let schema:Int
    let owner:Int
    let data:ActivityData
    enum Invalid:Error { case invalid }
    init(owner:Int,data:ActivityData,origin:String) {
        schema = 1
        self.owner = owner
        var copy = data
        for (k,v) in data.days { copy.days[k]?.sources = v.counters(origin) }
        self.data = copy
    }
    func merged(into local:ActivityData,owner:Int,origin:String) throws -> ActivityData {
        guard schema == 1, owner == self.owner, data.days.count <= 36525 else { throw Invalid.invalid }
        var result = local
        let calendar = ActivityData.calendar
        for (key,incoming) in data.days {
            guard (20000101...21991231).contains(key),
                let date = calendar.date(from:DateComponents(year:key/10000,month:key/100%100,day:key%100)),
                ActivityData.key(date) == key,
                let entries = incoming.sources,entries.count <= 128,
                entries.allSatisfy({UUID(uuidString:$0.key) != nil && (0...172800).contains($0.value)}),
                entries.values.reduce(0,+) == incoming.seconds,
                !incoming.books.isEmpty, incoming.books.allSatisfy({!$0.isEmpty && $0.utf8.count <= 1024}),
                !incoming.pages.isEmpty,!incoming.chapters.isEmpty else { throw Invalid.invalid }
            var value = result.days[key] ?? ActivityDay()
            let counters = value.counters(origin).merging(entries,uniquingKeysWith:max)
            guard counters.count <= 128 else { throw Invalid.invalid }
            value.seconds = counters.values.reduce(0,+)
            value.sources = counters
            value.books.formUnion(incoming.books)
            value.pages.formUnion(incoming.pages)
            value.chapters.formUnion(incoming.chapters)
            result.days[key] = value
        }
        return result
    }
}
#if ACTIVITY_TESTS
@main enum ActivityTests {
    static func main() {
        var log = ActivityData()
        let d = ActivityData.calendar.date(from:DateComponents(year:2026,month:12,day:31))!
        let next = ActivityData.shift(d,1)
        log.record(d,book:"a",chapter:1,page:9,seconds:10)
        log.record(d,book:"a",chapter:1,page:9,seconds:9)
        log.record(d,book:"a",chapter:2,page:10)
        log.record(next,book:"a",chapter:3,page:11)
        let total = log.totals(year:2026)
        precondition(total.books.count == 1 && total.chapters.count == 2 && total.pages.count == 2 && total.seconds == 19)
        precondition(log.months(year:2026)[11] == 2 && log.months(year:2027)[0] == 1)
        precondition(log.streak(next).current == 2)
        precondition(log.streak(ActivityData.shift(next,1)).current == 2)
        precondition(log.streak(ActivityData.shift(next,2)).current == 0)
        precondition(log.streak(ActivityData.shift(next,2)).best == 2)
        let buffer = try! JSONEncoder().encode(log)
        let decoded = try! JSONDecoder().decode(ActivityData.self,from:buffer)
        precondition(decoded.days.count == 2)
        let a = UUID().uuidString, b = UUID().uuidString
        let export = ReadingArchive(owner:42,data:log,origin:a)
        var second = ActivityData()
        second.record(d,book:"a",chapter:1,page:9,seconds:12)
        let merged = try! export.merged(into:second,owner:42,origin:b)
        let repeated = try! export.merged(into:merged,owner:42,origin:b)
        precondition(repeated.totals(year:2026).seconds == 31 && repeated.totals(year:2026).pages.count == 2)
        let back = ReadingArchive(owner:42,data:merged,origin:b)
        log.record(d,book:"a",chapter:1,page:9,seconds:5)
        let roundTrip = try! back.merged(into:log,owner:42,origin:a)
        precondition(roundTrip.totals(year:2026).seconds == 36)
        precondition((try? export.merged(into:log,owner:52,origin:b)) == nil)
        print("Activity checks passed")
    }
}
#endif
