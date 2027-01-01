import Combine
import SwiftUI

struct ReadingStart:Identifiable {
    let id = UUID()
    let edition:Edition
    let spot:Spot
    var entries:[Edition] = []
    var translations:[Int:[Edition]] = [:]
    var orders = Set<Int>()
    var localOnly = false
    var automatic = false
}

struct TitleInfo:Codable {
    let banner:URL?
    let status:String?
    let rating:String?
    let uploaded:Int?
    let summary:String
    let badges:String
    let authors:String
    var genres:String
    static func text(_ node:Any?) -> String {
        if let plain = node as? String { return plain }
        guard let object = node as? Object else { return "" }
        if let text = object["text"] as? String { return text }
        return (object["content"] as? [Object] ?? []).map{self.text($0)}.joined(separator:object["type"] as? String == "doc" ? "\n" : "")
    }
    init(_ data:Object) {
        banner = ((data["background"] as? Object)?["url"] as? String).flatMap { URL(string:$0) }
        status = (data["status"] as? Object)?["label"] as? String
        let score = (data["rating"] as? Object)?["averageFormated"] as? String
        rating = (Double(score ?? "") ?? 0) > 0 ? score : nil
        uploaded = number((data["items_count"] as? Object)?["uploaded"])
        summary = Self.text(data["summary"])
        var parts = ["type","status"].compactMap{(data[$0] as? Object)?["label"] as? String}
        if let year = data["releaseDateString"] as? String, !year.isEmpty { parts.append(year) }
        if let rating = (data["rating"] as? Object)?["average"] as? String, rating != "0" { parts.append("★ "+rating) }
        if let age = (data["ageRestriction"] as? Object)?["label"] as? String { parts.append(age) }
        badges = parts.filter{!$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}.joined(separator:" · ")
        authors = (data["authors"] as? [Object] ?? []).compactMap{$0["name"] as? String}.joined(separator:", ")
        genres = GenreNames.parse(data["genres"]).joined(separator:" · ")
    }
}
// No page contents or account credentials. Never populated in private mode.
@MainActor final class ChapterCache {
    static let shared = ChapterCache()
    struct Entry {
        let rows:[Edition]
        let revision:Int
        let date = Date()
    }
    private var recent = [String:Entry]()
    func read(_ key:String) -> Entry? { recent[key] }
    func clear() { recent.removeAll() }
    func store(_ key:String,_ rows:[Edition],revision:Int) {
        guard !rows.isEmpty else { return }
        recent[key] = Entry(rows:rows,revision:revision)
        if recent.count > 16, let oldest = recent.min(by:{ $0.value.date < $1.value.date }) {
            recent.removeValue(forKey:oldest.key)
        }
    }
}

struct Contents:View {
    let book:Book
    @EnvironmentObject var api:Service
    @Environment(\.dismiss) var dismiss
    @ObservedObject var shelf = Shelf.shared
    @ObservedObject var following = Following.shared
    @AppStorage("privateReading") var incognito = false
    @State private var list:[Edition] = []
    @State private var mark:Mark?
    @State private var checkingMark = true
    @State private var waitingForMark:(ticket:String,entry:Edition,from:Spot?,resume:Bool)?
    @State private var markError = false
    @State private var local:Spot?
    @State private var reading:ReadingStart?
    @State private var editing = false
    @State private var filter = ""
    @State private var newest = true
    @State private var downloading = false
    @State private var showingQueue = false
    @AppStorage("chapterStyle") var chapterStyle = 0
    @AppStorage("accent") var accent = Accent.standard
    @ObservedObject var queue = DownloadQueue.shared
    @State private var localOnly = false
    @State private var loading = true
    @State private var problem:String?
    @State private var version = 0
    @State private var allEntries:[Edition] = []
    @State private var translations:[Int:[Edition]] = [:]
    @State private var refreshAfterReading = false
    @State private var groups:[TranslationGroup] = []
    @State private var chosen = Set<String>()
    @State private var primaryTeam:String?
    @State private var totalCount = 0
    @State private var shownCount = 0
    @State private var choosingTranslation = false
    @State private var timedOut = false
    var loadID:String { "\(version).\(api.owner).\(api.user ?? 0).\(incognito).\(api.network.revision)" }
    var translationKey:String { "translators.\(api.owner).\(book.id)" }
    @State private var details:TitleInfo?
    @State private var expanded = false
    @State private var denied = false
    var key:String { "place.\(api.owner).\(book.id)" }
    var url:URL? { URL(string:"https://ranobelib.me/ru/book/"+book.id) }
    var metadata:String {
        if let details,!details.badges.isEmpty { return details.badges }
        let rating = book.score.map { "★ "+$0 }
        return [book.kind,book.state,book.year,rating].compactMap{$0}.filter{!$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}.joined(separator:" · ")
    }
    var countText:String? {
        if let uploaded = details?.uploaded,uploaded > 0 { return "Глав на сайте · \(uploaded)" }
        guard !allEntries.isEmpty else { return nil }
        return (localOnly ? "Скачано глав · " : "Глав · ") + String(totalCount)
    }
    var translationText:String {
        if chosen.isEmpty { return primaryTeam.map { "Авто · "+$0 } ?? "Авто" }
        if chosen.contains("*") { return "Все переводы" }
        if chosen.count == 1 { return groups.first(where:{chosen.contains($0.id)})?.label ?? "Вручную" }
        return "Выбрано · \(chosen.count)"
    }
    var choices:[Edition] {
        let data = filter.isEmpty ? list : list.filter{$0.num.hasPrefix(filter) || $0.displayTeam.localizedCaseInsensitiveContains(filter) || $0.lineTitle.localizedCaseInsensitiveContains(filter)}
        return newest ? Array(data.reversed()) : data
    }
    func selectTranslations(_ picks:Set<String>,save:Bool = false) {
        let resume = [local?.item,mark?.item].compactMap{$0}
        let best = TranslationGroup.selection(allEntries,groups:groups,chosen:[],resume:resume).first
        primaryTeam = groups.first(where:{$0.id == best})?.label
        let available = picks.intersection(groups.map(\.id))
        chosen = picks.contains("*") ? ["*"] : available
        if chosen.isEmpty {
            list = TranslationGroup.automatic(allEntries,groups:groups,preferred:best)
        } else if chosen.contains("*") {
            list = allEntries
        } else {
            list = allEntries.filter{available.contains($0.translatorID)}
        }
        shownCount = Set(list.map(\.order)).count
        if save {
            filter = ""
            if !incognito { UserDefaults.standard.set(Array(picks),forKey:translationKey) }
        }
    }
    func install(_ rows:[Edition],offline:Bool) {
        localOnly = offline
        allEntries = rows
        translations = Dictionary(grouping:rows,by:\.order).filter { $0.value.count > 1 }
        groups = TranslationGroup.groups(rows)
        totalCount = Set(rows.map(\.order)).count
        let saved = incognito ? chosen : Set(UserDefaults.standard.stringArray(forKey:translationKey) ?? [])
        selectTranslations(saved)
    }
    func useDownloads() {
        let rows = shelf.items.filter{$0.owner == api.owner && $0.book.id == book.id && $0.complete}
        let copies = rows.map { row -> Edition in
            var edition = row.edition
            edition.pendingReview = nil
            edition.restricted = nil
            edition.accessDate = nil
            return edition
        }
        install(copies.sorted{$0.order < $1.order},offline:true)
    }
    func reload() async {
        let ticket = loadID
        let id = api.user
        local = incognito ? nil : Spot.read(key)
        problem = nil
        timedOut = false
        loading = api.online != false
        let cacheKey = "\(api.owner).\(id ?? 0).\(book.id)"
        let revision = api.network.revision
        guard api.online != false else { useDownloads(); return }
        let entry = incognito ? nil : ChapterCache.shared.read(cacheKey)
        if let entry {
            install(entry.rows,offline:false)
            EventLog.shared.write(.reader,"Глав в кэше",code:totalCount)
        }
        else { useDownloads() }
        defer { if ticket == loadID && !Task.isCancelled { loading = false } }
        do {
            if version != 0 || entry?.rows.contains(where: { $0.underReview || ($0.accessDate.map { $0 <= Date() } ?? false) }) == true || entry?.revision != revision || (entry?.date.timeIntervalSinceNow ?? -120) < -90 {
                try await api.waitForReaderProfile()
                guard !Task.isCancelled,ticket == loadID else { return }
                let response = try await api.request("/manga/\(book.id)/chapters",auth:id != nil && !incognito)
                guard !Task.isCancelled,ticket == loadID else { return }
                guard let raw = Edition.unpack(response["data"]) else { throw Problem("Неизвестный формат оглавления.") }
                let chapters = await Task.detached(priority:.userInitiated) { Edition.parse(raw) }.value
                guard !Task.isCancelled,ticket == loadID else { return }
                if chapters.isEmpty && !raw.isEmpty { throw Problem("Список получен, но формат глав изменился.") }
                if chapters.isEmpty && entry != nil { throw Problem("Сайт вернул пустой список. Показано предыдущее оглавление.") }
                if !chapters.isEmpty || allEntries.isEmpty { install(chapters,offline:false) }
                EventLog.shared.write(.reader,"Глав с сервера",code:totalCount)
                if !incognito { ChapterCache.shared.store(cacheKey,chapters,revision:revision) }
            }
            loading = false
            timedOut = false
        } catch {
            guard !Task.isCancelled,ticket == loadID else { return }
            EventLog.shared.write(.reader,"Не удалось получить оглавление",error:error)
            timedOut = false
            problem = api.explain(error)
        }
    }
    var connectionMessage:String? {
        if api.online == false { return ConnectionNotice.offline }
        if timedOut { return "RanobeLib не ответил вовремя" }
        return problem
    }
    func warning(_ message:String) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Label(message,systemImage:api.online == false ? "wifi.slash" : "exclamationmark.triangle")
                .font(.subheadline.bold()).foregroundStyle(.primary)
            if list.isEmpty && api.online == false {
                Text("Для чтения без интернета скачайте главы заранее.").font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing:18) {
                Button("Повторить") { api.retryConnection() }.buttonStyle(.bordered)
                Button { showingQueue = true } label: { Label("Загрузки",systemImage:"arrow.down.circle") }.buttonStyle(.borderless)
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(14)
            .appCard(15).listRowSeparator(.hidden)
    }
    func start(_ entry:Edition,_ from:Spot? = nil,resume:Bool = false) {
        if checkingMark && !localOnly && !incognito && api.online == true && api.user != nil {
            waitingForMark = (loadID,entry,from,resume)
            return
        }
        let saved = incognito ? nil : Spot.read(key+".\(entry.id)")
        let spot = from ?? Mark.resume(entry.id,remote:incognito ? nil : mark,saved:saved)
        reading = ReadingStart(edition:entry,spot:spot,entries:list,translations:translations,orders:Set(allEntries.map(\.order)),localOnly:localOnly,automatic:chosen.isEmpty)
    }
    func download(_ e:Edition) {
        queue.enqueue(api,book,[e],mark)
    }
    private func checkBookmark() async {
        let ticket = loadID
        checkingMark = true
        markError = false
        mark = nil
        if waitingForMark?.ticket != ticket { waitingForMark = nil }
        defer {
            if !Task.isCancelled && ticket == loadID {
                checkingMark = false
                if let request = waitingForMark,request.ticket == ticket {
                    waitingForMark = nil
                    if reading == nil {
                        if request.resume,let target = nextToRead {
                            start(target,local?.item == target.id ? local : nil)
                        } else { start(request.entry,request.from) }
                    }
                }
            }
        }
        guard api.online == true,api.user != nil,!incognito else { return }
        do {
            let remote = try await api.bookmark(book)
            guard !Task.isCancelled,ticket == loadID,reading == nil else { return }
            mark = remote?.mark
            if chosen.isEmpty && !choosingTranslation && !allEntries.isEmpty { selectTranslations([]) }
        } catch {
            if !Task.isCancelled,ticket == loadID { markError = true }
        }
    }
    var info:some View {
        Section {
            VStack(alignment:.leading,spacing:9) {
                HStack(alignment:.top,spacing:16) {
                    BookCover(url:book.cover).frame(width:91,height:130).clipShape(RoundedRectangle(cornerRadius:10))
                    VStack(alignment:.leading,spacing:7) {
                        Text(book.title).font(.headline)
                        if !metadata.isEmpty { Text(metadata).font(.subheadline).foregroundStyle(.secondary) }
                        if let countText { Text(countText).font(.footnote.weight(.medium)).foregroundStyle(.tint) }
                        if let details,!details.authors.isEmpty { Text(details.authors).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
                        TitleButtons(book:book,url:url,mark:$mark,checking:checkingMark,failed:markError,retry:{version += 1})
                    }
                }
                let names = GenreNames.parse(details?.genres)
                let tags = names.isEmpty ? (book.genreNames ?? []) : names
                if !tags.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing:7) {
                            ForEach(tags,id:\.self) { name in
                                Text(name).font(.footnote.weight(.medium)).fixedSize()
                                    .foregroundStyle(Accent.color(accent))
                                    .padding(.horizontal,11).padding(.vertical,6)
                                    .background(Accent.color(accent).opacity(0.13),in:Capsule())
                            }
                        }
                    }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize,axes:.horizontal)
                        .accessibilityElement(children:.contain).accessibilityLabel("Жанры")
                }
            }
            if let details {
                if !details.summary.isEmpty {
                    Button { expanded.toggle() } label: {
                        VStack(alignment:.leading,spacing:6) {
                            Text(details.summary).font(.subheadline).foregroundStyle(Color.primary).lineLimit(expanded ? nil : 4)
                            Text(expanded ? "Свернуть" : "Описание целиком").font(.caption)
                        }.multilineTextAlignment(.leading)
                    }
                }
            }

        }
    }
    var canWatchFirst:Bool { !loading && problem == nil && details?.uploaded == 0 }
    var nextToRead:Edition? {
        if let local, let e = list.first(where:{$0.id == local.item}) { return e }
        if let local,let same = allEntries.first(where:{$0.id == local.item}),let match = list.first(where:{$0.order == same.order}) { return match }
        if let mark, let e = list.first(where:{$0.id == mark.item}) { return e }
        if let mark,let same = allEntries.first(where:{$0.id == mark.item}),let match = list.first(where:{$0.order == same.order}) { return match }
        return list.first
    }
    var positions:some View {
        VStack(alignment:.leading,spacing:11) {
            if let e = nextToRead {
                Button {
                    start(e,local?.item == e.id ? local : nil,resume:true)
                } label: {
                    Text((local?.item != e.id && mark?.item != e.id ? "Читать" : "Продолжить") + " · \(e.title)")
                        .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth:.infinity,minHeight:46)
                        .foregroundStyle(Accent.ink(accent)).background(Accent.fill(accent),in:RoundedRectangle(cornerRadius:14,style:.continuous))
                }.buttonStyle(.plain)
                if !localOnly,let status = e.statusText,shelf.entry(api.owner,e)?.complete != true {
                    Label(status,systemImage:e.underReview ? "clock" : "lock")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if localOnly {
                if loading { ProgressView("Получаем полное оглавление…").font(.footnote) }
                else { Label("Доступны только скачанные главы",systemImage:"internaldrive").font(.footnote) }
                
            } else if incognito {
                Label("Приватное чтение",systemImage:"eye.slash").font(.footnote)
            } else if api.user == nil {
                SignIn().buttonStyle(.borderless)
            } else if let mark,mark.page > 0,let e = list.first(where:{$0.id == mark.item}) {
                Button { start(e,Spot(e.id,mark.page)) } label: {
                    AccentRow("На сайте · гл. \(e.num) · стр. \(mark.page)",systemImage:"bookmark.fill")
                }.font(.footnote).buttonStyle(.borderless)
            }
            if !incognito && !localOnly {
                HStack {
                    Button { downloading = true } label: {
                        AccentRow("Скачать главы",systemImage:"arrow.down.circle")
                    }
                    Spacer()
                    let count = queue.waiting(api.owner,book.id).count
                    if count > 0 { Button("В очереди · \(count)") { showingQueue = true } }
                    else { Button("Загрузки") { showingQueue = true } }
                }.buttonStyle(.borderless).font(.subheadline)
            }
        }
    }
    var emptyState:some View {
        VStack(alignment:.leading,spacing:12) {
            if canWatchFirst {
                Text("Глав пока нет").font(.headline)
                Text("На RanobeLib ещё нет опубликованных глав для этого тайтла.").font(.subheadline).foregroundStyle(.secondary)
                if !incognito {
                    Button {
                        Task { denied = !(await following.toggle(book,api.owner,[])) }
                    } label: {
                        Label(following.contains(book,api.owner) ? "Отменить подписку" : "Сообщить о первой главе",systemImage:following.contains(book,api.owner) ? "bell.fill" : "bell")
                    }.buttonStyle(.borderless)
                }
            } else {
                Text(problem == nil ? "Оглавление пусто" : "Не удалось открыть оглавление").font(.headline)
                if let count = details?.uploaded,count > 0 {
                    Text("В карточке на сайте указано глав — \(count). Для текущего профиля список не получен.").font(.footnote).foregroundStyle(.secondary)
                }
                if api.user == nil && !incognito { SignIn().buttonStyle(.borderless) }
                if let url { WebLink("Проверить на RanobeLib",destination:url).buttonStyle(.borderless) }
            }
            Button("Обновить") { version += 1 }.buttonStyle(.borderless)
        }.padding(.vertical,5)
    }
    var listHeader:some View {
        HStack {
            Text(shownCount < totalCount ? "Главы · \(shownCount) из \(totalCount)" : "Главы · \(shownCount)").font(.headline).foregroundStyle(.primary)
            Spacer()
            Menu {
                Picker("Сортировка",selection:$newest) {
                    Text("Сначала новые").tag(true)
                    Text("Сначала первые").tag(false)
                }
                Picker("Оформление",selection:$chapterStyle) {
                    ForEach(0..<ChapterPreview.names.count,id:\.self) { i in Text(ChapterPreview.names[i]).tag(i) }
                }
            } label: {
                Image(systemName:"line.3.horizontal.decrease").font(.title2).frame(width:42,height:40)
            }.accessibilityLabel("Порядок и оформление глав")
        }.textCase(nil)
    }
    @ViewBuilder func downloadState(_ e:Edition) -> some View {
        if let job = shelf.entry(api.owner,e) {
            if job.complete { Image(systemName:"checkmark.circle.fill").foregroundStyle(.tint).accessibilityLabel("Загружено") }
            else if !job.failures.isEmpty { Button("Повторить") { shelf.retry(job) }.font(.caption).buttonStyle(.borderless).disabled(incognito) }
            else { Text("\(job.done.count)/\(job.leaves.count)").font(.caption) }
        }
        else if queue.waiting(api.owner,book.id).contains(e.id) { Image(systemName:"clock").foregroundStyle(.secondary) }
        else if !incognito && chapterStyle != 0 {
            Button { download(e) } label: { Image(systemName:"arrow.down.circle").font(.title3).frame(width:36,height:44) }
                .buttonStyle(.borderless).accessibilityLabel("Скачать главу \(e.num)")
        }
    }
    func row(_ e:Edition) -> some View {
        let compact = chapterStyle == 0
        let card = chapterStyle == 2
        let last = local?.item == e.id || mark?.item == e.id
        let visited = !incognito && Spot.read(key+".\(e.id)") != nil
        let color = last ? Accent.color(accent) : (visited ? Color.secondary : Color.primary)
        return HStack(spacing:10) {
            Button { start(e) } label: {
                HStack(spacing:11) {
                    if card {
                        Text(e.num).font(.headline.monospacedDigit()).foregroundStyle(.tint)
                            .minimumScaleFactor(0.5).lineLimit(1).frame(width:46,height:50)
                            .background(Accent.color(accent).opacity(0.12),in:RoundedRectangle(cornerRadius:10))
                    }
                    VStack(alignment:.leading,spacing:compact ? 3 : 6) {
                        Text(e.lineTitle).font(compact ? .subheadline : .headline)
                            .foregroundStyle(color).lineLimit(compact ? 1 : 2)
                        Text(e.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if !localOnly,let status = e.statusText,shelf.entry(api.owner,e)?.complete != true {
                            Label(status,systemImage:e.underReview ? "clock" : "lock").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength:0)
                    if last { Image(systemName:"bookmark.fill").font(.caption).foregroundStyle(.tint) }
                }.frame(minHeight:compact ? 44 : 52).contentShape(Rectangle()).multilineTextAlignment(.leading)
            }.buttonStyle(.plain)
            downloadState(e)
        }.padding(card ? 11 : 0)
        .appCard(14,enabled:card)
        .listRowInsets(EdgeInsets(top:compact ? 2 : 5,leading:18,bottom:compact ? 2 : 5,trailing:18))
        .listRowSeparator(card ? .hidden : .visible)
        .contextMenu {
            let others = e.alternatives(in:translations[e.order] ?? [])
            if !others.isEmpty {
                Section("Другой перевод этой главы") {
                    ForEach(others) { version in
                        Button(localOnly ? version.displayTeam : version.translationTitle) { start(version) }
                    }
                }
            }
        }
        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
            if !incognito && shelf.entry(api.owner,e) == nil && !queue.waiting(api.owner,book.id).contains(e.id) {
                Button("Скачать",systemImage:"arrow.down.circle") { download(e) }.tint(Accent.color(accent))
            }
        }
    }

    var body:some View {
        NavigationStack {
            AppList {
                if let connectionMessage { warning(connectionMessage) }
                if filter.isEmpty {
                    info
                    if !list.isEmpty { positions.listRowSeparator(.hidden) }
                }
                if connectionMessage == nil,let message = api.issue { Text(message).foregroundStyle(.orange) }
                if loading && connectionMessage == nil && list.isEmpty { ProgressView("Получаем главы…") }
                else if list.isEmpty && connectionMessage == nil { emptyState }
                if !list.isEmpty {
                    Button { choosingTranslation = true } label: {
                        HStack(spacing:10) {
                            Label("Перевод",systemImage:"person.2").foregroundStyle(.tint)
                            Spacer()
                            Text(translationText).lineLimit(1).foregroundStyle(.tint)
                            Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }.font(.subheadline).frame(minHeight:38).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if shownCount < totalCount {
                        Button("Показать все главы · Авто") { selectTranslations([],save:true) }.font(.subheadline)
                    }
                    Section {
                        let choices = self.choices
                        if choices.isEmpty { Text("Нет глав по этому запросу").foregroundStyle(.secondary) }
                        ForEach(choices) { e in row(e) }
                    } header: { listHeader }
                }
            }.listStyle(.plain).oledSurface(plain:true)
            .searchable(text:$filter,prompt:"Номер главы или команда")
            .navigationTitle("О тайтле").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { AccentButton("Закрыть") { dismiss() } }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    if !incognito {
                        Button {
                            Task { denied = !(await following.toggle(book,api.owner,allEntries)) }
                        } label: { Image(systemName:following.contains(book,api.owner) ? "bell.fill" : "bell").actionForeground() }
                        .disabled(loading || localOnly || (list.isEmpty && !canWatchFirst)).accessibilityLabel("Следить за главами")
                    }
                    if let url { ShareLink(item:url,subject:Text(book.title)) { AccentRow("Поделиться",systemImage:"square.and.arrow.up").labelStyle(.iconOnly) } }
                    Menu {
                        Button("Обновить") { version += 1 }
                        if !incognito && !list.isEmpty && !localOnly { Button("Скачать главы") { downloading = true } }
                        Button("Загрузки") { showingQueue = true }
                        if !incognito, (mark?.page ?? 0) > 0 { Button("Изменить закладку") { editing = true } }
                    } label: { Image(systemName:"ellipsis.circle").actionForeground() }
                }
            }
        }
        .tint(Accent.color(accent))
        .task(id:loadID) { await reload() }
        .overlay {
            if waitingForMark != nil {
                ZStack {
                    Color.black.opacity(0.3).ignoresSafeArea()
                    VStack(spacing:16) {
                        ProgressView("Проверяем закладку…")
                        Button("Отмена") { waitingForMark = nil }
                    }.padding(24).background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))
                }
            }
        }
        .task(id:loadID) { await checkBookmark() }
        .task(id:loadID) {
            let ticket = loadID
            guard api.online != false else { return }
            do { try await Task.sleep(for:.seconds(7)) } catch { return }
            if ticket == loadID && loading { timedOut = true }
        }
        .task(id:loadID) {
            details = TitleInfo.cached(book.id)
            if let info = await TitleInfo.fetch(api,book,forCard:true) { details = info }
        }
        .sheet(isPresented:$choosingTranslation) {
            TranslationChooser(groups:groups,preferred:primaryTeam,picks:chosen) { picks in
                selectTranslations(picks,save:true)
            }
        }
        .alert("Нужен доступ к уведомлениям",isPresented:$denied) {
            Button("Настройки") { UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) }
            Button("Закрыть",role:.cancel) {}
        }
        .sheet(isPresented:$downloading) { QuickDownloads(book:book,list:list,catalogue:allEntries,mark:mark,local:local) }
        .sheet(isPresented:$showingQueue) {
            NavigationStack { OfflineView().toolbar { AccentButton("Готово") { showingQueue = false } } }
        }
        .sheet(isPresented:$editing,onDismiss:{version += 1}) { Editor(book:book) }
        .fullScreenCover(item:$reading,onDismiss:{
            local = incognito ? nil : Spot.read(key)
            if refreshAfterReading || (mark == nil && api.user != nil) { version += 1 }
            refreshAfterReading = false
            if chosen.isEmpty { selectTranslations([]) }
        }) { start in
            Reader(book:book,list:start.entries,key:key,mark:$mark,start:start,offline:start.localOnly,refreshAfterReading:$refreshAfterReading)
        }
    }
}

struct Reader:View {
    let book:Book
    let list:[Edition]
    let key:String
    @Binding var mark:Mark?
    let start:ReadingStart
    var offline = false
    @Binding var refreshAfterReading:Bool
    @EnvironmentObject var api:Service
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) var phase
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("reader.mode") private var mode = 0
    @AppStorage("privateReading") private var incognito = false
    @AppStorage("noAdvance") private var noAdvance = false
    private let filter = false
    @StateObject private var writer = ProgressWriter()
    @StateObject private var meter = ReadingMeter()
    @StateObject private var stream = ChapterStream()
    @AppStorage("reader.noPrefetch") private var noPrefetch = false
    @AppStorage("downloads.wifi") private var wifiOnly = false
    @AppStorage("reader.chapterArrows") private var arrows = true
    @State private var returningToEnd = false
    @State private var writeback:Task<Void,Never>?
    @AppStorage("debug.scrollTiming") private var scrollTiming = false
    @AppStorage("debug.readerTiming") private var showTiming = false
    @AppStorage("reader.noBackSwipe") private var noBackSwipe = false
    @State private var began:TimeInterval = 0
    @State private var timing:String?
    @State private var source = ""
    @State private var startedReading:Int?
    @State private var completedFiles = Set<UUID>()
    @State private var canPrefetch = false
    @State private var edition:Edition?
    private var current:ReaderChapter? { stream.chapters.first{$0.edition.id == edition?.id} }
    private var leaves:[Leaf] { current?.pages ?? [] }
    private var chapters:[ReaderChapter] {
        guard let edition else { return [] }
        if !noAdvance && (mode != 0 || !noBackSwipe) { return stream.chapters }
        return stream.chapters.filter { row in
            if row.edition.order < edition.order { return mode != 0 || !noBackSwipe }
            if row.edition.order > edition.order { return !noAdvance }
            return true
        }
    }
    private var before:Edition? {
        guard mode != 0 || !noBackSwipe else { return nil }
        return chapters.first?.edition.neighbor(-1,in:list)
    }
    private var after:Edition? { noAdvance ? nil : chapters.last?.edition.neighbor(1,in:list) }

    @State private var spot = Spot(0,1)
    // A reference without published changes keeps the in-flight bookmark
    // available on background/close without refreshing the whole reader.
    private final class ScrollCheckpoint { var position:Spot? }
    @State private var checkpoint = ScrollCheckpoint()
    @State private var lastRead:Spot?
    @State private var ready = false
    @Environment(\.appOLED) private var oled
    @AppStorage("reader.background") private var paper = 0
    @AppStorage("reader.gap") private var gap = 0
    @AppStorage("reader.tapEdges") private var edges = false
    @AppStorage("reader.counter") private var counter = false
    @AppStorage("reader.awake") private var awake = false
    @AppStorage("reader.startHidden") private var startHidden = false
    @State private var priorIdle:Bool?
    @State private var preferences = false
    @State private var bars = true
    private func keepAwake(_ on:Bool) {
        if on {
            if priorIdle == nil { priorIdle = UIApplication.shared.isIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let priorIdle {
            UIApplication.shared.isIdleTimerDisabled = priorIdle
            self.priorIdle = nil
        }
    }
    @State private var jump = 0
    @State private var confirm = false
    private var positionSaved:Bool {
        guard let mark,let edition else { return false }
        return mark.item == edition.id && mark.page == spot.page
    }
    @State private var requestTarget:Edition?
    @State private var draft:Double?
    private var hidden:Set<Int> { current?.hidden ?? [] }
    private var revealing:Bool { current?.revealing ?? false }
    @State private var checkingFirst = false
    @State private var loading = false
    @State private var adding = false
    @State private var problem:String?
    @State private var unavailable:ChapterUnavailable?
    @State private var fetch:Task<Void,Never>?
    @State private var owner = 0
    @State private var offlineBaseline:Mark?
    @State private var alive = true
    var visible:[Leaf] { current?.visible(filter) ?? [] }
    private func record(_ p:Spot,_ e:Edition) {
        guard !incognito,!Privacy.isOn,owner == api.owner,p.item == e.id else { return }
        p.write(key)
        Visit(book:book,edition:e,page:p.page,date:Date()).record(owner)
    }
    func persist() {
        writeback?.cancel()
        guard !incognito,owner == api.owner,let p = checkpoint.position ?? lastRead,
              let e = stream.chapters.first(where:{$0.edition.id == p.item})?.edition ?? edition,p.item == e.id else { return }
        record(p,e)
        if offline { Task { await OfflineSync.shared.drain(api) } }
        else { writer.flush(api,book,$mark) }
    }
    // Called at most once per crossed page during continuous scrolling.
    // The meter has no published properties, so this cannot re-layout SwiftUI.
    func traversed(_ place:Spot) {
        guard alive,owner == api.owner,!incognito,phase == .active else { return }
        checkpoint.position = place
        meter.observe(owner,book.id,place)
    }
    func change(_ place:Spot,_ loaded:Bool) {
        guard alive,owner == api.owner,let chapter = stream.chapters.first(where:{$0.edition.id == place.item}) else { return }
        let e = chapter.edition
        if edition?.id != e.id {
            // Scroll owns the position. Only rebind the UI and persistence here.
            // Never replace PageCanvas, issue a jump, or replay the black card.
            let backward = e.order < (edition?.order ?? e.order)
            writeback?.cancel()
            if let p = lastRead,!incognito { p.write(key) }
            checkpoint.position = nil
            returningToEnd = backward
            lastRead = nil
            draft = nil
            source = chapter.source
            startedReading = nil
            began = ProcessInfo.processInfo.systemUptime
            timing = nil
            problem = nil
            offlineBaseline = Shelf.shared.entry(owner,e)?.baseline
            edition = e
            stream.trim(around:e.id)
            let event:StaticString = backward ? "Прокрутка к предыдущей главе" : "Прокрутка к следующей главе"
            EventLog.shared.write(.reader,event,code:mode)
        }
        ready = loaded
        if loaded && startedReading != e.id {
            startedReading = e.id
            let elapsed = Int((ProcessInfo.processInfo.systemUptime-began)*1000)
            timing = "\(source) · \(elapsed) мс"
            let event:StaticString = source == "Скачано" ? "Открытие с диска" : (source == "Предзагрузка" ? "Открытие из предзагрузки" : "Открытие из сети")
            EventLog.shared.write(.reader,event,duration:elapsed)
        }
        if !loaded { meter.pause() }
        spot = place
        guard loaded, !incognito, owner == api.owner else { return }
        if phase == .active { meter.observe(owner,book.id,place) }
        checkpoint.position = nil
        let moved = lastRead?.page != place.page
        lastRead = place
        // A settled scroll can change only the offset within a long page.
        // Persist that offset too, without scheduling a second network update.
        writeback?.cancel()
        writeback = Task {
            do { try await Task.sleep(for:.milliseconds(220)) } catch { return }
            guard alive,owner == api.owner,!Privacy.isOn,let p = lastRead,p.item == e.id else { return }
            p.write(key)
            let history = Visit.key(owner)
            let snapshot = UserDefaults.standard.data(forKey:history)
            let backup = UserDefaults.standard.data(forKey:history+".backup")
            let entry = Visit(book:book,edition:e,page:p.page,date:Date())
            // Move the history JSON work off the UI thread. A synchronous save
            // on close, a profile switch or a history reset always wins.
            let updated = await Task.detached(priority:.utility) {
                entry.prepending(to:snapshot,backup:backup)
            }.value
            guard let updated,!Task.isCancelled,alive,owner == api.owner,!Privacy.isOn,
                  UserDefaults.standard.data(forKey:history) == snapshot else { return }
            if updated.repaired,let snapshot { UserDefaults.standard.set(snapshot,forKey:history+".damaged") }
            Visit.store(updated.data,owner:owner)
        }
        guard moved else { return }
        guard e.inferred != true else { return }
        if offline { OfflineSync.shared.record(owner,book,e,place,offlineBaseline,leaves.count) }
        else {
            OfflineSync.shared.forget(owner,book.id)
            if !adding { writer.offer(api,book,$mark,e,place,leaves.count) }
        }
    }
    func reachedEnd(_ e:Edition) {
        guard alive,!returningToEnd,edition?.id == e.id,owner == api.owner,!incognito,
              DownloadPolicy.autoDelete,let id = current?.file else { return }
        // Keep local pages available for a reverse swipe until the reader closes.
        completedFiles.insert(id)
    }
    func removeFinishedCopies() {
        guard !completedFiles.isEmpty,!incognito,owner == api.owner,DownloadPolicy.autoDelete else { return }
        Shelf.shared.remove(completedFiles,owner:owner)
        completedFiles.removeAll()
    }
    func open(_ choice:Edition,_ from:Spot? = nil) {
        guard !loading,!adding else { return }
        let backwards = choice.order < (edition?.order ?? choice.order)
        returningToEnd = backwards
        began = ProcessInfo.processInfo.systemUptime
        timing = nil
        meter.stop()
        persist()
        let prepared = stream.chapters.first { $0.edition.id == choice.id && $0.file == nil && !offline && !incognito }
        stream.reset()
        checkpoint.position = nil
        startedReading = nil
        lastRead = nil
        offlineBaseline = nil
        edition = choice
        checkingFirst = false
        ready = false
        draft = nil
        problem = nil
        unavailable = nil
        let position = from ?? Spot(choice.id,1)
        spot = position
        loading = true
        fetch = Task {
            defer { loading = false }
            do {
                var chunk:ReaderChapter
                if let job = Shelf.shared.entry(owner,choice),job.complete {
                    chunk = ReaderChapter(edition:choice,pages:job.local,file:job.id,source:"Скачано")
                    offlineBaseline = job.baseline
                } else {
                    if offline { throw Problem("Эта глава не загружена.") }
                    if let prepared { chunk = prepared } else {
                    chunk = ReaderChapter(edition:choice,pages:try await api.pages(book,choice)) }
                }
                try Task.checkCancellation()
                guard owner == api.owner else { throw Problem("Профиль изменился. Откройте главу заново.") }
                guard !chunk.pages.isEmpty else { throw Problem("Нет страниц") }
                source = chunk.source
                spot = Spot(choice.id,backwards ? chunk.pages.count : min(chunk.pages.count,max(1,position.page)))
                let first = PageRules.index(chunk.pages,at:spot.page)
                checkingFirst = filter && chunk.pages.count > 1 && (first < 3 || first >= chunk.pages.count-3)
                stream.chapters = [chunk]
            } catch {
                if Task.isCancelled { return }
                unavailable = error as? ChapterUnavailable
                if unavailable != nil { refreshAfterReading = true }
                EventLog.shared.write(.reader,"Не удалось открыть главу",error:error)
                problem = api.explain(error)
            }
        }
    }
    func needsConfirmation(_ current:Edition,_ target:Edition) -> Bool {
        skipsChapters(current,target) || (!start.automatic && target.translatorID != current.translatorID)
    }
    func requestEdge(_ target:Edition,_ tapped:Bool) {
        guard alive,owner == api.owner,requestTarget == nil else { return }
        let edge:Edition?
        if target.id == before?.id { edge = chapters.first?.edition }
        else if target.id == after?.id { edge = chapters.last?.edition }
        else { return }
        guard let edge else { return }
        if needsConfirmation(edge,target) {
            stream.hints[target.id] = "Коснитесь для подтверждения перехода."
            if tapped { requestTarget = target }
            return
        }
        stream.extend(api,book,from:edge,to:target,owner:owner,offline:offline,filter:filter,speculative:false)
    }
    func skipsChapters(_ current:Edition,_ target:Edition) -> Bool {
        let lower = min(current.order,target.order)
        let upper = max(current.order,target.order)
        return start.orders.contains { $0 > lower && $0 < upper }
    }
    func navigate(_ target:Edition) {
        guard !loading, !adding else { return }
        if let current = edition,needsConfirmation(current,target) {
            requestTarget = target
        } else { open(target) }
    }
    func add(_ folder:Int,_ e:Edition) {
        guard ready, !incognito, !adding else { return }
        adding = true
        let page = spot.page
        Task {
            defer { adding = false }
            do {
                mark = try await api.create(book,edition:e,page:page,folder:folder)
                if let lastRead,let active = edition,lastRead.item == active.id { writer.offer(api,book,$mark,active,lastRead,leaves.count) }
            } catch { EventLog.shared.write(.sync,"Не удалось добавить закладку",error:error); problem = api.explain(error) }
        }
    }
    var body:some View {
        NavigationStack {
            readerSurface
                .toolbar { header }
                .modifier(ReaderNavigationBar(visible:bars || leaves.isEmpty))
        }.tint(Accent.color(accent))
        .overlay(alignment:.topTrailing) {
            if showTiming,let timing {
                Text(timing).font(.caption.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal,10).padding(.vertical,6).background(.black.opacity(0.82),in:Capsule())
                    .padding(.top,bars ? 66 : 8).padding(.trailing,10).allowsHitTesting(false)
            }
        }
        .overlay(alignment:.bottom) {
            if counter && !bars && !leaves.isEmpty {
                Text("\(spot.page) / \(leaves.last?.page ?? leaves.count)")
                    .font(.caption.monospacedDigit().bold()).foregroundStyle(.white)
                    .padding(.horizontal,12).padding(.vertical,6).background(.black.opacity(0.7),in:Capsule())
                    .padding(.bottom,8).allowsHitTesting(false)
            }
        }
        .sheet(isPresented:$preferences) {
            NavigationStack {
                ReadingLayoutOptions().toolbar { ToolbarItem(placement:.confirmationAction) { Button("Готово") { preferences = false } } }
            }
        }
        .onChange(of:awake) { _,on in keepAwake(on && phase == .active) }
        .onChange(of:api.network.revision) { _,_ in
            if api.online == true, !offline, leaves.isEmpty, !loading, let e = edition { open(e,spot.item == e.id ? spot : nil) }
        }
        .statusBarHidden(!bars && !leaves.isEmpty)
        .onAppear { SyncStore.shared.reading = true; alive = true; keepAwake(awake && phase == .active); if edition == nil { bars = !startHidden; owner = api.owner; open(start.edition,start.spot) } }
        .onReceive(Shelf.shared.$wireless.removeDuplicates()) { canPrefetch = $0 }
        .task(id:"\(startedReading ?? -1).\(incognito).\(noAdvance).\(noPrefetch).\(phase == .active).\(wifiOnly && !canPrefetch).\(api.owner)",priority:.utility) {
            stream.stopWarming()
            guard !noAdvance,phase == .active,let e = edition,startedReading == e.id,owner == api.owner,
                  let next = after,chapters.last?.edition.id == e.id,!needsConfirmation(e,next) else { return }
            let local = Shelf.shared.entry(owner,next)?.complete == true
            guard !incognito,local || (!offline && !noPrefetch && (!wifiOnly || canPrefetch)) else { return }
            stream.extend(api,book,from:e,to:next,owner:owner,offline:offline,filter:filter,speculative:true)
        }
        .task(id:api.network.revision,priority:.utility) {
            guard !incognito,api.online == true,let url = book.cover else { return }
            await CoverCache.shared.warm([url],maxRequests:1,wifi:DownloadPolicy.wifiOnly)
        }
        .task(id:"\(startedReading ?? -1).\(spot.page/3).\(incognito).\(phase == .active).\(wifiOnly && !canPrefetch)",priority:.utility) {
            guard let startedReading,startedReading == spot.item,phase == .active,
                  !incognito,!offline,(!wifiOnly || canPrefetch),let first = leaves.first,!first.url.isFileURL else { return }
            await PageBytes.warm(visible,from:spot.page,wifiOnly:wifiOnly)
        }
        .task(id:"\(edition?.id ?? 0).\(leaves.first?.id ?? 0).\(filter)") {
            guard let chapter = current,filter,chapter.pages.count > 1 else {
                checkingFirst = false
                return
            }
            let pages = chapter.pages
            let pivot = PageRules.index(pages,at:spot.page)
            let edges = pages.indices.filter { $0 < 3 || $0 >= pages.count - 3 }
            let endFirst = returningToEnd && checkingFirst
            let sequence = endFirst ? Array(edges.reversed()) : (edges.contains(pivot) ? [pivot] : []) + edges.filter{$0 != pivot}
            for i in sequence {
                guard !Task.isCancelled else { return }
                let leaf = pages[i]
                if chapter.scanned.contains(leaf.page) { continue }
                let match = await PageBytes.credit(leaf)
                guard !Task.isCancelled,chapter.token == current?.token,filter else { return }
                stream.update(chapter.edition.id) { row in
                    row.scanned.insert(leaf.page)
                    if match && row.hidden.count < pages.count-1 { row.hidden.insert(leaf.page) }
                }
                if checkingFirst {
                    if endFirst,let last = visible.last {
                        spot = Spot(spot.item,last.page,last.id,1)
                        if current?.scanned.contains(last.page) == false && pages.suffix(3).contains(where:{$0.page == last.page}) { continue }
                    }
                    checkingFirst = false
                }
            }
            checkingFirst = false
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(12)) } catch { break }
                if !incognito && phase == .active { meter.tick() }
            }
        }
        .onChange(of:phase) { _,state in
            keepAwake(awake && state == .active)
            if state != .active { meter.stop(); persist() }
            else if ready && !incognito && owner == api.owner { meter.observe(owner,book.id,spot) }
        }
        .onDisappear {
            keepAwake(false)
            meter.stop()
            alive = false
            fetch?.cancel()
            stream.cancel()
            persist()
            removeFinishedCopies()
            SyncStore.shared.reading = false
            SyncStore.shared.run(api)
            if incognito { Task { await PageBytes.shared.releaseMemory() } }
        }
        .alert(positionSaved ? "Позиция уже сохранена" : "Сохранить на RanobeLib?",isPresented:$confirm) {
            if positionSaved {
                Button("Готово",role:.cancel) {}
            } else {
                Button("Сохранить") { if let e = edition, ready { writer.offer(api,book,$mark,e,spot,leaves.count,manual:true) } }
                Button("Отмена",role:.cancel) {}
            }
        } message: { Text("\(edition?.title ?? "") · страница \(spot.page)\n\(edition?.displayTeam ?? "")") }
        .alert("Перейти к другой главе?",isPresented:Binding(get:{requestTarget != nil},set:{if !$0 {requestTarget = nil}}),presenting:requestTarget) { target in
            Button("Читать") { open(target) }
            Button("Отмена",role:.cancel) {}
        } message: { target in
            if let current = edition,skipsChapters(current,target) {
                Text("Между этими главами есть другие переводы. Откроется \(target.title) · \(target.displayTeam). Чтобы увидеть пропущенные главы, выберите «Все переводы» в оглавлении.")
            } else { Text("Изменится перевод. \(target.title) · \(target.displayTeam)") }
        }
    }
    @ViewBuilder private var readerSurface:some View {
        let canvasColor:UIColor = oled && paper == 0 ? .black : PaperColor.resolve(paper)
        ZStack {
            Color(uiColor:canvasColor).ignoresSafeArea()
            if !leaves.isEmpty,!checkingFirst {
                if let e = edition {
                    NovelView(rows:leaves,mode:mode,page:spot.page,jump:jump,paper:paper,edges:edges,
                              next:!noAdvance && e.neighbor(1,in:list) != nil,previous:!noBackSwipe && e.neighbor(-1,in:list) != nil,
                              changed:{ page in
                                  guard e.id == edition?.id else { return }
                                  change(Spot(e.id,page),true)
                                  if page == leaves.count { reachedEnd(e) }
                              },toggle:{ bars.toggle() },turn:{ delta in
                                  if let target = e.neighbor(delta,in:list) { navigate(target) }
                              }).id("\(e.id)-\(mode)")
                }
            }
            if loading || checkingFirst { ProgressView().padding(20).appPanel(.regularMaterial,in:Capsule()) }
            if leaves.isEmpty && !loading, let e = edition {
                ViewThatFits(in:.vertical) {
                    failureCard(e)
                    ScrollView { failureCard(e).frame(maxWidth:.infinity) }
                }
            }
            if bars || leaves.isEmpty { controls.zIndex(2) }
        }
    }

    private func failureCard(_ e:Edition) -> some View {
        VStack(spacing:18) {
            if let unavailable {
                Image(systemName:unavailable == .pending ? "clock" : "book.closed").font(.largeTitle)
                Text(unavailable == .pending ? "Глава на модерации" : "Глава недоступна").font(.headline)
            }
            Text(problem ?? "Нет страниц").multilineTextAlignment(.center)
            Button(unavailable == nil ? "Повторить" : "Проверить ещё раз") { open(e,spot.item == e.id ? spot : nil) }
                .buttonStyle(.bordered)
            if unavailable != nil {
                let others = e.alternatives(in:start.translations[e.order] ?? [])
                if !others.isEmpty {
                    Menu {
                        ForEach(others) { version in
                            Button(version.translationTitle) {
                                let saved = incognito ? nil : Spot.read(key+".\(version.id)")
                                open(version,Mark.resume(version.id,remote:incognito ? nil : mark,saved:saved))
                            }
                        }
                    } label: { Label("Другой перевод",systemImage:"person.2") }
                }
                Button("К оглавлению") { dismiss() }
            }
        }.padding(24).frame(maxWidth:380).appPanel(.regularMaterial,in:RoundedRectangle(cornerRadius:20)).padding()
    }

    private func setRevealing(_ value:Bool) {
        stream.update(spot.item) { $0.revealing = value }
    }
    @ToolbarContentBuilder private var header:some ToolbarContent {
        ToolbarItem(placement:.cancellationAction) {
            Button { dismiss() } label: { Image(systemName:"xmark").actionForeground() }.accessibilityLabel("Закрыть читалку")
        }
        ToolbarItem(placement:.principal) {
            VStack(spacing:2) {
                Text(edition?.title ?? "").font(.subheadline.bold()).foregroundStyle(Color.primary).lineLimit(1).minimumScaleFactor(0.7)
                Text(edition?.displayTeam ?? "").font(.caption2).foregroundStyle(Color.primary.opacity(0.82)).lineLimit(1)
            }
        }
        ToolbarItemGroup(placement:.topBarTrailing) {
            Menu {
                Button("Параметры чтения",systemImage:"slider.horizontal.3") { preferences = true }
                Picker("Чтение",selection:$mode) {
                    Text("Лента").tag(0)
                    Text("Слева направо").tag(1)
                    Text("Справа налево").tag(2)
                }
                Toggle("Переход к следующей главе",isOn:Binding(get:{!noAdvance},set:{noAdvance = !$0}))
                Toggle("Свайп вниз к предыдущей главе",isOn:Binding(get:{!noBackSwipe},set:{noBackSwipe = !$0}))
                Toggle("Скрывать рекламу · бета",isOn:$filter)
                if filter && leaves.count > 1 {
                    if hidden.contains(spot.page) {
                        Button("Оставить эту страницу") { stream.update(spot.item) { row in row.hidden.remove(spot.page) } }
                    } else if hidden.count < leaves.count-1 {
                        Button("Скрыть эту страницу") { stream.update(spot.item) { row in row.hidden.insert(spot.page); row.revealing = false } }
                    }
                }
                if filter && !hidden.isEmpty { Toggle("Показать скрытые (\(hidden.count))",isOn:Binding(get:{revealing},set:setRevealing)) }
            } label: { Image(systemName:"slider.horizontal.3").actionForeground() }.accessibilityLabel("Настройки чтения")
            if incognito { Image(systemName:"eye.slash.fill").actionForeground() }
            else if edition?.inferred == true { Image(systemName:"iphone").actionForeground().accessibilityLabel("Позиция только на устройстве") }
            else if offline { Image(systemName:"arrow.down.circle.fill").actionForeground() }
            else if adding { ProgressView() }
            else if edition != nil,mark != nil {
                Button { confirm = true } label: { Image(systemName:"bookmark.fill").actionForeground() }
                    .accessibilityLabel(positionSaved ? "Позиция сохранена" : "Сохранить на сайте").disabled(!ready)
            } else if let e = edition, api.user != nil {
                Menu {
                    Section("Добавить в папку RanobeLib") {
                        ForEach(api.folders.keys.filter{$0 > 0}.sorted(),id:\.self) { key in
                            Button(api.folders[key] ?? "Папка") { add(key,e) }
                        }
                        if api.folders.count < 2 { Text("Обновите библиотеку") }
                    }
                } label: { Image(systemName:"bookmark").actionForeground() }.disabled(!ready)
            }
        }
    }
    func footer(_ e:Edition) -> some View {
        HStack(spacing:10) {
            if arrows { chapterButton(e,mode == 2 ? 1 : -1) }
            if leaves.count > 1 {
                ReadingScrubber(page:Int(draft ?? Double(spot.page)),count:leaves.count,mode:mode,color:Accent.color(accent)) { page,commit in
                    if commit {
                        ready = false
                        let shown = visible
                        let actual = shown.isEmpty ? page : shown[PageRules.index(shown,at:page)].page
                        spot = Spot(e.id,actual)
                        draft = nil
                        jump += 1
                    } else { draft = Double(page) }
                }
            } else { Spacer().frame(height:44) }
            Text("\(Int(draft ?? Double(spot.page)) * 100 / max(1,leaves.count))%").font(.caption.monospacedDigit())
                .foregroundStyle(Accent.color(accent)).fixedSize()
            if arrows { chapterButton(e,mode == 2 ? -1 : 1) }
        }.padding(.horizontal,arrows ? 6 : 16)
            .appPanel(.regularMaterial,in:Capsule()).padding(.horizontal,16).padding(.bottom,5).disabled(adding)
    }
    private func chapterButton(_ e:Edition,_ delta:Int) -> some View {
        let target = e.neighbor(delta,in:list)
        let back = delta < 0
        return Button { if let target { navigate(target) } } label: {
            Image(systemName:back != (mode == 2) ? "backward.end.fill" : "forward.end.fill")
                .frame(width:44,height:44).contentShape(Rectangle())
        }.disabled(target == nil).accessibilityLabel(back ? "Предыдущая глава" : "Следующая глава")
    }
    var controls:some View {
        VStack {
            if !leaves.isEmpty, let note = problem ?? writer.note {
                Text(note).font(.footnote).padding(10).appPanel(.regularMaterial,in:RoundedRectangle(cornerRadius:12)).padding(.horizontal)
            }
            Spacer()
            if filter, !hidden.isEmpty {
                Button(revealing ? "Скрыть снова" : "Скрыто страниц · \(hidden.count)   Показать") { setRevealing(!revealing) }.font(.caption).buttonStyle(.bordered)
            }
            if let e = edition, !leaves.isEmpty { footer(e) }
        }
    }
}

private struct ReadingScrubber:View {
    let page:Int
    let count:Int
    let mode:Int
    let color:Color
    let move:(Int,Bool)->Void
    private func pageAt(_ x:CGFloat,_ width:CGFloat) -> Int {
        let progress = PageRules.progress(Double((x-5)/max(1,width-10)),mode:mode)
        return 1+Int((progress*Double(count-1)).rounded())
    }
    var body:some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let progress = CGFloat(max(0,min(1,Double(page-1)/Double(max(1,count-1)))))
            let track = max(1,width-10)
            ZStack(alignment:.leading) {
                Capsule().fill(color.opacity(0.22)).frame(height:3)
                Capsule().fill(color).frame(width:track*progress,height:3)
                Circle().fill(color).frame(width:10,height:10).offset(x:track*progress-5)
            }.frame(width:track,height:44).padding(.horizontal,5)
                .scaleEffect(x:mode == 2 ? -1 : 1,y:1)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("scrubber"))
                    .onChanged { move(pageAt($0.location.x,width),false) }
                    .onEnded { move(pageAt($0.location.x,width),true) })
                .coordinateSpace(name:"scrubber")
        }.frame(height:44)
        .accessibilityElement(children:.ignore).accessibilityLabel("Страница")
        .accessibilityValue("\(page) из \(count)")
        .accessibilityAdjustableAction { direction in
            move(min(count,max(1,page+(direction == .increment ? 1 : -1))),true)
        }
    }
}
