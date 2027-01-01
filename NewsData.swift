import Foundation

#if NEWS_TESTS
typealias Object = [String:Any]
#endif

// Only render text and known media. Comment markup never runs in a web view.
struct NewsBody:Codable {
    struct Run:Codable {
        let text:String
        var bold = false
        var italic = false
        var link:URL?
    }
    enum Block:Codable {
        case prose([Run],heading:Bool)
        case image(URL)
        case unsupported(String)
    }
    let blocks:[Block]
    private static func image(_ path:Any?,post:Int) -> URL? {
        guard let raw = path as? String,raw.hasPrefix("/uploads/news/\(post)/"),
              !raw.contains(".."),!raw.contains("%"),!raw.contains("\\"),
              let url = URL(string:"https://ranobelib.me"+raw),url.host == "ranobelib.me" else { return nil }
        return url
    }
    init?(_ data:Object,post:Int) {
        guard number(data["id"]) == post else { return nil }
        var pictures = [String:URL]()
        for a in data["attachments"] as? [Object] ?? [] {
            if let key = a["name"] as? String,let url = Self.image(a["url"],post:post) { pictures[key] = url }
        }
        var result = [Block]()
        var rich = [Run]()
        func flush(_ headline:Bool = false) {
            if rich.contains(where:{!$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}) {
                result.append(.prose(rich,heading:headline))
            }
            rich.removeAll()
        }
        func walk(_ node:Object,depth:Int) {
            guard depth < 24 else { return }
            let kind = node["type"] as? String ?? ""
            let attrs = node["attrs"] as? Object
            let children = node["content"] as? [Object] ?? []
            switch kind {
            case "text":
                guard let text = node["text"] as? String else { return }
                var run = Run(text:text)
                for mark in node["marks"] as? [Object] ?? [] {
                    switch mark["type"] as? String {
                    case "bold","strong": run.bold = true
                    case "italic","em": run.italic = true
                    case "link":
                        if let href = (mark["attrs"] as? Object)?["href"] as? String,
                           let url = URL(string:href),url.scheme == "https",url.host != nil,
                           url.user == nil,url.password == nil { run.link = url }
                    default: break
                    }
                }
                rich.append(run)
            case "hardBreak": rich.append(Run(text:"\n"))
            case "image":
                flush()
                for item in attrs?["images"] as? [Object] ?? [] {
                    if let key = item["image"] as? String,let url = pictures[key] { result.append(.image(url)) }
                }
                if let text = attrs?["description"] as? String,!text.isEmpty { result.append(.prose([Run(text:text)],heading:false)) }
            case "poll","video":
                flush()
                result.append(.unsupported(kind == "poll" ? "Опрос доступен на сайте" : "Видео доступно на сайте"))
            default:
                if kind == "listItem" { rich.append(Run(text:"• ")) }
                for child in children { walk(child,depth:depth+1) }
                if ["paragraph","heading","blockquote","listItem"].contains(kind) { flush(kind == "heading") }
            }
        }
        if let root = data["content"] as? Object { walk(root,depth:0); flush() }
        else if let raw = data["content"] as? String { rich.append(Run(text:NewsComment.plain(raw))); flush() }
        guard !result.isEmpty else { return nil }
        if let cover = data["cover"] as? Object,let url = Self.image(cover["url"],post:post),!pictures.values.contains(url) {
            result.insert(.image(url),at:0)
        }
        blocks = result
    }
}

struct NewsRating {
    var count:Int
    var mine:Bool
    init(_ raw:Any?) {
        let votes = raw as? Object
        count = number(votes?["up"]) ?? 0
        mine = number(votes?["user"]) == 1
    }
    mutating func confirm(_ reply:Object) {
        if let data = reply["data"] as? Object,number(data["up"]) != nil, data.keys.contains("user") {
            self = NewsRating(data)
        } else {
            count = max(0,count+(mine ? -1 : 1))
            mine.toggle()
        }
    }
}

struct NewsComment:Identifiable {
    let id:Int
    let root:Int?
    let parent:Int?
    let level:Int
    let name:String
    let author:Int?
    let date:Date?
    let text:String
    let spoiler:Bool
    var likes:NewsRating
    static func plain(_ raw:String) -> String {
        var text = raw.replacingOccurrences(of:"(?i)<(?:br\\s*/?|/p|/li)>",with:"\n",options:.regularExpression)
            .replacingOccurrences(of:"<[^>]*>",with:"",options:.regularExpression)
        for (code,value) in [("&nbsp;"," "),("&lt;","<"),("&gt;",">"),("&#39;","'"),("&apos;","'"),("&quot;","\""),("&amp;","&")] {
            text = text.replacingOccurrences(of:code,with:value)
        }
        return text.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    init?(_ row:Object) {
        guard let id = number(row["id"]),id > 0 else { return nil }
        self.id = id
        root = number(row["root_id"])
        parent = number(row["parent_comment"])
        level = number(row["comment_level"]) ?? 0
        let user = row["user"] as? Object
        author = number(user?["id"])
        name = user?["username"] as? String ?? "Пользователь"
        let raw = row["comment"] as? String ?? ""
        let cleaned = Self.plain(raw)
        text = cleaned.isEmpty ? "Вложение или стикер" : cleaned
        spoiler = raw.lowercased().contains("spoiler")
        date = (row["created_at_ts"] as? NSNumber).map{ Date(timeIntervalSince1970:$0.doubleValue/1000) }
        likes = NewsRating(row["votes"])
    }
    static func payload(_ text:String,post:Int,reply:Self?) -> Object {
        let paragraphs:[Object] = text.components(separatedBy:"\n").map { line in
            let runs:[Object] = line.isEmpty ? [] : [["type":"text","text":line]]
            return ["type":"paragraph","content":runs]
        }
        let doc:Object = ["type":"doc","content":paragraphs]
        var payload:Object = ["post_id":post,"post_type":"post","attachments":[Object](),"comment":doc,
                              "root_id":NSNull(),"parent_comment":NSNull(),"comment_level":0]
        if let reply {
            payload["root_id"] = reply.root ?? reply.id
            payload["parent_comment"] = reply.id
            payload["comment_level"] = reply.level+1
        }
        return payload
    }
    static func thread(_ body:Object) -> [Self]? {
        guard let roots = body["root"] as? [Object] else { return nil }
        let replies = (body["replies"] as? [Object] ?? []).compactMap(Self.init)
        let grouped = Dictionary(grouping:replies,by:{$0.root ?? $0.parent ?? -1})
        var seen = Set<Int>()
        var rows = [Self]()
        for item in roots.compactMap(Self.init) {
            if seen.insert(item.id).inserted { rows.append(item) }
            for child in grouped[item.id] ?? [] where seen.insert(child.id).inserted { rows.append(child) }
        }
        return rows
    }
}

#if NEWS_TESTS
@main enum NewsChecks {
    static func main() throws {
        let json = #"""
        {"id":629,"content":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Новости"},{"type":"hardBreak"},{"type":"text","text":"Открыть","marks":[{"type":"link","attrs":{"href":"https://ranobelib.me/"}}]}]},{"type":"image","attrs":{"images":[{"image":"sample"}]}}]},"attachments":[{"name":"sample","url":"/uploads/news/629/image.jpg"}]}
        """#
        let raw = try JSONSerialization.jsonObject(with:Data(json.utf8)) as! Object
        let article = NewsBody(raw,post:629)!
        precondition(NewsBody(raw,post:630) == nil)
        let stored = try JSONEncoder().encode(article)
        let restored = try JSONDecoder().decode(NewsBody.self,from:stored)
        guard case let .prose(runs,_) = restored.blocks[0], case let .image(url) = restored.blocks[1] else { fatalError() }
        precondition(runs.map(\.text).joined() == "Новости\nОткрыть" && runs[2].link?.host == "ranobelib.me")
        precondition(url.absoluteString == "https://ranobelib.me/uploads/news/629/image.jpg")
        let root:Object = ["id":8,"comment":"<p>А &amp; Б<br>В</p>"]
        let reply:Object = ["id":10,"root_id":8,"parent_comment":8,"comment_level":1,"comment":"<b>Да</b>"]
        let thread = NewsComment.thread(["root":[root,root],"replies":[reply,reply]])!
        precondition(thread.count == 2 && thread[0].text == "А & Б\nВ" && thread[1].text == "Да")
        let data = NewsComment.payload("Тест\n<текст>",post:629,reply:thread[1])
        precondition(JSONSerialization.isValidJSONObject(data) && number(data["root_id"]) == 8 && number(data["parent_comment"]) == 10)
        precondition(number(data["comment_level"]) == 2 && data["post_type"] as? String == "post")
        let doc = data["comment"] as! Object
        precondition((doc["content"] as? [Object])?.count == 2)
        var score = NewsRating(["up":2,"user":1])
        score.confirm(["data":["up":1,"user":NSNull()] as Object])
        precondition(score.count == 1 && !score.mine)
        print("Native news, replies, comment payloads and voting passed")
    }
}
#endif
