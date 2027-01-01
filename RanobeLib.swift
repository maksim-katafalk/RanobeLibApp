import SwiftUI

struct Book: Equatable,Identifiable, Codable {
    let id: String
    let title: String
    let cover: URL?
    var page: Int?
    var state:String?
    var kind:String?
    var score:String?
    var year:String?
    var genreNames:[String]?
    init?(_ row: Object) {
        guard let m = row["media"] as? Object, let slug = m["slug_url"] as? String,
              !slug.isEmpty, !slug.contains("/"), !slug.contains("?"), !slug.contains("#") else { return nil }
        id = slug
        title = m["rus_name"] as? String ?? m["name"] as? String ?? slug
        page = number(row["progress"])
        state = (m["status"] as? Object)?["label"] as? String
        kind = (m["type"] as? Object)?["label"] as? String
        year = m["releaseDateString"] as? String
        let names = GenreNames.parse(m["genres"])
        genreNames = names.isEmpty ? nil : names
        if let value = (m["rating"] as? Object)?["averageFormated"] as? String,(Double(value) ?? 0) > 0 { score = value }
        let covers = m["cover"] as? Object
        let url = covers?["default"] as? String ?? covers?["thumbnail"] as? String ?? ""
        cover = url.hasPrefix("https://") ? URL(string:url) : nil
    }
}
struct Mark: Equatable,Codable {
    let item: Int
    let status: Int
    let page: Int
    let updated: String?
    static func resume(_ id:Int,remote:Mark?,saved:Spot?) -> Spot {
        if let remote,remote.item == id,remote.page > 0 { return Spot(id,remote.page) }
        if let saved,saved.item == id { return saved }
        return Spot(id,1)
    }
}
struct BookmarkRecord {
    let id:Int?
    let mark:Mark
    // A rating or reading history can exist without a library folder.
    static func parse(_ reply:Object,owner:Int) throws -> BookmarkRecord? {
        if reply["data"] is NSNull { return nil }
        guard let row = reply["data"] as? Object,
              number(row["user_id"]).map({$0 == owner}) ?? true,
              let status = number(row["status"]) else {
            throw Problem("Не удалось проверить закладку. Обновите карточку.")
        }
        guard status > 0 else { return nil }
        let mark = Mark(item:number(row["item_id"]) ?? 0,status:status,
                        page:number(row["progress"]) ?? 0,updated:row["updated_at"] as? String)
        return BookmarkRecord(id:number(row["id"]),mark:mark)
    }
    static func addition(slug:String,folder:Int) -> Object {
        ["media_type":"manga","media_slug":slug,"bookmark":["status":folder],"meta":Object()]
    }
}
struct Chapter {
    let title: String
    let order: Int
    let count: Int
}
@MainActor extension Service {
    func bookmark(_ book:Book) async throws -> BookmarkRecord? {
        guard let uid = user,!Privacy.isOn else { throw Problem("Проверьте аккаунт и приватный режим.") }
        let reply = try await request("/manga/\(book.id)/bookmark")
        guard user == uid,!Privacy.isOn else { throw CancellationError() }
        let record = try BookmarkRecord.parse(reply,owner:uid)
        Shelf.shared.remember(record?.mark,book,uid)
        return record
    }
    func mark(_ book: Book) async throws -> Mark {
        guard let value = try await bookmark(book) else { throw Problem("У тайтла ещё нет закладки RanobeLib.") }
        return value.mark
    }
    private func reserveBookmark(_ book:Book) throws {
        guard bookmarkWrites.insert(book.id).inserted else {
            throw Problem("Закладка ещё обновляется. Повторите через несколько секунд.")
        }
    }
    private func unpin(_ slug:String,owner:Int) {
        let defaults = UserDefaults.standard
        let key = "library.pins.\(owner)"
        let pins = defaults.stringArray(forKey:key) ?? []
        guard pins.contains(slug) else { return }
        defaults.set(pins.filter{$0 != slug},forKey:key)
        if let data = defaults.data(forKey:key+".books"),let old = try? JSONDecoder().decode([Book].self,from:data),
           let bytes = try? JSONEncoder().encode(old.filter{$0.id != slug}) { defaults.set(bytes,forKey:key+".books") }
    }
    func changeGuest(_ book:Book,adding:Bool) throws {
        guard !hasLogin,user == nil,!Privacy.isOn else { throw Problem("Профиль изменился.") }
        var values = guestBooks.filter{$0.id != book.id}
        if adding { values.insert(book,at:0) }
        UserDefaults.standard.set(try JSONEncoder().encode(values),forKey:"guest.books")
        if !adding { unpin(book.id,owner:0) }
        guestBooks = values
        libraryRevision += 1
    }
    private func recordChange(_ book:Book,_ result:Mark?,uid:Int) {
        var list = CachedLibrary.read(uid).filter{$0.id != book.id}
        books.removeAll{$0.id == book.id}
        if let result {
            var copy = book
            copy.page = result.page
            list.insert(copy,at:0)
            if folder == 0 || folder == result.status { books.insert(copy,at:0) }
        } else {
            unpin(book.id,owner:uid)
            OfflineSync.shared.forget(uid,book.id)
            Shelf.shared.remember(nil,book,uid)
        }
        CachedLibrary.store(list,owner:uid,partial:false)
        libraryRevision += 1
    }
    func addToLibrary(_ book:Book,folder:Int,uid:Int) async throws -> Mark {
        guard user == uid,folder > 0,folders[folder] != nil,online == true,!Privacy.isOn else {
            throw Problem("Проверьте папку, профиль и подключение.")
        }
        try reserveBookmark(book)
        defer { bookmarkWrites.remove(book.id) }
        guard try await bookmark(book) == nil else { throw Problem("Закладка уже существует. Обновите карточку.") }
        _ = try await request("/bookmarks",body:BookmarkRecord.addition(slug:book.id,folder:folder))
        let result = try await mark(book)
        guard user == uid,result.status == folder else { throw Problem("Сервер не подтвердил добавление.") }
        recordChange(book,result,uid:uid)
        return result
    }
    func removeFromLibrary(_ book:Book,uid:Int) async throws {
        guard uid == owner,!Privacy.isOn else { throw Problem("Профиль изменился.") }
        if uid == 0 { try changeGuest(book,adding:false); return }
        guard user == uid,online == true else { throw Problem("Подключитесь к RanobeLib для удаления закладки.") }
        try reserveBookmark(book)
        defer { bookmarkWrites.remove(book.id) }
        if let existing = try await bookmark(book) {
            guard let id = existing.id,id > 0 else { throw Problem("Сайт не вернул номер закладки. Удаление отменено.") }
            _ = try await request("/bookmarks/\(id)",body:["media_type":"manga"],deletingBookmark:id)
            guard try await bookmark(book) == nil else { throw Problem("Сайт не подтвердил удаление закладки. Обновите библиотеку.") }
        }
        guard user == uid else { throw CancellationError() }
        recordChange(book,nil,uid:uid)
        if more { try? await load(folder) }
    }
    func create(_ book:Book, edition:Edition, page:Int, folder:Int) async throws -> Mark {
        guard let owner = user, folder > 0, folders[folder] != nil, page > 0, !Privacy.isOn else { throw Problem("Проверьте папку и аккаунт.") }
        try reserveBookmark(book)
        defer { bookmarkWrites.remove(book.id) }
        guard try await bookmark(book) == nil, owner == user else { throw Problem("Закладка уже существует или изменилась. Обновите карточку.") }
        let body:Object = ["media_type":"manga","media_slug":book.id,"bookmark":["item_id":edition.id,"status":folder,"progress":String(page)] as Object,"meta":["item_number":edition.order]]
        _ = try await request("/bookmarks",body:body)
        let result = try await mark(book)
        guard result.page == page, result.item == edition.id, result.status == folder else { throw Problem("Проверьте новую закладку на сайте.") }
        recordChange(book,result,uid:owner)
        return result
    }
    func details(_ book: Book, item: Int) async throws -> Chapter {
        let path = "/manga/\(book.id)"
        let response = try await request(path+"/chapters")
        for row in response["data"] as? [Object] ?? [] {
            guard let versions = row["branches"] as? [Object],
                  let version = versions.first(where:{number($0["id"]) == item}),
                  let order = number(row["item_number"]), let volume = row["volume"], let chapter = row["number"] else { continue }
            var params = ["volume":"\(volume)","number":"\(chapter)"]
            if let branch = number(version["branch_id"]) { params["branch_id"] = String(branch) }
            let answer = try await request(path+"/chapter",query:params)
            guard let data = answer["data"] as? Object, number(data["id"]) == item,
                  (data["restricted_view"] as? Object)?["is_open"] as? Bool != false,
                  data["content"] != nil else { throw Problem("Список страниц этого перевода недоступен.") }
            return Chapter(title:"Том \(volume) · Глава \(chapter)",order:order,count:max(1,NovelParser.parse(data,item:item).count))
        }
        throw Problem("Перевод не найден в оглавлении. Проверьте закладку на сайте.")
    }
    func update(_ book: Book, from old: Mark, chapter: Chapter, to page: Int, item: Int? = nil,
                submitting: () -> Void = {}, valid: () -> Bool = { true }) async throws -> Mark {
        guard old.status > 0 else { throw Problem("Сначала добавьте тайтл в библиотеку.") }
        try reserveBookmark(book)
        defer { bookmarkWrites.remove(book.id) }
        let target = item ?? old.item
        guard !Privacy.isOn, let user, (1...chapter.count).contains(page), page != old.page || target != old.item else { throw Problem("Проверьте страницу.") }
        let profile = try await request("/auth/me")
        guard number((profile["data"] as? Object)?["id"]) == user else { throw Problem("Изменился профиль. Войдите заново.") }
        let current = try await mark(book)
        guard valid() else { throw CancellationError() }
        guard self.user == user, current == old else { throw Problem("Закладка изменилась на сайте. Запись отменена. Нажмите «Обновить».") }
        let body: Object = ["media_type":"manga","media_slug":book.id,"bookmark":["item_id":target,"status":old.status,"progress":String(page)] as Object,"meta":["item_number":chapter.order]]
        submitting()
        _ = try await request("/bookmarks", body:body)
        let result = try await mark(book)
        guard result.page == page && result.status == old.status && result.item == target else { throw Problem("Сервер не подтвердил новую позицию. Проверьте сайт.") }
        return result
    }
}

struct Editor: View {
    let book: Book
    @EnvironmentObject var api: Service
    @Environment(\.dismiss) var dismiss
    @State private var original: Mark?
    @State private var chapter: Chapter?
    @State private var page = 1
    @State private var confirm = false
    @State private var saved = false
    func accept(_ mark: Mark) {
        original = mark
        page = mark.page
        if let index = api.books.firstIndex(where:{$0.id == book.id}) { api.books[index].page = page }
    }
    func fetch() {
        api.perform {
            saved = false
            original = nil
            let mark = try await api.mark(book)
            let current = try await api.details(book,item:mark.item)
            guard mark.page <= current.count else { throw Problem("Страница за пределами главы.") }
            chapter = current
            accept(mark)
        }
    }
    var body: some View {
        NavigationStack {
            AppForm {
                Section { Text(book.title).font(.title2.bold())
                    if let url = URL(string:"https://ranobelib.me/ru/book/"+book.id) { WebLink("Открыть на сайте",destination:url) }
                }
                if api.busy { ProgressView("Проверяем данные…") }
                if let issue = api.issue { Text(issue).foregroundStyle(.orange) }
                if let mark = original, let info = chapter {
                    Section("На сайте") {
                        Text(info.title).bold()
                        LabeledContent("Страница",value:"\(mark.page) из \(info.count)")
                        LabeledContent("Папка",value:api.folders[mark.status] ?? String(mark.status))
                    }
                    Section("Новая позиция") {
                        Stepper("Страница \(page)",value:$page,in:1...info.count)
                        if info.count > 1 {
                            Slider(value:Binding(get:{Double(page)},set:{page = Int($0)}),in:1...Double(info.count),step:1)
                        }
                        AccentButton("Сохранить на RanobeLib") { confirm = true }.disabled(page == mark.page)
                        if saved && page == mark.page { Label("Сервер подтвердил позицию",systemImage:"checkmark.circle.fill").foregroundStyle(.tint) }
                    }
                    .confirmationDialog("Изменить страницу с \(mark.page) на \(page)?",isPresented:$confirm,titleVisibility:.visible) {
                        Button("Сохранить страницу \(page)") {
                            let target = page
                            api.perform {
                                saved = false
                                original = nil
                                let fresh = try await api.update(book,from:mark,chapter:info,to:target)
                                accept(fresh)
                                saved = true
                            }
                        }
                    }
                }
                AccentButton("Обновить") { fetch() }
            }
            .disabled(api.busy).oledSurface().navigationTitle("Закладка").navigationBarTitleDisplayMode(.inline)
            .toolbar { AccentButton("Готово") { dismiss() }.disabled(api.busy) }
        }.interactiveDismissDisabled(api.busy).onAppear { fetch() }.onDisappear { api.issue = nil }
    }
}
