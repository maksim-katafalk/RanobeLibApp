import Foundation
import CoreGraphics
func number(_ value: Any?) -> Int? {
    if let n = value as? Int { return n }
    return (value as? String).flatMap(Int.init)
}

enum GenreNames {
    static func parse(_ raw:Any?) -> [String] {
        let wrapped = raw as? [String:Any]
        let payload = wrapped?["data"] ?? wrapped?["items"] ?? raw
        let rows:[Any]
        if let text = payload as? String { rows = text.components(separatedBy:" · ") }
        else { rows = payload as? [Any] ?? [] }
        var seen = Set<String>()
        var names = [String]()
        for row in rows {
            let item = row as? [String:Any]
            let text = (row as? String) ?? (item?["name"] as? String) ?? (item?["label"] as? String)
            guard let name = text?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !name.isEmpty,seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        return names
    }
}

enum ChapterUnavailable:LocalizedError,Equatable {
    case missing, pending, guest, privateMode, restoring, restricted, fallback
    var errorDescription:String? {
        switch self {
        case .restricted:return "RanobeLib ограничил доступ к этому переводу. Проверьте условия на сайте или выберите другую версию."
        case .fallback:return "Основной сервер не ответил, а на запасном нет публичной версии главы. Повторите попытку позже."
        case .pending:return "RanobeLib ещё проверяет перевод. Попробуйте позже или выберите другую версию."
        case .guest:return "RanobeLib не вернул главу без входа. Попробуйте войти через LibSocial в карточке тайтла."
        case .privateMode:return "В приватном режиме глава запрашивается без аккаунта. RanobeLib не вернул страницы."
        case .restoring:return "Не удалось подтвердить вход в RanobeLib. Проверьте профиль и повторите попытку."
        case .missing:return "RanobeLib не нашёл эту главу. Обновите оглавление или выберите другой перевод."
        }
    }
    static func reason(pending:Bool,privateMode:Bool,member:Bool,hasLogin:Bool) -> Self {
        if pending { return .pending }
        if privateMode { return .privateMode }
        if member { return .missing }
        return hasLogin ? .restoring : .guest
    }
}

struct Edition: Equatable,Identifiable, Codable {
    let id: Int
    let order: Int
    let volume: String
    let num: String
    let branch: Int?
    var team: String
    var caption:String? = nil
    var published:String? = nil
    var inferred:Bool? = nil
    // Older download manifests have no moderation field.
    var pendingReview:Bool? = nil
    var restricted:Bool? = nil
    var accessDate:Date? = nil
    var underReview:Bool { pendingReview == true }
    var limited:Bool { underReview || restricted == true }
    var statusText:String? {
        if underReview { return "На модерации" }
        guard restricted == true else { return nil }
        if let date = accessDate, date > Date() {
            return "Ограничение до " + date.formatted(date:.abbreviated,time:.shortened)
        }
        return "Доступ ограничен"
    }
    var translationTitle:String {
        guard let statusText else { return displayTeam }
        return displayTeam + " · " + statusText
    }
    // A one-off translation switch must never jump to a different volume or an extra.
    func alternatives(in versions:[Edition]) -> [Edition] {
        versions.filter { $0.id != id && $0.order == order && $0.volume == volume &&
            $0.num == num && $0.branch != branch }.sorted { !$0.limited && $1.limited }
    }
    var lineTitle:String {
        guard let caption, !caption.isEmpty else { return title }
        return title + " — " + caption
    }
    var anonymous:Bool { team.hasPrefix("Перевод #") || team.isEmpty }
    var translatorID:String {
        if !anonymous { return "team."+team.lowercased() }
        if let branch,branch > 0 { return "branch.\(branch)" }
        return "anonymous"
    }
    var displayTeam:String {
        if !anonymous { return team }
        if let branch,branch > 0 { return "Ветка №\(branch)" }
        return "Без команды"
    }
    var subtitle:String {
        guard let published else { return displayTeam }
        let pieces = published.prefix(10).split(separator:"-")
        if pieces.count != 3 { return displayTeam }
        return pieces.reversed().joined(separator:".") + " · " + displayTeam
    }
    var title: String { "Том \(volume) · Глава \(num)" }
    var query: [String:String] {
        var result = ["number":num,"volume":volume]
        if let branch { result["branch_id"] = String(branch) }
        return result
    }
    static func unpack(_ data:Any?) -> [[String:Any]]? {
        if let rows = data as? [[String:Any]] { return rows }
        if let block = data as? [String:Any] {
            for key in ["chapters","items","data"] {
                if let rows = block[key] as? [[String:Any]] { return rows }
            }
        }
        return nil
    }
    static func parse(_ rows:[[String:Any]]) -> [Edition] {
        func string(_ v:Any?) -> String? {
            let text = (v as? String ?? (v as? NSNumber)?.stringValue ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        var list = [Edition]()
        var seen = Set<Int>()
        for (index,row) in rows.enumerated() {
            guard let num = string(row["number"]) ?? string(row["number_secondary"]) else { continue }
            let order = number(row["item_number"])
            let volume = string(row["volume"]) ?? "1"
            let variants = unpack(row["branches"]) ?? []
            let branches = variants.isEmpty ? [row] : variants
            for b in branches {
                guard let id = number(b["id"]) ?? number(b["chapter_id"]), id > 0,seen.insert(id).inserted else { continue }
                let teams = (b["teams"] ?? row["teams"]) as? [[String:Any]] ?? []
                let team = teams.compactMap{string($0["name"])}.joined(separator:" · ")
                let name = string(b["name"]) ?? string(row["name"])
                let published = string(b["created_at"]) ?? string(row["created_at"])
                let moderation = (b["moderation"] as? [String:Any]) ?? (row["moderation"] as? [String:Any])
                let pending = string(moderation?["label"]).map { $0.lowercased() == "на модерации" } ?? (number(moderation?["id"]) == 0)
                let access = (b["restricted_view"] as? [String:Any]) ?? (row["restricted_view"] as? [String:Any])
                let locked = access?["is_open"] as? Bool == false
                var date:Date?
                if locked,let raw = string(access?["expired_at"]) {
                    date = (try? Date(raw,strategy:Date.ISO8601FormatStyle(includingFractionalSeconds:true))) ?? (try? Date(raw,strategy:.iso8601))
                }
                list.append(Edition(id:id,order:order ?? number(row["index"]) ?? index+1,
                    volume:volume,num:num,branch:number(b["branch_id"]) ?? number(row["branch_id"]),
                    team:team.isEmpty ? "Перевод #\(id)" : team,caption:name,published:published,inferred:order == nil,pendingReview:pending ? true : nil,
                    restricted:locked ? true : nil,accessDate:date))
            }
        }
        // A team may be omitted on some rows of an otherwise named branch.
        var names = [Int:Set<String>]()
        for entry in list where !entry.anonymous {
            if let branch = entry.branch,branch > 0 { names[branch,default:[]].insert(entry.team) }
        }
        for i in list.indices where list[i].anonymous {
            if let branch = list[i].branch,let labels = names[branch],labels.count == 1,let name = labels.first {
                list[i].team = name
            }
        }
        return list.sorted{$0.order < $1.order}
    }
    static func preferred(_ list:[Edition], matching match:Edition? = nil) -> [Edition] {
        var selected:[Int:Edition] = [:]
        for e in list {
            if let current = selected[e.order],current.limited != e.limited {
                if !e.limited { selected[e.order] = e }
                continue
            }
            if selected[e.order] == nil || (match != nil && (match?.id == e.id ||
              (match?.branch != nil ? match?.branch == e.branch : match?.team == e.team))) { selected[e.order] = e }
        }
        return selected.values.sorted{$0.order < $1.order}
    }
    func neighbor(_ delta:Int, in list:[Edition]) -> Edition? {
        let next = delta > 0 ? list.first(where:{$0.order > order}) : list.last(where:{$0.order < order})
        guard let next else { return nil }
        let same = list.first(where:{$0.order == next.order && $0.branch == branch && (branch != nil || $0.team == team)}) ?? next
        if same.limited,let available = list.first(where:{$0.order == next.order && !$0.limited}) { return available }
        return same
    }
}

struct TranslationGroup:Identifiable {
    let id:String
    let label:String
    let count:Int
    let latest:Int
    static func groups(_ entries:[Edition]) -> [Self] {
        let map = Dictionary(grouping:entries,by:\.translatorID)
        return map.compactMap { key,rows -> Self? in
            guard let last = rows.last else { return nil }
            let name = rows.last(where:{!$0.anonymous})?.team ?? last.displayTeam
            return Self(id:key,label:name,count:Set(rows.map(\.order)).count,latest:last.order)
        }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.latest != $1.latest { return $0.latest > $1.latest }
            return $0.id < $1.id
        }
    }
    static func selection(_ entries:[Edition],groups:[Self],chosen:Set<String>,resume:[Int]) -> Set<String> {
        let ids = Set(groups.map(\.id))
        if chosen.contains("*") { return ids }
        let matches = ids.intersection(chosen)
        if !matches.isEmpty { return matches }
        guard let first = groups.first else { return [] }
        let tied = Set(groups.prefix { $0.count == first.count }.map(\.id))
        for item in resume where tied.count > 1 {
            if let row = entries.first(where:{$0.id == item}), tied.contains(row.translatorID) {
                return [row.translatorID]
            }
        }
        return [first.id]
    }

    // One rendition per site position, including extras and decimal chapters.
    // Rankings are global, so a substitute never displaces the preferred team later.
    static func automatic(_ entries:[Edition], groups:[Self], preferred:String?) -> [Edition] {
        let rank = Dictionary(uniqueKeysWithValues:groups.enumerated().map { ($0.element.id,$0.offset+1) })
        var best = [Int:(priority:Int,entry:Edition)]()
        for row in entries {
            let team = row.translatorID
            let priority = team == preferred ? 0 : (rank[team] ?? Int.max)
            if let current = best[row.order] {
                if current.entry.limited != row.limited {
                    if row.limited { continue }
                } else if current.priority <= priority { continue }
            }
            best[row.order] = (priority,row)
        }
        return best.keys.sorted().compactMap { best[$0]?.entry }
    }
}

struct Leaf: Codable {
    let page:Int
    let id:Int
    let url:URL
    let ratio:Double
    var prose:String? = nil
    var illustration:String? = nil
    init(paragraph:Int,item:Int,text:String,image:String? = nil) {
        id = paragraph
        page = paragraph
        url = URL(fileURLWithPath:"/novel/\(item)/\(paragraph)")
        ratio = 1
        prose = text
        illustration = image
    }
    init?(_ row:[String:Any], index:Int, item:Int) {
        guard number(row["chapter_id"]) == item, number(row["slug"]) == index+1,
              let id = number(row["id"]), let w = number(row["width"]), let h = number(row["height"]),
              w > 0, h > 0, let path = row["url"] as? String,
              let url = Self.location(path) else { return nil }
        self.id = id
        self.url = url
        self.page = index+1
        ratio = Double(h)/Double(w)
    }
    init(copy:Leaf,url:URL) {
        page = copy.page
        id = copy.id
        ratio = copy.ratio
        self.url = url
    }
    static func location(_ path:String) -> URL? {
        let relative = String(path.drop(while:{$0 == "/"}))
        let target = relative.hasPrefix("manga/") ? "https://img3.cdnlibs.org/"+relative : path
        guard let u = URL(string:target), u.scheme == "https", u.user == nil, u.password == nil, u.port == nil,
              ["img3.cdnlibs.org","img2.imglib.info","img3.cdnrulib.link"].contains(u.host ?? ""),
              u.standardized.path.hasPrefix("/manga/") else { return nil }
        return u
    }
}

struct Spot: Equatable,Codable {
    let item:Int
    let page:Int
    let leaf:Int?
    let fraction:Double
    init(_ item:Int, _ page:Int, _ leaf:Int? = nil, _ fraction:Double = 0) {
        self.item = item
        self.page = page
        self.leaf = leaf
        self.fraction = fraction
    }
    static func landing(_ item:Int,pages:[Leaf],backward:Bool,initial:Spot?) -> Spot {
        if backward,let last = pages.last { return Spot(item,last.page,last.id,1) }
        return initial ?? Spot(item,1)
    }
    func write(_ key:String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data,forKey:key)
            UserDefaults.standard.set(data,forKey:key+".\(item)")
        }
    }
    static func read(_ key:String) -> Spot? {
        guard let data = UserDefaults.standard.data(forKey:key) else { return nil }
        return try? JSONDecoder().decode(Self.self,from:data)
    }
}
enum ReaderEdges {
    static func step(_ x:Double) -> Int { x < 0.25 ? -1 : (x > 0.75 ? 1 : 0) }
}

#if READER_TESTS
@main enum ReaderChecks {
    static func main() {
        precondition([0.0,0.24,0.25,0.5,0.75,0.76,1].map(ReaderEdges.step) == [-1,-1,0,0,0,1,1])
        let prose = NovelParser.parse(["content":"<p>А &amp; Б</p><p>Глава 2</p>"],item:8)
        precondition(prose.map{$0.prose ?? ""} == ["А & Б","Глава 2"])
        let nodes:NovelParser.Node = ["type":"doc","content":[["type":"paragraph","content":[["type":"text","text":"А"],["type":"text","text":"Б"]]],["type":"horizontalRule"]] as [NovelParser.Node]]
        let sections = NovelParser.parse(["content":nodes],item:9)
        precondition(sections.count == 2 && sections.first?.prose == "АБ")
        precondition(NovelParser.imageURL("https://example.com/uploads/ranobe/1") == nil)
        precondition(NovelParser.imageURL("/uploads/ranobe/test.png") != nil)
        precondition(NovelParser.parse(["content":NSNull()],item:1).isEmpty)
        print("Ranobe HTML, document nodes and image host checks passed")
        let genres:[Any] = [["name":"  Боевик "],["name":"боевик"],["label":"Комедия"]," ",["name":"Фэнтези"],["name":"Драма"]]
        precondition(GenreNames.parse(["data":genres]) == ["Боевик","Комедия","Фэнтези","Драма"])
        precondition(GenreNames.parse("Драма · Мистика") == ["Драма","Мистика"])
        precondition(GenreNames.parse(nil).isEmpty)
        print("Complete genre list, order and deduplication passed")
        let v = Edition.parse([["number":"7.5","volume":"1","item_number":9,"branches":[["id":123,"branch_id":5],["id":124,"branch_id":6]]],
                               ["number":"9","volume":"1","item_number":11,"branches":[["id":125,"branch_id":6],["id":126,"branch_id":5]]],
                               ["number":"10","volume":"1","item_number":12,"branches":[["id":127]]]])
        let named = Edition.parse([["number":"1","branches":[["id":17,"branch_id":5,"teams":[["name":"Team"]]]]],["number":"2","branches":[["id":18,"branch_id":5]]]])
        precondition(named.count == 2 && named[1].team == "Team" && TranslationGroup.groups(named).count == 1)
        let pendingRows = Edition.parse([["number":"1","volume":"1","item_number":1,
            "branches":[["id":17,"branch_id":NSNull(),"moderation":["id":0,"label":"На модерации"] as [String:Any],
                         "teams":[["name":"A"]]],["id":18,"branch_id":42,"teams":[["name":"B"]]]] as [[String:Any]]]])
        precondition(pendingRows.count == 2 && pendingRows[0].underReview && !pendingRows[1].underReview)
        precondition(pendingRows[0].query == ["volume":"1","number":"1"])
        let automatic = TranslationGroup.automatic(pendingRows,groups:TranslationGroup.groups(pendingRows),preferred:"team.a")
        precondition(automatic.map(\.id) == [18])
        precondition(Edition.preferred(pendingRows,matching:pendingRows[0]).first?.id == 18)
        precondition(TranslationGroup.automatic([pendingRows[0]],groups:[],preferred:nil).count == 1)
        precondition(ChapterUnavailable.reason(pending:true,privateMode:false,member:true,hasLogin:true) == .pending)
        precondition(ChapterUnavailable.reason(pending:false,privateMode:true,member:true,hasLogin:true) == .privateMode)
        precondition(ChapterUnavailable.reason(pending:false,privateMode:false,member:false,hasLogin:false) == .guest)
        precondition(ChapterUnavailable.reason(pending:false,privateMode:false,member:true,hasLogin:true) == .missing)
        let locked = Edition.parse([["number":"1","volume":"1","item_number":1,
            "branches":[["id":19,"branch_id":7,"restricted_view":["is_open":false,"expired_at":"2027-01-13T17:00:00.000000Z"] as [String:Any]]] as [[String:Any]]]])[0]
        precondition(locked.limited && !locked.underReview && locked.accessDate != nil)
        let versions = [locked] + pendingRows
        let previous = Edition(id:16,order:0,volume:"1",num:"0",branch:7,team:"C")
        precondition(previous.neighbor(1,in:versions)?.id == 18)
        precondition(previous.neighbor(1,in:[locked])?.id == 19)
        precondition(TranslationGroup.automatic(versions,groups:[],preferred:locked.translatorID).map(\.id) == [18])
        precondition(locked.alternatives(in:versions).map(\.id) == [18,17])
        let otherVolume = Edition(id:20,order:1,volume:"2",num:"1",branch:8,team:"C")
        let sameRoute = Edition(id:21,order:1,volume:"1",num:"1",branch:7,team:"D")
        precondition(locked.alternatives(in:[otherVolume,sameRoute] + v).isEmpty)
        let oldData = Data(#"{"id":15,"order":1,"num":"1","volume":"1","team":"Old"}"#.utf8)
        let oldEntry = try! JSONDecoder().decode(Edition.self,from:oldData)
        precondition(!oldEntry.limited && oldEntry.statusText == nil)
        precondition(ChapterUnavailable.reason(pending:false,privateMode:false,member:false,hasLogin:true) == .restoring)
        print("Moderation, restricted access, older manifests, translation alternatives and chapter status checks passed")
        let groups = TranslationGroup.groups(v)
        precondition(groups.count == 3 && groups[0].count == 2)
        precondition(TranslationGroup.selection(v,groups:groups,chosen:[],resume:[]) == [groups[0].id])
        precondition(TranslationGroup.selection(v,groups:groups,chosen:["old"],resume:[124]) == ["branch.6"])
        precondition(TranslationGroup.selection(v,groups:groups,chosen:["branch.5","branch.6"],resume:[127]).count == 2)
        precondition(TranslationGroup.selection(v,groups:groups,chosen:["*"],resume:[]).count == 3)
        precondition(TranslationGroup.automatic(v,groups:groups,preferred:"branch.6").map(\.id) == [124,125,127])
        // Regression: a saved page from a short run must not restrict the rest of the table.
        let counts = [17,39,88,130]
        let mix = counts.enumerated().flatMap { team,total in
            (0..<total).map { i in
                let pos = counts.prefix(team).reduce(0,+)+i+1
                return Edition(id:pos,order:pos,volume:"1",num:String(pos),branch:nil,team:"t\(team)")
            }
        }
        var variants = mix
        for id in 500...640 {
            variants.append(Edition(id:id,order:200,volume:"1",num:"200",branch:nil,team:"t0"))
        }
        let ranked = TranslationGroup.groups(variants)
        let favorite = TranslationGroup.selection(variants,groups:ranked,chosen:[],resume:[1])
        precondition(favorite == ["team.t3"] && ranked.first?.count == 130)
        let full = TranslationGroup.automatic(variants,groups:ranked,preferred:favorite.first)
        precondition(full.map(\.id) == Array(1...274) && full[199].team == "t3")
        precondition(TranslationGroup.selection(variants,groups:ranked,chosen:["team.t1"],resume:[1]) == ["team.t1"])
        precondition(v.count == 5 && v[0].query["number"] == "7.5")
        precondition(v[0].neighbor(1,in:v)?.id == 126 && v[2].neighbor(-1,in:v)?.id == 124)
        precondition(v[4].query["branch_id"] == nil && v[4].neighbor(1,in:v) == nil)
        let page:[String:Any] = ["id":1,"slug":1,"chapter_id":123,"url":"//manga/a/b.jpg","width":690,"height":19040]
        let image = Leaf(page,index:0,item:123)
        precondition(image?.url.absoluteString == "https://img3.cdnlibs.org/manga/a/b.jpg")
        precondition((image?.ratio ?? 0) > 27 && Leaf(page,index:0,item:124) == nil)
        precondition(Leaf.location("http://other.example/manga/") == nil)
        let testPages = [image!]
        precondition(Spot.landing(123,pages:testPages,backward:true,initial:nil) == Spot(123,1,1,1))
        precondition(Spot.landing(123,pages:testPages,backward:false,initial:nil) == Spot(123,1))
        precondition(Spot.landing(123,pages:testPages,backward:false,initial:Spot(123,1,1,0.6)).fraction == 0.6)
        let key = UUID().uuidString
        Spot(123,1,1,0.42).write(key)
        Spot(124,4).write(key)
        precondition(Spot.read(key)?.item == 124 && Spot.read(key+".123")?.fraction == 0.42)
        precondition(PageRules.suspicious("Подписывайтесь на наш канал! t.me/team"))
        precondition(!PageRules.suspicious("Я переводчик. Встретимся завтра?"))
        var third = page
        third["slug"] = 3
        third["id"] = 3
        let pages = [image!,Leaf(third,index:2,item:123)!]
        precondition(PageRules.index(pages,at:2) == 1 && pages[1].page == 3)
        let stored = try! JSONEncoder().encode(pages)
        let restored = try! JSONDecoder().decode([Leaf].self,from:stored)
        precondition(restored[1].page == 3)
        UserDefaults.standard.set(true,forKey:"privateReading")
        precondition(!Privacy.autoSync)
        UserDefaults.standard.removeObject(forKey:"privateReading")
        let stats = ReadingStats(["totals":["manga_chapters":99],
           "periods":["last_7_days":["totals":["manga_chapters":"4"],"time":["manga":"15 мин"]]],
           "charts":["last_7_days":["manga":[1,0,0,2,0,1,0],"labels":["пн","вт","ср","чт","пт","сб","вс"]]]])
        precondition(stats.periods["all_time"]?.chapters == 99)
        precondition(stats.periods["last_7_days"]?.values.reduce(0,+) == 4)
        precondition(stats.periods["last_7_days"]?.time == "15 мин")
        precondition(ReadingStats([:]).periods.isEmpty)
        let flat = Edition.parse([["id":44,"volume":2,"number":"4.5","index":8,"name":"Выбор","created_at":"2026-01-03T11:00:00Z"]])
        precondition(flat.count == 1 && flat[0].inferred == true && flat[0].subtitle.hasPrefix("03.01.2026"))
        precondition(Edition.preferred(v,matching:v[1]).map(\.id) == [124,125,127])
        precondition(Edition.unpack(["items":[["id":1]]])?.count == 1 && Edition.unpack([])?.isEmpty == true)
        precondition(PageRules.suspicious("КЛИН & ТАЙП: А ПЕРЕВОД: Б БЕТА: В НАМ НУЖНЫ: КЛИНЕРЫ (ОБУЧАЕМ) ТАЙПЕРЫ ПО ПОВОДУ ВСТУПЛЕНИЯ ПИСАТЬ ВК: VK.COM/GROUP DISCORD: TINY.CC/GROUP"))
        precondition(PageRules.suspicious("HAМ HУЖHЫ KЛИHEPЫ TAЙПEPЫ OБУЧAEM"))
        precondition(PageRules.suspicious("КЛИН & ТАЙП ПЕРЕВОД БЕТА"))
        precondition(PageRules.suspicious("По поводу вступления писать VK . COM / team"))
        precondition(!PageRules.suspicious("Учитель, нам нужны новые книги. Перевод пока не готов."))
        precondition(!PageRules.suspicious("Редактор перевода пришел в клинику."))
        precondition(!PageRules.suspicious("Выбери класс бета-тестера."))
        // Shared production geometry, including the two seams of a one-page chapter.
        let a = ReaderChapter(edition:v[0],pages:[image!])
        let b = ReaderChapter(edition:v[2],pages:[image!])
        let c = ReaderChapter(edition:v[4],pages:[image!])
        let screen = CGSize(width:393,height:852)
        for mode in 0...2 {
            func lane(_ rows:[ReaderChapter],_ before:Edition?,_ after:Edition?) -> ReadingLane {
                ReadingLane(rows,before:before,after:after,filter:true,mode:mode,viewport:screen,gap:8)
            }
            let single = lane([b],a.edition,c.edition)
            let both = lane([a,b,c],nil,nil)
            let fallback = Spot(b.edition.id,1)
            precondition(both.cells.count == 5 && both.indices.count == 5)
            precondition(both.cells[1].content.key == .boundary(a.edition.id,b.edition.id))
            precondition(both.cells[3].content.key == .boundary(b.edition.id,c.edition.id))
            for i in both.cells.indices {
                let frame = both.cells[i].frame
                precondition(both.index(mode == 0 ? frame.midY : frame.midX) == i)
                if i > 0 {
                    let previous = both.cells[i-1].frame
                    precondition(mode == 0 ? previous.maxY == frame.minY :
                                 mode == 1 ? previous.maxX == frame.minX : previous.minX == frame.maxX)
                }
            }
            for i in single.cells.indices {
                let original = single.cells[i].frame.origin
                let anchored = both.anchored(from:single,offset:original,fallback:fallback)
                precondition(anchored == both.cells[i+1].frame.origin)
                precondition(single.anchored(from:both,offset:anchored,fallback:fallback) == original)
            }
            if mode == 0 {
                let middle = CGPoint(x:0,y:single.cells[0].frame.minY+298.5)
                let kept = both.anchored(from:single,offset:middle,fallback:fallback)
                precondition(kept.y == both.cells[1].frame.minY+298.5)
            } else {
                // Simulate a fetch completing with a page and a divider both
                // visible. Neither the swipe nor its reverse should snap.
                let extended = lane([b,c],a.edition,nil)
                for x:CGFloat in [0.25,143.5,196.5,305,469.5,589.5,774.75] {
                    let partial = CGPoint(x:x,y:0)
                    let added = extended.anchored(from:single,offset:partial,fallback:fallback)
                    precondition(added.x == x + (mode == 2 ? screen.width : 0))
                    let expanded = both.anchored(from:extended,offset:added,fallback:fallback)
                    precondition(expanded.x == x + screen.width)
                    precondition(single.anchored(from:both,offset:expanded,fallback:fallback) == partial)
                }
            }
        }
        print("Partial swipes across both sides of the divider passed in LTR and RTL")
        for reverse in [false,true] {
            var window:ClosedRange<Int>?
            var changes = 0
            let pages = Array(0...75) + Array((0...74).reversed())
            for pageNumber in pages {
                let first = reverse ? 75-pageNumber : pageNumber
                for d in [0,1,0,1,0,1] {
                    let last = min(75,max(0,first + (reverse ? -d : d)))
                    let next = PageWindow.range(first:first,last:last,count:76,keeping:window)
                    if next != window { changes += 1 }
                    precondition(next.contains(first) && next.contains(last))
                    precondition(next.contains(max(0,min(first,last)-1)) && next.contains(min(75,max(first,last)+1)))
                    precondition(next.lowerBound >= 0 && next.upperBound < 76 && next.count <= 6)
                    window = next
                }
            }
            precondition(changes < 110)
        }
        for sign:CGFloat in [-1,1] {
            let drag = HorizontalDrag(start:800,width:400,count:5)
            let x = drag.position(translation:-60*sign)
            precondition(drag.destination(x:x,velocity:0,cancelled:false) == 800)
            precondition(drag.destination(x:x,velocity:1200*sign,cancelled:true) == 800)
            precondition(drag.position(translation:-999*sign) == 800+400*sign)
            let target = drag.destination(x:x,velocity:1200*sign,cancelled:false)
            precondition(target == 800+400*sign)
            for hz in [60.0,90.0,120.0] {
                for speed:CGFloat in [0,500,1300,5200] {
                    let glide = HorizontalGlide(from:x,to:target,velocity:speed*sign,width:400)
                    var last = x
                    for frame in 0...40 {
                        let spot = glide.displayed(target:target,elapsed:Double(frame)/hz)
                        precondition((spot-last)*sign >= -0.00001 && (target-spot)*sign >= -0.00001)
                        last = spot
                    }
                    precondition(last == target)
                    let mid = glide.displayed(target:target,elapsed:glide.duration/2)
                    let interrupted = HorizontalDrag(start:mid,width:400,count:5)
                    precondition(interrupted.position(translation:0) == mid)
                    let reverse = interrupted.position(translation:220*sign)
                    precondition(interrupted.destination(x:reverse,velocity:-1000*sign,cancelled:false) == 800)
                }
            }
        }
        for sign:CGFloat in [-1,1] {
            for hz in [60.0,90.0,120.0] {
                let dt = 1/hz
                let pan = HorizontalDrag(start:800,width:400,count:5)
                var tracking = HorizontalTracking(pan,time:0)
                var last:CGFloat = 800
                for frame in 1...8 {
                    let t = Double(frame)*dt
                    let shift = CGFloat(t)*900*sign
                    tracking.update(translation:-shift,velocity:900*sign,at:t)
                    let shown = tracking.frame(at:t+dt*0.25,interval:dt)
                    precondition(abs(shown-(800+shift)) <= 6.001 && (shown-last)*sign > 0)
                    last = shown
                }
                let end = 8*dt
                let held = tracking.frame(at:end+dt,interval:dt)
                precondition(tracking.frame(at:end+dt*5,interval:dt) == held)
                precondition(tracking.release(velocity:0,at:end+0.009)*sign > 850)
                precondition(tracking.release(velocity:900*sign,at:end+0.055) == 0)
                let back = tracking.position-24*sign
                tracking.update(translation:800-back,velocity:-1150*sign,at:end+0.07)
                precondition(tracking.frame(at:end+0.07,interval:dt) == back)
                precondition(tracking.release(velocity:0,at:end+0.071)*sign < 0)
                // The last translation can cross the turn threshold on lift.
                var lift = HorizontalTracking(pan,time:0)
                lift.update(translation:-121*sign,velocity:0,at:0.3)
                lift.update(translation:-133*sign,velocity:0,at:0.4)
                precondition(pan.destination(x:lift.position,velocity:0,cancelled:false) == 800+400*sign)
            }
        }
        print("Horizontal input sampling, release, pause and reversal checks passed")
        let one = HorizontalDrag(start:0,width:390,count:1)
        precondition(one.position(translation:400) == 0 && one.position(translation:-400) == 0)
        print("Horizontal drag, flick, cancellation, interruption, reversal and 60/90/120 Hz trajectory checks passed")
        for current in 0..<76 {
            let buffer = PageWindow.paged(first:current,last:current,count:76,moving:false,keeping:nil)
            precondition(buffer.count <= 5 && buffer.contains(current))
            for neighbor in [current-1,current+1] where (0..<76).contains(neighbor) {
                for (left,right) in [(current,neighbor),(neighbor,current),(neighbor,neighbor),(current,current)] {
                    let during = PageWindow.paged(first:left,last:right,count:76,moving:true,keeping:buffer)
                    precondition(during == buffer)
                }
            }
        }
        for path in [Array(0..<76),Array((0..<76).reversed())] {
            var buffer:ClosedRange<Int>?
            for center in path + Array(path.reversed()) {
                let ready = PageWindow.turn(around:center,count:76,keeping:buffer)
                precondition(ready.count <= 5 && ready.contains(center))
                for neighbor in [center-1,center+1] where (0..<76).contains(neighbor) {
                    precondition(ready.contains(neighbor))
                    let to = CGFloat(neighbor)*screen.width
                    let from = CGFloat(center)*screen.width
                    for shift:CGFloat in [0.0,0.05,0.5,0.95,1.0] {
                        let x = from+(to-from)*shift
                        let glide = HorizontalGlide(from:x,to:to,velocity:1800,width:screen.width)
                        precondition(abs(to-glide.translation-x) < 0.001)
                        precondition(glide.displayed(target:to,elapsed:glide.duration) == to)
                        let seen = glide.displayed(target:to,elapsed:glide.duration*0.42)
                        let pickup = HorizontalDrag(start:seen,width:screen.width,count:76)
                        precondition(abs(pickup.position(translation:0)-seen) < 0.001)
                    }
                }
                buffer = ready
            }
        }
        print("Layer continuity and interrupted swipe window checks passed")
        precondition(PageWindow.range(first:0,last:0,count:1,keeping:nil) == 0...0)
        precondition(PageWindow.width(screen,scale:3,ratio:30,vertical:false) == 86)
        precondition(PageWindow.width(screen,scale:3,ratio:30,vertical:true) == 1179)
        print("Stable page windows, reversal, buffer limit and display resolution checks passed")
        var samples = ScrollGaps()
        samples.record(0,waiting:false)
        samples.record(0.008,waiting:true)
        samples.record(0.025,waiting:false)
        samples.record(0.075,waiting:false)
        samples.record(4,waiting:false)
        precondition(samples.stalls == 1 && samples.samples == 3 && samples.longestMS == 50 && samples.waitMS == 17)
        print("Scroll timing and image wait accounting passed")
        var short = page
        short["height"] = 345
        let tiny = Leaf(short,index:0,item:123)!
        let tail = ReaderChapter(edition:v[2],pages:[tiny])
        let end = ReadingLane([tail],before:v[0],after:nil,filter:false,mode:0,viewport:screen,gap:0)
        precondition(end.focus(top:0,upper:0,viewport:CGRect(origin:.zero,size:screen)) == 0)
        let lower = CGRect(origin:end.position(Spot(v[2].id,1)),size:screen)
        precondition(end.focus(top:0,upper:1,viewport:lower) == 1)
        var second = page
        second["slug"] = 2
        second["id"] = 32
        let another = Leaf(second,index:1,item:123)!
        var block = ReaderChapter(edition:v[0],pages:[tiny,another])
        let fullLane = ReadingLane([block,b],before:nil,after:nil,filter:true,mode:0,viewport:screen,gap:8)
        block.hidden.insert(1)
        let editedLane = ReadingLane([block,b],before:nil,after:nil,filter:true,mode:0,viewport:screen,gap:8)
        let pixel = CGPoint(x:0,y:fullLane.cells[1].frame.minY+23.5)
        let kept = editedLane.anchored(from:fullLane,offset:pixel,fallback:Spot(v[0].id,2))
        precondition(kept.y == 23.5 && editedLane.cells[0].content.key == .page(v[0].id,2))
        print("Continuous scrolling, reverse separators and layout anchors passed")
        precondition(PageRules.progress(0.25,mode:2) == 0.75)
        print("Reader checks passed")
    }
}
#endif

enum Privacy {
    static var isOn: Bool { UserDefaults.standard.bool(forKey:"privateReading") }
    static var autoSync: Bool { !isOn && !UserDefaults.standard.bool(forKey:"manualOnly") }
}

enum PageRules {
    static func suspicious(_ text:String) -> Bool {
        let compact = text.lowercased().filter { $0.isLetter || $0.isNumber }
        // Mixed Cyrillic and Latin are common in lettering and OCR, especially on black backgrounds.
        let lookalikes:[Character:Character] = ["a":"а","b":"в","c":"с","e":"е","h":"н","k":"к","m":"м","o":"о","p":"р","t":"т","x":"х","y":"у","0":"о","3":"з","й":"и","ё":"е"]
        func fold(_ value:String) -> String { String(value.map { lookalikes[$0] ?? $0 }) }
        let t = fold(compact)
        func any(_ signals:[String]) -> Bool { signals.contains { t.contains(fold($0)) } }
        let links = ["vkcom","vkru","boostyto","discordgg","discordcom","patreoncom","telegramme","tinycc"]
        let normalized = text.lowercased().filter{!$0.isWhitespace}
        let link = any(links) || normalized.contains("t.me/") || normalized.contains("tme/")
        let social = any(["дискорд","discord","телеграм","telegram","бусти","boosty","вконтакте"])
        let invite = any(["намнужны","ищемвкоманду","наборвкоманду","набираемвкоманду","вступленияписать","вступитьвкоманду","поповодувступления","обучаем","требуются"])
        let call = any(["подписывай","подпишись","подпишитесь","вступай","поддержать","раньшевсех","нашканал","нашагруппа","нашдискорд","промокод","поддержитенас","продолжениена"])
        let groups = [["клин","cleaner","клинеры","стираютбуквы","стиратьбуквы"],["тайп","typeset","вставлятьбуквы"],["перевод","сканлейт","translation","перевел"],["редактор","редактура","вычитка","корректор"],["бетаридер","бета","пруфрид","proofreader"]]
        let roles = groups.filter(any).count
        let formatted = any(["клинтайп","клинитайп","переводкоманды","надглавоиработали","работалинадглавои"]) || ["перевод:","тайп:","редактор:","клин:","бета:"].contains{normalized.contains($0)}
        return (invite && (roles >= 2 || (roles >= 1 && (link || social)))) ||
            (link && (call || roles > 0 || invite || social && any(["vkcom","tinycc"]))) ||
            (call && (social || roles > 0)) || (formatted && roles >= 3)
    }
    static func progress(_ x:Double,mode:Int) -> Double {
        max(0,min(1,mode == 2 ? 1-x : x))
    }
    static func index(_ leaves:[Leaf], at page:Int) -> Int {
        leaves.firstIndex { $0.page >= page } ?? max(0,leaves.count-1)
    }
}

struct ReadingStats {
    struct Period {
        let chapters:Int
        let time:String?
        let values:[Int]
        let labels:[String]
    }
    let periods:[String:Period]
    init(_ data:[String:Any]) {
        let totals = data["periods"] as? [String:[String:Any]] ?? [:]
        let charts = data["charts"] as? [String:[String:Any]] ?? [:]
        var result:[String:Period] = [:]
        for id in ["last_7_days","last_30_days","last_365_days","all_time"] {
            guard let item = id == "all_time" ? data : totals[id],
                  let n = number((item["totals"] as? [String:Any])?["manga_chapters"]) else { continue }
            let time = (item["time"] as? [String:Any])?["manga"] as? String
            let values = (charts[id]?["manga"] as? [Any] ?? []).map{number($0) ?? 0}
            let labels = charts[id]?["labels"] as? [String] ?? []
            result[id] = Period(chapters:n,time:time,values:values,labels:labels)
        }
        periods = result
    }
}

// Each chapter retains its own original page numbers and OCR decisions.
// The scroll view never assigns a page number or reading progress to a separator.
struct ReaderChapter {
    let edition:Edition
    let pages:[Leaf]
    let token = UUID()
    var hidden = Set<Int>()
    var scanned = Set<Int>()
    var revealing = false
    var file:UUID?
    var source = "Запрос"
    func visible(_ filter:Bool) -> [Leaf] {
        guard filter,!revealing,!hidden.isEmpty else { return pages }
        let shown = pages.filter{!hidden.contains($0.page)}
        return shown.isEmpty ? pages : shown
    }
    struct Signature:Equatable {
        let token:UUID
        let excluded:Set<Int>
    }
    func signature(_ filter:Bool) -> Signature {
        Signature(token:token,excluded:filter && !revealing ? hidden : [])
    }
}

struct ChapterBreak:Equatable {
    let old:Edition
    let new:Edition
}

struct ReadingLane {
    enum Key:Hashable {
        case page(Int,Int)
        case boundary(Int,Int)
    }
    enum Content {
        case page(Edition,Leaf,Bool)
        case boundary(ChapterBreak)
        var key:Key {
            switch self {
            case let .page(e,p,_): return .page(e.id,p.page)
            case let .boundary(d): return .boundary(d.old.id,d.new.id)
            }
        }
    }
    struct Cell {
        let content:Content
        var frame:CGRect
    }
    let viewport:CGSize
    let mode:Int
    let size:CGSize
    let cells:[Cell]
    let indices:[Key:Int]
    init(_ chapters:[ReaderChapter],before:Edition?,after:Edition?,filter:Bool,mode:Int,viewport:CGSize,gap:CGFloat) {
        self.viewport = viewport
        self.mode = mode
        var entries:[Cell] = []
        var lookup:[Key:Int] = [:]
        var y:CGFloat = 0
        func put(_ content:Content,_ height:CGFloat) {
            let frame = CGRect(x:mode == 0 ? 0 : CGFloat(entries.count)*viewport.width,y:y,
                               width:viewport.width,height:mode == 0 ? height : viewport.height)
            lookup[content.key] = entries.count
            entries.append(Cell(content:content,frame:frame))
            if mode == 0 { y += height }
        }
        var previous = before
        for chapter in chapters {
            if let previous { put(.boundary(ChapterBreak(old:previous,new:chapter.edition)),viewport.height) }
            let pages = chapter.visible(filter)
            for (i,p) in pages.enumerated() {
                if i > 0 && mode == 0 { y += gap }
                put(.page(chapter.edition,p,i == pages.count-1),max(1,(viewport.width*CGFloat(p.ratio)).rounded(.up)))
            }
            previous = chapter.edition
        }
        if let last = chapters.last,let after {
            put(.boundary(ChapterBreak(old:last.edition,new:after)),viewport.height)
        }
        if mode == 2 {
            let count = entries.count
            for i in entries.indices {
                entries[i].frame.origin.x = CGFloat(count-1-i)*viewport.width
            }
        }
        self.size = mode == 0 ? CGSize(width:viewport.width,height:max(y,viewport.height))
                              : CGSize(width:CGFloat(entries.count)*viewport.width,height:viewport.height)
        self.cells = entries
        self.indices = lookup
    }
    func index(_ coordinate:CGFloat) -> Int {
        guard !cells.isEmpty else { return 0 }
        if mode != 0 {
            let physical = min(cells.count-1,max(0,Int(floor(coordinate/max(1,viewport.width)))))
            return mode == 2 ? cells.count-1-physical : physical
        }
        var low = 0,high = cells.count
        while low < high {
            let mid = (low+high)/2
            if cells[mid].frame.maxY <= coordinate { low = mid+1 } else { high = mid }
        }
        return min(low,cells.count-1)
    }
    func focus(top:Int,upper:Int,viewport bounds:CGRect) -> Int {
        guard mode == 0 else { return top }
        // A short final page may never reach the top edge of the viewport.
        if bounds.maxY >= size.height-0.5 && upper == cells.count-1,
           case .page = cells[upper].content { return upper }
        // As the divider leaves the top, track the first visible page once it
        // occupies the centre. Never assign a spot to the divider itself.
        if case .boundary = cells[top].content,top+1 < cells.count,
           bounds.midY >= cells[top].frame.maxY { return top+1 }
        return top
    }
    func clamp(_ point:CGPoint) -> CGPoint {
        CGPoint(x:max(0,min(size.width-viewport.width,point.x)),y:max(0,min(size.height-viewport.height,point.y)))
    }
    func position(_ place:Spot) -> CGPoint {
        let key = Key.page(place.item,place.page)
        let candidate = indices[key] ?? cells.firstIndex {
            if case let .page(e,p,_) = $0.content { return e.id == place.item && p.page >= place.page }
            return false
        } ?? cells.lastIndex {
            if case let .page(e,_,_) = $0.content { return e.id == place.item }
            return false
        }
        guard let candidate else { return .zero }
        let cell = cells[candidate]
        var point = cell.frame.origin
        if mode == 0 && cell.content.key == key {
            let fraction = CGFloat(max(0,min(1,place.fraction)))
            let y = point.y + cell.frame.height*fraction
            if case .page(_,_,true) = cell.content {
                point.y = min(y,max(point.y,cell.frame.maxY-viewport.height))
            } else { point.y = min(y,cell.frame.maxY-1) }
        }
        return clamp(point)
    }
    // Preserve the actual pixel on screen, even for an unnumbered divider or a
    // partially visible page. Never reconstruct a live offset from saved progress.
    func anchored(from old:ReadingLane,offset:CGPoint,fallback:Spot) -> CGPoint {
        guard !old.cells.isEmpty,old.mode == mode else { return position(fallback) }
        let i = old.index(mode == 0 ? offset.y : offset.x+old.viewport.width/2)
        let prior = old.cells[i]
        guard let j = indices[prior.content.key] else { return position(fallback) }
        let frame = cells[j].frame
        if mode != 0 {
            // Preserve a partial drag across changes to the lane,
            // including when the same cell moves because of an RTL append.
            guard frame.width == prior.frame.width else { return frame.origin }
            return clamp(CGPoint(x:offset.x + (frame.minX-prior.frame.minX),y:0))
        }
        let local = offset.y-prior.frame.minY
        let delta = frame.height == prior.frame.height ? local : local*frame.height/max(1,prior.frame.height)
        return clamp(CGPoint(x:0,y:frame.minY+delta))
    }
}

// Coordinates are physical screen points. ReadingLane already mirrors the
// order of its cells, so the very same motion works in both directions.
struct HorizontalDrag {
    let start:CGFloat
    let width:CGFloat
    let last:CGFloat
    private var anchor:CGFloat { (start/width).rounded()*width }
    init(start:CGFloat,width:CGFloat,count:Int) {
        self.width = max(1,width)
        self.last = CGFloat(max(0,count-1))*self.width
        self.start = min(self.last,max(0,start))
    }
    func clamp(_ x:CGFloat) -> CGFloat {
        min(last,anchor+width,max(0,anchor-width,x))
    }
    func position(translation:CGFloat) -> CGFloat { clamp(start-translation) }
    func destination(x:CGFloat,velocity:CGFloat,cancelled:Bool) -> CGFloat {
        if cancelled { return anchor }
        let offset = (x-anchor)/width
        let speed = velocity/width
        // A short flick advances one sheet. A change of direction near the
        // release point can bring the original sheet back without skipping it.
        let projected = offset + min(0.44,max(-0.44,speed*0.16))
        if abs(projected) < 0.32 { return anchor }
        return clamp(anchor+(projected > 0 ? width : -width))
    }
}

// Keep gesture input separate from presentation. UIKit can deliver multiple
// updates in one refresh, or no final velocity when a finger lifts.
struct HorizontalTracking {
    let drag:HorizontalDrag
    private(set) var position:CGFloat
    private var time:TimeInterval
    private var speed:CGFloat = 0
    private var lastDelta:CGFloat = 0
    private var shown:CGFloat
    init(_ drag:HorizontalDrag,time:TimeInterval) {
        self.drag = drag
        self.position = drag.start
        self.shown = drag.start
        self.time = time
    }
    mutating func update(translation:CGFloat,velocity:CGFloat,at now:TimeInterval) {
        let next = drag.position(translation:translation)
        let dx = next-position
        guard abs(dx) > 0.001 else { return }
        let dt = now-time
        let reversed = dx*lastDelta < 0
        let value:CGFloat
        if velocity*dx > 0 {
            value = velocity
        } else if dt >= 0.003 && dt <= 0.04 {
            value = dx/CGFloat(dt)
        } else { value = 0 }
        // Do not carry momentum from a pause or the previous direction.
        let bounded = min(12*drag.width,max(-12*drag.width,value))
        if reversed || dt > 0.04 || speed == 0 { speed = bounded }
        else { speed += (bounded-speed)*0.65 }
        lastDelta = dx
        position = next
        time = now
    }
    // Fill a gap between input samples at high refresh rates. Limit prediction
    // to half a sample and never recoil at the end of a stationary hold.
    mutating func frame(at now:TimeInterval,interval:TimeInterval) -> CGFloat {
        let age = max(0,now-time)
        let lead = min(age,0.008,max(0,interval))
        let maxLead = min(6,abs(lastDelta)*0.5)
        let extra = min(maxLead,max(-maxLead,speed*CGFloat(lead)))
        let proposed = drag.clamp(position+extra)
        shown = lastDelta > 0 ? max(shown,proposed) : min(shown,proposed)
        return shown
    }
    func release(velocity:CGFloat,at now:TimeInterval) -> CGFloat {
        let age = max(0,now-time)
        guard age < 0.05 else { return 0 }
        let remaining = CGFloat(min(1,(0.05-age)/0.03))
        // A zero velocity on the final UIKit event shouldn't insert a stop.
        if velocity*speed <= 0 { return speed*remaining }
        return (0.65*speed + 0.35*min(12*drag.width,max(-12*drag.width,velocity)))*remaining
    }
}

// A timing curve for a single compositor animation. Linear time control
// points preserve the fraction of the swipe already made by the finger.
struct HorizontalGlide {
    let translation:CGFloat
    let duration:TimeInterval
    let controlY:Float
    init(from:CGFloat,to:CGFloat,velocity:CGFloat,width:CGFloat) {
        translation = to-from
        let distance = abs(translation)
        let fraction = min(1,distance/max(1,width))
        let speed = max(0,velocity*(to >= from ? 1 : -1))
        let normal = 0.095 + 0.165*sqrt(Double(fraction))
        duration = min(normal,max(0.065,Double(2.4*distance/max(1,speed))))
        controlY = Float(min(1,speed*CGFloat(duration)/(3*max(distance,0.001))))
    }
    #if READER_TESTS
    func displayed(target:CGFloat,elapsed:TimeInterval) -> CGFloat {
        let t = CGFloat(min(1,max(0,elapsed/duration)))
        let u = 1-t
        let eased = 3*u*u*t*CGFloat(controlY)+3*u*t*t+t*t*t
        return target-translation*(1-eased)
    }
    #endif
}

enum PageWindow {
    // When the user interrupts the animation, the nearest sheet can differ
    // from the last settled sheet. Have both of its neighbours ready to drag.
    static func turn(around center:Int,count:Int,keeping previous:ClosedRange<Int>?) -> ClosedRange<Int> {
        paged(first:max(0,center-1),last:min(count-1,center+1),count:count,moving:true,keeping:previous)
    }
    // At rest keep two full pages in either direction. A normal swipe and a
    // reversal can finish without detaching views or starting any new decodes.
    static func paged(first:Int,last:Int,count:Int,moving:Bool,keeping previous:ClosedRange<Int>?) -> ClosedRange<Int> {
        if moving,let previous,previous.upperBound < count,previous.contains(first),previous.contains(last) {
            return previous
        }
        let lo = min(first,last),hi = max(first,last)
        let buffer = moving ? 1 : 2
        return max(0,lo-buffer)...min(count-1,hi+buffer)
    }

    static func range(first:Int,last:Int,count:Int,keeping previous:ClosedRange<Int>?) -> ClosedRange<Int> {
        let low = min(first,last),high = max(first,last)
        if let previous,previous.upperBound < count,
           previous.lowerBound <= max(0,low-1),previous.upperBound >= min(count-1,high+1),
           previous.lowerBound >= low-3,previous.upperBound <= high+3 {
            return previous
        }
        return max(0,low-2)...min(count-1,high+2)
    }
    static func width(_ size:CGSize,scale:CGFloat,ratio:Double,vertical:Bool) -> CGFloat {
        let visible = vertical ? size.width : min(size.width,size.height/max(0.001,CGFloat(ratio)))
        return min(2000,max(1,ceil(visible*scale)))
    }
}

struct ScrollGaps {
    private var last:Double?
    private var wait:Double = 0
    private var pending = false
    private(set) var samples = 0
    private(set) var stalls = 0
    private(set) var longestMS = 0
    var waitMS:Int { Int((wait*1000).rounded()) }
    mutating func record(_ time:Double,waiting:Bool) {
        defer { last = time; pending = waiting }
        guard let last else { return }
        let interval = time-last
        guard interval > 0,interval < 2 else { return }
        samples += 1
        if interval > 1.0/30.0 + 0.0005 { stalls += 1 }
        longestMS = max(longestMS,Int((interval*1000).rounded()))
        if pending { wait += interval }
    }
}

enum NovelParser {
    typealias Node = [String:Any]
    static func parse(_ data:Node,item:Int) -> [Leaf] {
        var images = [String:String]()
        for row in data["attachments"] as? [Node] ?? [] {
            guard let name = row["name"] as? String,let path = row["url"] as? String,
                  let link = imageURL(path) else { continue }
            images[name] = link
        }
        var result = [Leaf]()
        func append(_ text:String,_ image:String? = nil) {
            let clean = text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !clean.isEmpty || image != nil else { return }
            result.append(Leaf(paragraph:result.count+1,item:item,text:clean,image:image))
        }
        func walk(_ node:Node,_ level:Int) {
            guard level < 48 else { return }
            let children = node["content"] as? [Node] ?? []
            switch node["type"] as? String {
            case "horizontalRule":append("⁂")
            case "image":
                let attrs = node["attrs"] as? Node
                for ref in attrs?["images"] as? [Node] ?? [] {
                    if let key = ref["image"] as? String,let link = images[key] { append("",link) }
                }
            case "text":append(node["text"] as? String ?? "")
            default:
                var line = ""
                for child in children {
                    if let t = child["text"] as? String { line += t }
                    else if child["type"] as? String == "hardBreak" { line += "\n" }
                    else { append(line); line = ""; walk(child,level+1) }
                }
                append(line)
            }
        }
        if let root = data["content"] as? Node { walk(root,0) }
        else if let raw = data["content"] as? String {
            if raw.first == "{",let doc = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Node {
                walk(doc,0)
            } else {
                let split = raw.replacingOccurrences(of:"(?i)<(?:br\\b[^>]*|/(?:p|div|li|h[1-6])\\s*)>",with:"\n",options:.regularExpression)
                    .replacingOccurrences(of:"(?i)(<img\\b[^>]*>)",with:"\n$1\n",options:.regularExpression)
                for line in split.components(separatedBy:.newlines) {
                    if line.lowercased().hasPrefix("<img") {
                        if let range = line.range(of:"(?i)(?<=src=[\"'])[^\"']+",options:.regularExpression),
                           let url = imageURL(String(line[range])) { append("",url) }
                        continue
                    }
                    var text = line.replacingOccurrences(of:"<[^>]*>",with:"",options:.regularExpression)
                    for (a,b) in [("&nbsp;"," "),("&mdash;","—"),("&ndash;","–"),("&laquo;","«"),("&raquo;","»"),("&quot;","\""),("&#39;","'"),("&lt;","<"),("&gt;",">"),("&amp;","&")] {
                        text = text.replacingOccurrences(of:a,with:b)
                    }
                    append(text)
                }
            }
        }
        return result
    }
    static func imageURL(_ path:String) -> String? {
        guard let url = URL(string:path,relativeTo:URL(string:"https://ranobelib.me/"))?.absoluteURL,
              url.scheme == "https",url.user == nil,url.password == nil,url.port == nil,
              ["ranobelib.me","cover.cdnlibs.org"].contains(url.host ?? ""),
              url.standardized.path.hasPrefix("/uploads/ranobe/") else { return nil }
        return url.absoluteString
    }
}
