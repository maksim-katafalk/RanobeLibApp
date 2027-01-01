import SwiftUI

private struct ChapterBadge:View {
    let count:Int
    var body:some View {
        if count > 0 {
            Text(count > 99 ? "99+" : String(count)).font(.caption2.bold()).monospacedDigit()
                .foregroundStyle(.white).padding(.horizontal,5).frame(minWidth:20,minHeight:20)
                .background(Color(red:0.83,green:0.10,blue:0.16),in:Capsule())
                .overlay(Capsule().stroke(.black.opacity(0.35),lineWidth:1))
                .accessibilityLabel("Новых глав \(count)")
        }
    }
}

private struct ShelfTile:View {
    @AppStorage("accent") private var accent = Accent.standard
    let book:Book
    let row:Bool
    let pinned:Bool
    let count:Int
    let offline:Int
    let editing:Bool
    let checked:Bool
    var cover:some View {
        Color.primary.opacity(0.08).aspectRatio(0.7,contentMode:.fit)
            .overlay { BookCover(url:book.cover) }.clipShape(RoundedRectangle(cornerRadius:row ? 8 : 12))
            .overlay(alignment:.topTrailing) { ChapterBadge(count:count).padding(4) }
            .overlay(alignment:.bottomLeading) {
                if pinned { Image(systemName:"pin.fill").foregroundStyle(Accent.fill(accent)).font(.caption2).padding(5).background(.black.opacity(0.8),in:Circle()).padding(4) }
            }
            .overlay {
                if editing {
                    RoundedRectangle(cornerRadius:10).fill(Color.black.opacity(checked ? 0.53 : 0.25))
                    Image(systemName:checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(.white).font(.title2).background(.black.opacity(0.6),in:Circle())
                }
            }
    }
    var details:some View {
        VStack(alignment:.leading,spacing:4) {
            Text(book.title).font(row ? .headline : .subheadline.weight(.semibold))
                .lineLimit(2,reservesSpace:!row).multilineTextAlignment(.leading)
            HStack(spacing:6) {
                if offline > 0 { Label("\(offline)",systemImage:"arrow.down.circle.fill").foregroundStyle(Accent.color(accent)).accessibilityLabel("Загружено глав \(offline)") }
                if let p = book.page,p > 0 { Text("Стр. \(p)").lineLimit(1) }
                else if row && offline == 0 { Text("Открыть главы") }
            }.font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var body:some View {
        if row {
            HStack(spacing:13) {
                cover.frame(width:62)
                details
                if !editing { Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(.tertiary) }
            }.contentShape(Rectangle())
        } else {
            VStack(alignment:.leading,spacing:8) { cover; details }.contentShape(Rectangle())
        }
    }
}

struct LibraryRemoval:Identifiable {
    let book:Book
    let owner:Int
    var id:String { book.id }
}
struct RemoveBookmark:ViewModifier {
    @Binding var pending:LibraryRemoval?
    @EnvironmentObject private var api:Service
    @State private var failure:String?
    var removed:()->Void = {}
    func body(content:Content) -> some View {
        content.alert("Убрать из библиотеки?",isPresented:Binding(get:{ pending != nil },set:{ if !$0 { pending = nil } }),presenting:pending) { choice in
            Button("Отмена",role:.cancel) {}
            Button("Удалить",role:.destructive) {
                Task {
                    do {
                        try await api.removeFromLibrary(choice.book,uid:choice.owner)
                        if api.owner == choice.owner { removed() }
                    } catch { failure = api.explain(error) }
                }
            }
        } message: { choice in
            if choice.owner == 0 {
                Text("«\(choice.book.title)» исчезнет из библиотеки на устройстве. История и скачанные главы останутся.")
            } else {
                Text("Закладка «\(choice.book.title)» и её прогресс на сайте RanobeLib будут удалены. На сайте также может сброситься оценка. История и скачанные главы на устройстве останутся.")
            }
        }.alert("Не удалось убрать тайтл",isPresented:Binding(get:{failure != nil},set:{if !$0 { failure = nil }})) {
            Button("Закрыть") {}
        } message: { Text(failure ?? "") }
    }
}

struct TitleButtons:View {
    let book:Book
    let url:URL?
    @Binding var mark:Mark?
    let checking:Bool
    let failed:Bool
    let retry:()->Void
    @EnvironmentObject private var api:Service
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("privateReading") private var privacy = false
    @State private var removal:LibraryRemoval?
    @State private var working = false
    @State private var site = false
    @State private var error:String?
    private var guest:Bool { !api.hasLogin && api.user == nil }
    private var member:Bool {
        if guest { return api.guestBooks.contains{$0.id == book.id} }
        if mark != nil { return true }
        return (checking || api.online != true || failed) && api.books.contains{$0.id == book.id}
    }
    private func icon(_ symbol:String,selected:Bool = false) -> some View {
        Image(systemName:symbol).font(.body.weight(.medium))
            .foregroundStyle(selected ? Accent.ink(accent) : Accent.color(accent))
            .frame(width:48,height:36)
            .background(selected ? Accent.fill(accent) : Color(uiColor:.tertiarySystemFill),in:RoundedRectangle(cornerRadius:10,style:.continuous))
            .frame(height:44).contentShape(Rectangle())
    }
    private func add(_ folder:Int,uid:Int) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let fresh = try await api.addToLibrary(book,folder:folder,uid:uid)
                if api.user == uid { mark = fresh }
            } catch { self.error = api.explain(error) }
        }
    }
    @ViewBuilder private var bookmark:some View {
        if member {
            Button { removal = LibraryRemoval(book:book,owner:api.owner) } label: { icon("bookmark.fill",selected:true) }
                .accessibilityLabel("Убрать из библиотеки")
        } else if guest {
            Button {
                do { try api.changeGuest(book,adding:true) }
                catch { self.error = api.explain(error) }
            } label: { icon("bookmark") }.accessibilityLabel("Добавить в библиотеку на устройстве")
        } else if failed {
            Button(action:retry) { icon("arrow.clockwise") }.accessibilityLabel("Повторить проверку закладки")
        } else if let uid = api.user {
            Menu {
                Section("Добавить в библиотеку RanobeLib") {
                    ForEach(api.folders.keys.filter{$0 > 0}.sorted(),id:\.self) { id in
                        Button(api.folders[id] ?? "Папка") { add(id,uid:uid) }
                    }
                    if api.folders.count < 2 { Button("Обновить папки") { api.perform { try await api.reload() } } }
                }
            } label: { icon("bookmark") }.accessibilityLabel("Добавить в библиотеку")
        }
    }
    var body:some View {
        HStack(spacing:8) {
            if !privacy {
                bookmark.disabled(working || (!guest && (checking || api.online != true || api.user == nil)))
            }
            if let url {
                Button { site = true } label: { icon("safari") }.accessibilityLabel("Открыть на сайте")
                    .fullScreenCover(isPresented:$site) { InAppSafari(url:url).ignoresSafeArea() }
            }
            if working { ProgressView().controlSize(.small) }
        }.buttonStyle(.plain)
        .modifier(RemoveBookmark(pending:$removal,removed:{mark = nil}))
        .alert("Не удалось добавить тайтл",isPresented:Binding(get:{error != nil},set:{if !$0 {error = nil}})) {
            Button("Закрыть") {}
        } message: { Text(error ?? "") }
    }
}

struct LibraryView:View {
    @EnvironmentObject private var api:Service
    @ObservedObject private var pending = OfflineSync.shared
    @ObservedObject private var shelf = Shelf.shared
    @ObservedObject private var following = Following.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("library.rows") private var rows = false
    @AppStorage("library.sort") private var sort = 0
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("accent") private var accent = Accent.standard
    @State private var removal:LibraryRemoval?
    @State private var snapshot = [Book]()
    @State private var snapshotOwner = -1
    @State private var downloaded = false
    @State private var filtering = false
    @State private var onlyLocal = false
    @State private var onlyPinned = false
    @State private var progress = 0
    @State private var query = ""
    @State private var pinBooks = [Book]()
    @State private var scanning = false
    private var term:String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var filtered:Bool { filter != 0 || onlyLocal || onlyPinned || progress != 0 || !term.isEmpty }
    private var scanKey:String { "\(api.owner).\(api.folder).\(api.network.revision).\(filtered).\(downloaded).\(api.restoring).\(filtering)" }
    private func reset() {
        filter = 0
        onlyLocal = false
        onlyPinned = false
        progress = 0
        query = ""
        finish()
    }
    private var filters:some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField("Название тайтла",text:$query).appInput("ranobelib.input.filter").autocorrectionDisabled()
                    Picker("Подборка",selection:$filter) {
                        Text("Все").tag(0)
                        Text("Отслеживаемые").tag(1)
                        Text("С новыми главами").tag(2)
                        Text("Закреплённые").tag(3)
                        Text("Начатые").tag(4)
                    }.foregroundStyle(Accent.color(accent)).onChange(of:filter) { _,value in
                        if value == 4 { progress = 0 }
                        if value == 3 { onlyPinned = false }
                    }
                    if filter != 4 {
                        Picker("Чтение",selection:$progress) {
                            Text("Любое").tag(0)
                            Text("Начатые").tag(1)
                            Text("Не начаты").tag(2)
                        }.foregroundStyle(Accent.color(accent))
                    }
                    if !downloaded { Toggle("Есть скачанные главы",isOn:$onlyLocal) }
                    if filter != 3 { Toggle("Только закреплённые",isOn:$onlyPinned) }
                } footer: { Text("Условия применяются вместе в выбранной папке. Удерживайте обложку в библиотеке, чтобы закрепить тайтл сверху.") }
                AccentButton("Сбросить фильтры") { reset() }.disabled(!filtered)
            }.toggleStyle(AccentSwitchStyle())
            .oledSurface().navigationTitle("Фильтры").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Готово") { filtering = false } } }
        }.presentationDetents([.medium,.large])
    }
    private func savePins(_ known:[Book]) {
        let defaults = UserDefaults.standard
        defaults.set(pins.sorted(),forKey:pinKey)
        var seen = Set<String>()
        pinBooks = (known + pinBooks).filter { pins.contains($0.id) && seen.insert($0.id).inserted }
        if let bytes = try? JSONEncoder().encode(pinBooks) { defaults.set(bytes,forKey:pinKey+".books") }
    }
    private func togglePin(_ book:Book) {
        guard !privacy else { return }
        if !pins.insert(book.id).inserted { pins.remove(book.id) }
        savePins([book])
    }
    private func scan() async {
        guard !downloaded,!filtering,filtered,!api.busy,!api.restoring,api.more,api.user != nil,api.online == true else { return }
        let ticket = scanKey
        scanning = true
        defer { scanning = false }
        do {
            while api.more && !api.busy && ticket == scanKey {
                try Task.checkCancellation()
                let n = api.books.count
                try await api.load(api.folder,append:true)
                if n == api.books.count { break }
                try await Task.sleep(for:.milliseconds(200))
            }
        } catch {
            if !Task.isCancelled && ticket == scanKey && !(error is CancellationError) { api.connectionError = api.explain(error) }
        }
    }
    @AppStorage("library.filter") private var filter = 0
    @State private var editing = false
    @State private var selection = Set<String>()
    @State private var pins = Set<String>()
    @State private var lastOpened = [String:Date]()
    @State private var selected:Book?
    @State private var openLocal:String?
    @State private var updates = false
    private var pinKey:String { "library.pins.\(api.owner)" }
    private var tracked:[Followed] { following.entries.filter{$0.owner == api.owner} }
    private var news:[String:Int] { Dictionary(tracked.map{($0.id,$0.count)},uniquingKeysWith:max) }
    private var available:[SavedChapter] { shelf.items.filter{$0.owner == api.owner && $0.complete} }
    private func localState() {
        snapshotOwner = api.owner
        snapshot = CachedLibrary.read(api.owner)
        pins = Set(UserDefaults.standard.stringArray(forKey:pinKey) ?? [])
        let bytes = UserDefaults.standard.data(forKey:pinKey+".books") ?? Data()
        pinBooks = ((try? JSONDecoder().decode([Book].self,from:bytes)) ?? []).filter { pins.contains($0.id) }
        lastOpened = privacy ? [:] : Dictionary(Visit.list(api.owner).map{($0.id,$0.date)},uniquingKeysWith:max)
    }
    private func finish() { selection.removeAll(); editing = false }
    private func visible(_ files:[SavedChapter],_ counts:[String:Int]) -> [Book] {
        var seen = Set<String>()
        let library = api.hasLogin || api.user != nil ? api.books : api.guestBooks
        var books = downloaded ? files.map(\.book) : library
        if !downloaded && api.folder == 0 && api.hasLogin && snapshotOwner == api.owner &&
              (api.online != true || api.connectionError != nil || api.restoring) { books += snapshot }
        // Downloading, pinning and subscribing do not create library entries.
        if !downloaded && api.folder == 0,api.more,snapshotOwner == api.owner {
            books += snapshot.filter { pins.contains($0.id) }
        }
        let local = Set(files.map { $0.book.id })
        let q = term
        books = books.filter { b in
            guard seen.insert(b.id).inserted else { return false }
            if onlyLocal && !local.contains(b.id) { return false }
            if onlyPinned && !pins.contains(b.id) { return false }
            if !q.isEmpty && !b.title.localizedStandardContains(q) { return false }
            let started = lastOpened[b.id] != nil || (b.page ?? 0) > 0
            if filter != 4 && ((progress == 1 && !started) || (progress == 2 && started)) { return false }
            switch filter {
            case 1:return counts[b.id] != nil
            case 2:return (counts[b.id] ?? 0) > 0
            case 3:return pins.contains(b.id)
            case 4:return started
            default:return true
            }
        }
        return books.sorted { a,b in
            if pins.contains(a.id) != pins.contains(b.id) { return pins.contains(a.id) }
            switch sort {
            case 1: return (lastOpened[a.id] ?? .distantPast) > (lastOpened[b.id] ?? .distantPast)
            case 2: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case 3: return (counts[a.id] ?? 0) > (counts[b.id] ?? 0)
            default: return false
            }
        }
    }
    private func select(_ book:Book) {
        if editing {
            if !selection.insert(book.id).inserted { selection.remove(book.id) }
        } else if downloaded { openLocal = book.id }
        else { selected = book }
    }
    private func refresh() async {
        if api.user != nil && !downloaded && !api.busy && !api.restoring && !scanning {
            api.busy = true
            let ticket = api.network.revision
            do { try await api.reload() } catch {
                if api.network.accepts(ticket) && !Task.isCancelled && !(error is CancellationError) { api.connectionError = api.explain(error) }
            }
            api.busy = false
        }
        if !downloaded && api.online == true { await following.check(manual:true) }
        localState()
    }
    private var options:some View {
        Menu {
            Button("Выбрать",systemImage:"checkmark.circle") { editing = true }
            Picker("Отображение",selection:$rows) {
                Label("Сетка",systemImage:"square.grid.2x2").tag(false)
                Label("Список",systemImage:"list.bullet").tag(true)
            }.pickerStyle(.inline)
            Menu {
                Picker("Сортировка",selection:$sort) {
                    Text(downloaded ? "По загрузке" : "По обновлению").tag(0)
                    Text("Недавно открытые").tag(1)
                    Text("По названию").tag(2)
                    Text("По числу новых глав").tag(3)
                }.pickerStyle(.inline)
            } label: { Label("Сортировка",systemImage:"arrow.up.arrow.down") }
            Button("Обновить",systemImage:"arrow.clockwise") { Task { await refresh() } }.disabled(api.busy)
        } label: { Image(systemName:"ellipsis").foregroundStyle(Accent.color(accent)) }.accessibilityLabel("Вид и сортировка")
    }
    private func actions(_ books:[Book]) -> some View {
        let all = Set(books.map(\.id))
        let unpin = selection.isSubset(of:pins)
        return HStack {
            Button(selection == all ? "Снять выбор" : "Выбрать все") { selection = selection == all ? [] : all }
            Spacer()
            Text("\(selection.count)").monospacedDigit()
            Spacer()
            Menu {
                Button(unpin ? "Открепить" : "Закрепить",systemImage:unpin ? "pin.slash" : "pin") {
                    if unpin { pins.subtract(selection) } else { pins.formUnion(selection) }
                    savePins(books)
                    finish()
                }.disabled(privacy)
                Button("Обновления просмотрены",systemImage:"checkmark") {
                    following.acknowledge(api.owner,selection); finish()
                }.disabled(privacy)
            } label: { Label("Действия",systemImage:"ellipsis.circle") }.disabled(selection.isEmpty)
        }.font(.subheadline.bold()).padding().appPanel(.bar)
    }
    @ViewBuilder private func controls(_ total:Int) -> some View {
        AccentSegments("Раздел",selection:$downloaded,items:[("Все",false),("Скачанные",true)]).disabled(editing)
        HStack {
            if !downloaded && api.user != nil {
                Menu {
                    ForEach(api.folders.keys.sorted(),id:\.self) { key in
                        Button(api.folders[key] ?? "") { api.perform { try await api.load(key) } }
                    }
                } label: { Label(api.folders[api.folder] ?? "Все папки",systemImage:"folder").foregroundStyle(Accent.color(accent)) }
                    .disabled(api.online != true || api.busy || editing || api.restoring || scanning).lineLimit(1)
            }
            Spacer()
            NavigationLink { OfflineView() } label: {
                Label("Загрузки · \(total)",systemImage:"arrow.down.circle.fill").foregroundStyle(Accent.color(accent))
            }
        }.font(.subheadline.weight(.semibold)).frame(minHeight:38)
        if filtered {
            HStack {
                Button { reset() } label: { Label("Сбросить фильтры",systemImage:"xmark.circle.fill") }.disabled(editing)
                if scanning { ProgressView().controlSize(.small) }
            }.font(.caption.bold()).buttonStyle(.bordered)
        }
        if !downloaded {
            if api.online == false || api.connectionError != nil {
                Button { api.retryConnection() } label: { Label(api.online == false ? ConnectionNotice.offline : "Обновить библиотеку",systemImage:"arrow.clockwise") }
            } else if api.user == nil && !api.busy && !api.restoring { SignIn().buttonStyle(.bordered) }
            if pending.entries.contains(where:{$0.owner == api.owner}), !privacy, api.user != nil {
                AccentButton("Синхронизировать офлайн-прогресс") { Task { await pending.drain(api) } }
            }
            if let message = api.warning { Text(message).foregroundStyle(.orange).font(.footnote) }
        }
    }
    var body:some View {
        let useRows = rows || typeSize.isAccessibilitySize
        let files = available
        let counts = news
        let books = visible(files,counts)
        let members = Set((api.hasLogin ? api.books : api.guestBooks).map(\.id))
        let sizes = Dictionary(grouping:files,by:{$0.book.id}).mapValues{$0.count}
        let unread = counts.values.reduce(0,+)
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                controls(files.count)
                if books.isEmpty && !scanning && (!api.busy || downloaded) {
                    ContentUnavailableView(filtered ? "Ничего не найдено" : downloaded ? "Нет скачанных тайтлов" : "Тайтлов пока нет",systemImage:downloaded ? "arrow.down.circle" : "books.vertical",description:Text(filtered ? "Сбросьте фильтр, чтобы увидеть все тайтлы." : downloaded ? "Скачайте главы в карточке тайтла." : "Нажмите на закладку под названием тайтла, чтобы добавить его сюда."))
                }
                LazyVGrid(columns:useRows ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum:102,maximum:174),spacing:12,alignment:.top)],alignment:.leading,spacing:16) {
                    ForEach(books) { book in
                        Button { select(book) } label: {
                            ShelfTile(book:book,row:useRows,pinned:pins.contains(book.id),count:counts[book.id] ?? 0,offline:sizes[book.id] ?? 0,editing:editing,checked:selection.contains(book.id))
                        }.buttonStyle(.plain)
                        .contextMenu {
                            if !editing && !privacy {
                                Button(pins.contains(book.id) ? "Открепить" : "Закрепить",
                                       systemImage:pins.contains(book.id) ? "pin.slash" : "pin") { togglePin(book) }
                                if !downloaded || members.contains(book.id) {
                                    Button("Убрать из библиотеки",systemImage:"bookmark.slash",role:.destructive) {
                                        removal = LibraryRemoval(book:book,owner:api.owner)
                                    }.disabled(api.hasLogin && (api.online != true || api.user == nil))
                                }
                            }
                        }
                    }
                }
                if !downloaded && api.busy { ProgressView().frame(maxWidth:.infinity) }
                else if !downloaded && api.online == true && api.more && !scanning && !api.restoring {
                    AccentButton("Загрузить ещё") { api.perform { try await api.load(api.folder,append:true) } }.frame(maxWidth:.infinity)
                }
            }.padding(.horizontal,16).padding(.vertical,10)
        }.oledSurface(plain:true).navigationTitle("Библиотека")
        .toolbar {
            ToolbarItemGroup(placement:.topBarTrailing) {
                if editing { AccentButton("Готово") { finish() } }
                else {
                    Button { filtering = true } label: {
                        Image(systemName:filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle").foregroundStyle(Accent.color(accent))
                    }.accessibilityLabel("Фильтры")
                    Button { updates = true } label: {
                        Image(systemName:unread > 0 ? "bell.fill" : "bell").foregroundStyle(Accent.color(accent))
                            .overlay(alignment:.topTrailing) { ChapterBadge(count:unread).fixedSize().offset(x:9,y:-6) }
                    }.accessibilityLabel("Обновления, новых глав \(unread)")
                    options
                }
            }
        }
        .onChange(of:api.online) { _,_ in localState() }
        .modifier(RemoveBookmark(pending:$removal))
        .onChange(of:api.libraryRevision) { _,_ in localState() }
        .task(id:scanKey) { await scan() }
        .sheet(isPresented:$filtering) { filters }
        .safeAreaInset(edge:.bottom) { if editing { actions(books) } }
        .onReceive(NotificationCenter.default.publisher(for:.cloudApplied)) { _ in localState() }
        .refreshable { await refresh() }.onAppear { localState() }
        .onChange(of:api.owner) { _,_ in reset(); filtering = false; selected = nil; openLocal = nil; localState() }
        .onChange(of:privacy) { _,_ in localState() }
        .onChange(of:downloaded) { _,_ in reset() }
        .navigationDestination(item:$openLocal) { id in OfflineView(slug:id) }
        .sheet(item:$selected,onDismiss:localState) { Contents(book:$0) }
        .sheet(isPresented:$updates,onDismiss:localState) { UpdatesView() }
    }
}

private struct UpdatesView:View {
    @AppStorage("accent") private var accent = Accent.standard
    @EnvironmentObject private var api:Service
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var following = Following.shared
    @AppStorage("privateReading") private var privacy = false
    @State private var selected:Book?
    var body:some View {
        let list = following.entries.filter{$0.owner == api.owner && $0.count > 0}
            .sorted{($0.checkedAt ?? .distantPast) > ($1.checkedAt ?? .distantPast)}
        NavigationStack {
            AppList {
                NavigationLink { Watchlist() } label: { AccentRow("Отслеживаемые",systemImage:"bell") }
                if privacy { Text("Проверка обновлений приостановлена в приватном режиме.").foregroundStyle(.secondary) }
                else if following.checking { ProgressView("Проверяем главы…") }
                else if following.incomplete { Text("Часть тайтлов не удалось проверить. Потяните вниз, чтобы повторить.").foregroundStyle(.orange) }
                if !list.isEmpty {
                    Button("Отметить все просмотренными") { following.acknowledge(api.owner,Set(list.map(\.id))) }.disabled(privacy)
                } else if !following.checking {
                    ContentUnavailableView("Новых глав пока нет",systemImage:"bell",description:Text("Нажмите колокольчик в карточке тайтла, чтобы следить за выходом глав."))
                }
                ForEach(list) { entry in
                    Button { selected = entry.book } label: {
                        BookLine(book:entry.book,detail:"Новых глав · \(entry.count)   Последняя · \(entry.latestNumber ?? "—")")
                    }.swipeActions {
                        Button("Просмотрено",systemImage:"checkmark") { following.acknowledge(api.owner,[entry.id]) }.tint(Accent.color(accent)).disabled(privacy)
                    }
                }
            }.oledSurface().navigationTitle("Обновления").toolbar { AccentButton("Готово") { dismiss() } }
            .task { await following.check(manual:true) }
            .refreshable { await following.check(manual:true) }
            .sheet(item:$selected) { Contents(book:$0) }
        }
    }
}
