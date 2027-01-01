import Foundation

// The edge pan reports points and points/second in the stationary window.
enum SearchSwipe {
    static func progress(_ distance:CGFloat,width:CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(1,max(0,distance / width))
    }

    static func shouldFinish(_ delta:CGPoint,velocity:CGFloat,width:CGFloat) -> Bool {
        guard width > 0, delta.x >= 24, delta.x > abs(delta.y)*1.25, velocity > -240 else { return false }
        return delta.x + max(0,velocity)*0.12 >= min(140,width*0.28)
    }
}

// Reselecting the search tab starts a fresh search without leaving the tab.
struct SearchTabRoute:Equatable {
    static let search = 4
    private(set) var selection = 0
    private(set) var resetID = 0

    mutating func select(_ tab:Int, repeatedSearchResets:Bool = true) {
        guard (0...Self.search).contains(tab) else { return }
        if selection == Self.search && tab == Self.search && repeatedSearchResets {
            resetID &+= 1
        }
        selection = tab
    }
}

// Same public random-order catalog used by RanobeLib; request actual chapters.
enum RandomCatalog {
    static let query = ["site_id[]":"3", "page":"1", "sort_by":"random_order", "chap_count_min":"1"]
    static let historyLimit = 64
    static func canRead(_ row:[String:Any]) -> Bool {
        let status = (row["status"] as? [String:Any])?["id"]
        if String(describing:status ?? "") == "3" { return false }
        if let count = row["chap_count"], let n = Int(String(describing:count)), n <= 0 { return false }
        return true
    }
    static func remember(_ id:String,in recent:[String]) -> [String] {
        Array(([id] + recent.filter{$0 != id}).prefix(historyLimit))
    }
}

struct CatalogFilters:Hashable {
    var genres = Set<Int>()
    var types = Set<Int>()
    var status = Set<Int>()
    var anyGenre = false
    var count:Int { genres.count + types.count + status.count }
    var items:[URLQueryItem] {
        var result:[URLQueryItem] = []
        for (key,ids) in [("genres",genres),("types",types),("status",status)] {
            for id in ids.sorted() { result.append(URLQueryItem(name:key+"[]",value:String(id))) }
        }
        if genres.count > 1 { result.append(URLQueryItem(name:"genres_soft_search",value:anyGenre ? "1" : "0")) }
        return result
    }
}
struct CatalogQuery:Hashable {
    let phrase:String
    let filters:CatalogFilters
    var empty:Bool { phrase.isEmpty && filters.count == 0 }
}

struct SearchLayout {
    let count:Int
    let inset:CGFloat
    let gap:CGFloat
    let card:CGFloat
    let height:CGFloat
    static let ratio:CGFloat = 2.0 / 3.0
    init(width:CGFloat, list:Bool, accessibility:Bool, columns:Int = 3) {
        let w = max(0,width)
        if list || accessibility {
            count = 1
            inset = 16
            gap = 0
        } else {
            // Three columns on phones, extra columns only as the viewport gets wider.
            count = columns == 2 ? (w < 560 ? 2 : max(3,Int(w/220))) : (w < 560 ? 3 : max(4,Int(w/163)))
            inset = min(28,w*0.055)
            gap = min(26,w*0.060)
        }
        card = max(0,(w - 2*inset - CGFloat(count-1)*gap)/CGFloat(count))
        height = card/Self.ratio
    }
}

enum SearchText {
    static func trim(_ raw:String) -> String {
        raw.split(whereSeparator:\.isWhitespace).joined(separator:" ")
    }
    static func normalize(_ raw:String) -> String {
        trim(raw).lowercased().replacingOccurrences(of:"ё",with:"е")
    }
    static func caption(_ media:[String:Any]) -> String {
        let raw = (media["releaseDateString"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        let digits = raw.prefix(while:\.isNumber)
        var year = digits.count == 4 ? String(digits) : ""
        if year.isEmpty,let n = media["releaseDate"] as? Int, (1000...9999).contains(n) { year = String(n) }
        let info = ["type","status"].compactMap { key in
            (media[key] as? [String:Any])?["label"] as? String
        }
        return ([year] + info).map(trim).filter{!$0.isEmpty}.joined(separator:", ")
    }
    static func rank(_ media:[String:Any], term:String) -> Int {
        let names = ["rus_name","name","eng_name"].compactMap { media[$0] as? String }.map(normalize)
        if names.contains(term) { return 0 }
        if names.contains(where:{$0.hasPrefix(term)}) { return 1 }
        if names.contains(where:{$0.contains(term)}) { return 2 }
        return 3
    }
    static func ranked(_ items:[[String:Any]], query:String) -> [[String:Any]] {
        let term = normalize(query)
        var buckets = Array(repeating:[[String:Any]](),count:4)
        for row in items { buckets[rank(row,term:term)].append(row) }
        return buckets.flatMap{$0}
    }
}

#if SEARCH_TESTS
@main enum SearchChecks {
    static func main() {
        for width:CGFloat in [320,393,430,768,1024,1366] {
            precondition(SearchSwipe.progress(-15,width:width) == 0)
            precondition(SearchSwipe.progress(width/2,width:width) == 0.5)
            precondition(SearchSwipe.progress(width+10,width:width) == 1)
            func finish(_ x:CGFloat,_ y:CGFloat,_ velocity:CGFloat) -> Bool {
                SearchSwipe.shouldFinish(CGPoint(x:x,y:y),velocity:velocity,width:width)
            }
            precondition(!finish(45,0,0) && finish(width/3,10,0))
            precondition(!finish(10,0,1500) && finish(45,5,950))
            precondition(!finish(150,210,1200) && !finish(width/2,0,-400))
        }
        precondition(SearchSwipe.progress(10,width:0) == 0)
        print("Search edge swipe distance, flick, reversal and vertical scroll checks passed")
        let example = SearchLayout(width:706/2,list:false,accessibility:false)
        precondition(example.count == 3 && abs(2*example.card-181) < 1)
        precondition(abs(2*example.inset-39) < 1 && abs(2*example.gap-42) < 1)
        for width:CGFloat in [320,353,375,390,393,402,414,430,440,540,768,1024] {
            let g = SearchLayout(width:width,list:false,accessibility:false)
            precondition(g.count == 3 || width >= 560)
            precondition(abs(g.card*CGFloat(g.count)+g.gap*CGFloat(g.count-1)+2*g.inset-width) < 0.001)
            precondition(abs(g.height/g.card - 1.5) < 0.001)
            precondition(SearchLayout(width:width,list:true,accessibility:false).count == 1)
        }
        let test:[String:Any] = ["releaseDateString":"2019 г.","type":["label":"Маньхуа"],"status":["label":"Онгоинг"]]
        precondition(SearchText.caption(test) == "2019, Маньхуа, Онгоинг")
        precondition(SearchText.caption(["type":["label":"Манга"]]) == "Манга")
        precondition(SearchText.caption([:]).isEmpty)
        let titles = ["Тень","Мой король","Король горы","Король","Король моря"]
        let result = SearchText.ranked(titles.map{["rus_name":$0]},query:"  КОРОЛЬ  ")
        precondition(result.compactMap{$0["rus_name"] as? String} == ["Король","Король горы","Король моря","Мой король","Тень"])
        precondition(SearchText.rank(["name":"Ёж"],term:"еж") == 0)
        precondition(SearchLayout(width:393,list:false,accessibility:false,columns:2).count == 2)
        precondition(SearchLayout(width:393,list:false,accessibility:true,columns:2).count == 1)
        var filters = CatalogFilters()
        precondition(CatalogQuery(phrase:"",filters:filters).empty && filters.items.isEmpty)
        filters.genres = [69,34]; filters.types = [5]; filters.status = [2]; filters.anyGenre = true
        precondition(!CatalogQuery(phrase:"",filters:filters).empty && filters.count == 4)
        precondition(filters.items.map(\.name) == ["genres[]","genres[]","types[]","status[]","genres_soft_search"])
        precondition(filters.items.compactMap(\.value) == ["34","69","5","2","1"])
        filters.genres = []
        precondition(filters.items.count == 2)
        var route = SearchTabRoute()
        for tab in 0..<SearchTabRoute.search {
            route.select(tab)
            let before = route.resetID
            route.select(SearchTabRoute.search)
            precondition(route.selection == 4 && route.resetID == before)
            route.select(SearchTabRoute.search,repeatedSearchResets:false)
            precondition(route.selection == 4 && route.resetID == before)
            route.select(SearchTabRoute.search)
            precondition(route.selection == 4 && route.resetID == before + 1)
            route.select(tab)
            precondition(route.selection == tab && route.resetID == before + 1)
        }
        precondition(RandomCatalog.query["sort_by"] == "random_order" && RandomCatalog.query["chap_count_min"] == "1")
        precondition(!RandomCatalog.canRead(["status":["id":3]]))
        precondition(!RandomCatalog.canRead(["status":["id":"3"]]))
        precondition(!RandomCatalog.canRead(["chap_count":0]))
        precondition(RandomCatalog.canRead(["status":["id":1],"chap_count":1]))
        precondition(RandomCatalog.canRead([:]))
        var recent = [String]()
        for n in 0..<100 { recent = RandomCatalog.remember(String(n),in:recent) }
        precondition(recent.count == 64 && recent.first == "99" && Set(recent).count == 64)
        recent = RandomCatalog.remember("98",in:recent)
        precondition(recent.count == 64 && recent.first == "98")
        print("Search checks passed")
    }
}
#endif
