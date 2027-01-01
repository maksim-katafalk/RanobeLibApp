import SwiftUI
import Network

enum Accent {
    static let standard = 3
    static let colors = LivePalette.colors
    static let names = ["Белый","Мятный","Голубой","Синий","Розовый","Фиолетовый","Зелёный","Жёлтый"]
    static func fill(_ i:Int) -> Color { colors.indices.contains(i) ? colors[i] : colors[standard] }
    private static let foreground = colors.indices.map(makeColor)
    static func color(_ index:Int) -> Color {
        foreground[foreground.indices.contains(index) ? index : standard]
    }
    static func ink(_ index:Int) -> Color {
        let base = UIColor(fill(index))
        return Color(uiColor:UIColor { traits in
            var r:CGFloat = 0, g:CGFloat = 0, b:CGFloat = 0, a:CGFloat = 0
            guard base.resolvedColor(with:traits).getRed(&r,green:&g,blue:&b,alpha:&a) else { return .black }
            func linear(_ v:CGFloat) -> Double {
                let x = Double(v)
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055,2.4)
            }
            let y = 0.2126*linear(r) + 0.7152*linear(g) + 0.0722*linear(b)
            return y > 0.179 ? .black : .white
        })
    }
    private static func makeColor(_ i:Int) -> Color {
        // Preserve the actual swatches and adapt foreground contrast to the surface.
        if i == 0 { return Color(uiColor:.label) }
        let base = UIColor(colors[i])
        return Color(uiColor:UIColor { traits in
            let original = base.resolvedColor(with:traits)
            guard traits.userInterfaceStyle == .light else { return original }
            var h:CGFloat = 0, s:CGFloat = 0, b:CGFloat = 0, a:CGFloat = 0
            guard original.getHue(&h,saturation:&s,brightness:&b,alpha:&a) else { return original }
            let brightness:[CGFloat] = [1,0.46,0.58,0.71,0.79,0.72,0.47,0.53]
            return UIColor(hue:h,saturation:max(0.85,s),brightness:min(b,brightness[i]),alpha:a)
        })
    }
}

@main struct RanobeLibApp:App {
    @UIApplicationDelegateAdaptor(LifeCycle.self) private var lifecycle
    @StateObject private var service = Service.main
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("theme") private var theme = 0
    @AppStorage("debug.oled") private var oled = false
    private var scheme:ColorScheme? {
        if oled { return .dark }
        switch theme { case 1:return .light; case 2:return .dark; default:return nil }
    }
    var body:some Scene {
        WindowGroup {
            Home().environmentObject(service)
                .environment(\.appOLED,oled)
                .preferredColorScheme(scheme).tint(Accent.color(accent))
                .background { KeyboardBridge().frame(width:0,height:0) }
        }
    }
}

struct Home:View {
    @EnvironmentObject var api:Service
    @Environment(\.scenePhase) var phase
    @AppStorage("privateReading") var incognito = false
    @AppStorage("hideIsland") private var hideIsland = false
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("manualOnly") private var manualOnly = false
    @ObservedObject private var shortcuts = QuickRouter.shared
    @State private var stackID = [0,0,0,0,0]
    private func handleShortcut() {
        guard phase == .active, let action = shortcuts.pending else { return }
        shortcuts.pending = nil
        let target:Int
        switch action {
        case .downloads: showDownloads = true; return
        case .search: target = 4
        case .library: target = 1
        case .history: target = 2
        }
        showDownloads = false
        stackID[target] += 1
        tabRoute.select(target,repeatedSearchResets:false)
    }
    @State private var started = false
    @State private var tabRoute = SearchTabRoute()
    private var selection:Int { tabRoute.selection }
    private var tabSelection:Binding<Int> {
        Binding(get:{tabRoute.selection},set:{tabRoute.select($0)})
    }
    @State private var stopJob:UUID?
    @State private var showDownloads = false
    @State private var lastChecked = Date.distantPast
    func resumePending() {
        DownloadQueue.shared.wake(api)
        guard Privacy.autoSync, OfflineSync.shared.entries.contains(where:{$0.owner == api.owner}) else { return }
        if api.user != nil { Task { await OfflineSync.shared.drain(api) } }
        else if !api.restoring { api.requestProfile() }
    }
    func refresh() {
        guard api.online == true else { LifeCycle.plan(); return }
        resumePending()
        SyncStore.shared.run(api)
        LifeCycle.plan()
        guard Date().timeIntervalSince(lastChecked) > 900 else { return }
        lastChecked = Date()
        Task { await Following.shared.check() }
    }
    private func openLink(_ url:URL) {
        guard url.scheme == "ranobelibapp" else { return }
        if url.host == "downloads" { showDownloads = true; return }
        guard url.host == "stop",let id = UUID(uuidString:url.lastPathComponent) else { return }
        let owner = api.owner
        let batches = DownloadQueue.shared.batches
        if batches.contains(where:{ batch in batch.id == id && batch.owner == owner }) { stopJob = id }
    }
    private var tabs:some View {
        TabView(selection:tabSelection) {
            Tab("Лента",systemImage:"rectangle.stack.fill",value:0) { NavigationStack { Discover() } }
            Tab("Библиотека",systemImage:"books.vertical",value:1) { NavigationStack { LibraryView() }.id(stackID[1]) }
            Tab("История",systemImage:"clock",value:2) { NavigationStack { HistoryView() }.id(stackID[2]) }
            Tab("Настройки",systemImage:"gearshape",value:3) { NavigationStack { SettingsView() } }
            Tab("Поиск",systemImage:"magnifyingglass",value:4,role:.search) { CatalogSearch(resetID:tabRoute.resetID).id(stackID[4]) }
        }
        .tint(Accent.color(accent))
        .background { WindowAccent(index:accent,tab:selection).frame(width:0,height:0) }
        .background { PosterWarmup() }
    }
    private var activeTabs:some View {
        tabs.onAppear {
            guard !started else { return }
            started = true
            EventLog.shared.write(.app,"Запуск приложения")
            api.watchNetwork()
        }
        .onChange(of:shortcuts.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:api.online) { old,now in
            if now == true {
                if old == nil { refresh() } else { resumePending() }
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(180)) } catch { return }
                if phase == .active { SyncStore.shared.run(api) }
            }
        }
        .onChange(of:selection) { old,_ in
            if [1,2,3].contains(old) { SyncStore.shared.run(api) }
        }
        .onChange(of:phase) { _,state in
            if state == .active {
                handleShortcut()
                api.unlockIfNeeded()
                api.checkOnReturn()
                refresh()
            }
            if state == .background { SwipeTrace.shared.finish(); Shelf.shared.schedule(); LifeCycle.plan() }
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) { _ in
            IslandController.shared.foreground()
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.willEnterForegroundNotification)) { _ in api.checkOnReturn() }
    }
    private var syncedTabs:some View {
        activeTabs.onChange(of:api.user) { _,_ in DownloadQueue.shared.wake(api) }
        .onChange(of:api.owner) { _,_ in
            LifeCycle.planStats()
            SyncStore.shared.stop()
            SyncStore.shared.run(api)
        }
        .onChange(of:hideIsland) { _,_ in
            IslandController.shared.show(nil)
            IslandController.shared.foreground()
        }
        .onChange(of:accent) { _,_ in IslandController.shared.iconChanged() }
        .onChange(of:manualOnly) { _,manual in
            if manual { OfflineSync.shared.forget(api.owner) } else { resumePending() }
        }
        .onChange(of:incognito) { _,on in
            if on { ChapterTest.cancel(); SwipeTrace.shared.clear() }
            if on { SyncStore.shared.stop() } else { SyncStore.shared.run(api) }
            DownloadQueue.shared.wake(api)
            LifeCycle.plan()
            Task { await PageBytes.shared.releaseMemory() }
        }
    }
    var body:some View {
        syncedTabs.tint(Accent.color(accent)).onOpenURL(perform:openLink)
        .sheet(isPresented:$showDownloads) {
            NavigationStack { OfflineView().toolbar { ToolbarItem(placement:.cancellationAction) { AccentButton("Закрыть") { showDownloads = false } } } }
        }
        .alert("Остановить загрузку? Готовые главы останутся на устройстве.",
             isPresented:Binding(get:{stopJob != nil},set:{if !$0 {stopJob = nil}}),presenting:stopJob) { id in
            Button("Отмена",role:.cancel) {}
            Button("Остановить",role:.destructive) { DownloadQueue.shared.cancel(id,api:api) }
        }
        .alert("RanobeLib",isPresented:Binding(get:{api.issue != nil},set:{if !$0 {api.issue = nil}})) {
            Button("Закрыть") { api.issue = nil }
        } message: { Text(api.issue ?? "") }
    }
}

struct SignIn:View {
    var card = false
    @EnvironmentObject var api:Service
    @State private var flow:Login?
    var body:some View {
        Button {
            if api.hasLogin { api.retryConnection() }
            else { flow = Login() }
        } label: {
            let title = AccentRow(api.hasLogin ? "Повторить подключение" : "Войти через LibSocial",systemImage:"person.crop.circle")
            if card {
                VStack(alignment:.leading,spacing:9) {
                    if api.busy || api.restoring { ProgressView("Обновляем профиль…") } else { title.font(.headline).foregroundStyle(.tint) }
                    if !api.hasLogin { Text("Войдите, чтобы синхронизировать библиотеку и прогресс с сайтом.")
                        .font(.subheadline).foregroundStyle(.secondary) }
                }.multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
                .padding().appCard(18)
                .contentShape(Rectangle())
            } else { title }
        }.disabled(api.busy || api.restoring)
        .sheet(item:$flow) { pending in
            NavigationStack {
                LoginPage(flow:pending) { result in
                    guard flow?.id == pending.id else { return }
                    flow = nil
                    api.perform {
                        let code = try result.get()
                        try await api.exchange(["grant_type":"authorization_code","redirect_uri":Login.redirect,"code":code,"code_verifier":pending.secret])
                        try await api.restore()
                    }
                }
                .id(pending.id).oledSurface()
                .navigationTitle("LibSocial").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        ToolbarItem(placement:.topBarLeading) {
                            Button { flow = Login() } label: {
                                Label("Начать вход заново",systemImage:"arrow.clockwise")
                            }
                        }
                    }
                    ToolbarItem(placement:.topBarTrailing) { AccentButton("Закрыть") { flow = nil } }
                }
            }
        }
    }
}

struct Poster:View {
    let book:Book
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Color.primary.opacity(0.06).aspectRatio(0.7,contentMode:.fit)
                .overlay { BookCover(url:book.cover) }.clipShape(RoundedRectangle(cornerRadius:12,style:.continuous))
                .overlay(RoundedRectangle(cornerRadius:12,style:.continuous).strokeBorder(.primary.opacity(0.09),lineWidth:0.7))
            Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(2,reservesSpace:true)
                .multilineTextAlignment(.leading).foregroundStyle(Color.primary)
        }.contentShape(Rectangle())
    }
}
struct BookLine:View {
    @AppStorage("accent") private var accent = Accent.standard
    let book:Book
    var detail:String = ""
    var body:some View {
        HStack(spacing:13) {
            BookCover(url:book.cover).frame(width:50,height:71).clipShape(RoundedRectangle(cornerRadius:8))
            VStack(alignment:.leading,spacing:6) {
                Text(book.title).font(.headline).lineLimit(2).foregroundStyle(Color.primary)
                if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer()
            Image(systemName:"chevron.right").font(.caption).foregroundStyle(Accent.color(accent))
        }.contentShape(Rectangle()).multilineTextAlignment(.leading)
    }
}

extension Service {
    func catalog(_ q:[String:String]) async throws -> [Book] {
        let response = try await request("/manga",query:q.merging(["site_id[]":"3"]){a,_ in a},auth:false)
        return (response["data"] as? [Object] ?? []).compactMap{ Book(["media":$0]) }
    }
    func randomCatalog() async throws -> [Book] {
        let reply = try await request("/manga",query:RandomCatalog.query,auth:false)
        guard let rows = reply["data"] as? [Object] else { throw Problem("Не удалось получить случайные тайтлы.") }
        var seen = Set<String>()
        return rows.filter(RandomCatalog.canRead).compactMap{Book(["media":$0])}.filter{seen.insert($0.id).inserted}
    }
    func feed(_ source:Int) async throws -> [Book] {
        if source == 0 {
            let response = try await request("/media/top-views",query:["time":"month"],auth:false)
            let groups = (response["data"] as? Object)?["items"] as? [String:[Object]] ?? [:]
            var seen = Set<String>()
            return ["3","2","1"].flatMap{groups[$0] ?? []}.compactMap(Book.init).filter{seen.insert($0.id).inserted}
        }
        if source == 2 {
            let response = try await request("/latest-updates",query:["page":"1"],auth:false)
            return (response["data"] as? [Object] ?? []).compactMap{ Book(["media":$0]) }
        }
        return try await catalog(["page":"1","sort_by":source == 1 ? "created_at" : "views","sort_type":"desc"])
    }
}

struct Discover:View {
    @AppStorage("accent") private var accent = Accent.standard
    @Environment(\.appOLED) private var oled
    @EnvironmentObject var api:Service
    @AppStorage("privateReading") var incognito = false
    @State private var selected:Book?
    @State private var randomRequest:UUID?
    @State private var randomPool:[Book] = []
    @State private var randomHistory:[String] = []
    @State private var randomError:String?
    @State private var shelves:[Int:[Book]] = {
        guard let data = UserDefaults.standard.data(forKey:"home.public.v1") else { return [:] }
        return (try? JSONDecoder().decode([Int:[Book]].self,from:data)) ?? [:]
    }()
    @State private var completed = Set<Int>()
    @State private var failed = [Int:String]()
    @State private var attempted = -1
    @State private var checking = false
    private func pickRandom(_ ticket:UUID) async {
        let revision = api.network.revision
        defer { if randomRequest == ticket { randomRequest = nil } }
        do {
            if api.online == false { throw URLError(.notConnectedToInternet) }
            let recent = Set(randomHistory)
            var candidates = randomPool.filter{!recent.contains($0.id)}
            if candidates.isEmpty {
                let fresh = try await api.randomCatalog()
                candidates = fresh.filter{!recent.contains($0.id)}
            }
            try Task.checkCancellation()
            guard randomRequest == ticket,revision == api.network.revision,selected == nil else { return }
            guard let book = candidates.randomElement() else { throw Problem("Не нашлось нового случайного тайтла. Попробуйте ещё раз.") }
            randomPool = candidates.filter{$0.id != book.id}
            randomHistory = RandomCatalog.remember(book.id,in:randomHistory)
            selected = book
        } catch {
            guard !Task.isCancelled,randomRequest == ticket,revision == api.network.revision,selected == nil else { return }
            randomError = api.explain(error)
        }
    }
    private var randomButton:some View {
        Button {
            guard randomRequest == nil,selected == nil else { return }
            randomError = nil
            randomRequest = UUID()
        } label: {
            ZStack {
                Image(systemName:"dice.fill").font(.system(size:20,weight:.medium))
                    .actionForeground().opacity(randomRequest == nil ? 1 : 0)
                if randomRequest != nil { ProgressView().controlSize(.small) }
            }.frame(width:44,height:44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(randomRequest != nil || selected != nil)
        .accessibilityLabel("Случайный тайтл")
        .accessibilityHint("Открывает случайную мангу, манхву или маньхуа из каталога")
        .accessibilityValue(randomRequest == nil ? "" : "Загрузка")
    }
    private var feedHeading:some View {
        HStack(spacing:12) {
            Text("Лента").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if checking && api.online == true && !shelves.isEmpty {
                ProgressView().controlSize(.small).accessibilityLabel("Обновляем подборки")
            }
            Spacer(minLength:0)
            if #available(iOS 26.0,*), !oled {
                randomButton.glassEffect(.regular.interactive(),in:Circle())
            } else {
                randomButton.appPanel(.thinMaterial,in:Circle())
            }
        }
        .padding(.horizontal,16)
    }
    private var notice:String? {
        if api.online == false { return ConnectionNotice.offline }
        guard attempted == api.network.revision else { return nil }
        return failed.keys.sorted().first.flatMap { failed[$0] } ?? (api.hasLogin && api.user == nil ? api.connectionError : nil)
    }
    private func retryAll() {
        checking = true
        api.retryConnection()
    }
    private func reloadShelf(_ i:Int,ticket:Int) async {
        guard api.network.accepts(ticket) else { return }
        do {
            let row = try await api.feed(i)
            guard !Task.isCancelled, api.network.accepts(ticket) else { return }
            guard !row.isEmpty else { throw Problem("Не удалось обновить подборки RanobeLib.") }
            completed.insert(i)
            shelves[i] = row
            failed[i] = nil
            if !incognito, let data = try? JSONEncoder().encode(shelves) {
                UserDefaults.standard.set(data,forKey:"home.public.v1")
            }
        } catch {
            if !Task.isCancelled && api.network.accepts(ticket) { failed[i] = api.explain(error) }
        }
    }
    private func reloadHome() async {
        let ticket = api.network.revision
        attempted = ticket
        failed.removeAll()
        completed.removeAll()
        guard api.network.accepts(ticket) else { checking = false; return }
        checking = true
        async let top:Void = reloadShelf(0,ticket:ticket)
        async let latest:Void = reloadShelf(1,ticket:ticket)
        async let updates:Void = reloadShelf(2,ticket:ticket)
        async let popular:Void = reloadShelf(3,ticket:ticket)
        _ = await (top,latest,updates,popular)
        if ticket == api.network.revision && !Task.isCancelled { checking = false }
    }
    private var warningCard:some View {
        VStack(alignment:.leading,spacing:10) {
            Label(notice ?? "",systemImage:api.online == false ? "wifi.slash" : "exclamationmark.triangle")
                .font(.headline)
            if !shelves.isEmpty { Text("Показаны последние доступные подборки.").font(.subheadline).foregroundStyle(.secondary) }
            HStack {
                Button(action:retryAll) { Label("Повторить",systemImage:"arrow.clockwise") }.buttonStyle(.bordered)
                if checking && api.online == true { ProgressView().controlSize(.small) }
                NavigationLink { OfflineView().toolbar(.visible,for:.navigationBar) } label: { AccentRow("Загрузки",systemImage:"arrow.down.circle") }
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding()
         .appCard(18).padding(.horizontal)
    }
    @StateObject private var news = BulletinStore()
    let headings = ["Топ месяца","Новинки","Свежие главы","Популярное"]
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:25) {
                feedHeading.padding(.top,20)
                if notice != nil { warningCard }

                if api.user == nil && !api.hasLogin && notice == nil && api.online == true {
                    SignIn(card:true).buttonStyle(.plain).padding(.horizontal)
                }
                if incognito { Label("Приватное чтение",systemImage:"eye.slash.fill").foregroundStyle(.secondary).padding(.horizontal) }
                if let featured = shelves[0] ?? shelves[3],!featured.isEmpty {
                    FeatureRail(books:Array(featured.prefix(5)),selected:$selected)
                }
                Group {
                    NavigationLink { BulletinList(store:news).toolbar(.visible,for:.navigationBar) } label: {
                        HStack(spacing:12) {
                            Image(systemName:"newspaper").font(.title2).foregroundStyle(Accent.color(accent))
                            VStack(alignment:.leading,spacing:3) {
                                Text("Новости сайта").font(.caption.weight(.semibold)).foregroundStyle(Accent.color(accent))
                                Text(news.entries.first?.title ?? "Все новости").font(.subheadline.weight(.medium)).lineLimit(2)
                            }
                            Spacer(minLength:0)
                            Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }.padding(13).appCard(16)
                    }.buttonStyle(.plain).padding(.horizontal)
                }
                ForEach(headings.indices,id:\.self) { i in
                    VStack(spacing:0) {
                      if shelves[i] != nil || (api.online == true && failed[i] == nil && checking) {
                       VStack(alignment:.leading,spacing:12) {
                        Text(headings[i]).font(.title2.bold()).foregroundStyle(Accent.color(accent)).padding(.horizontal).accessibilityAddTraits(.isHeader)
                        if let row = shelves[i] {
                            if !row.isEmpty {
                                ScrollView(.horizontal) {
                                    LazyHStack(alignment:.top,spacing:12) {
                                        ForEach(row) { book in
                                            Button { selected = book } label: { Poster(book:book).frame(width:128) }.buttonStyle(.plain)
                                        }
                                    }.scrollTargetLayout()
                                }.contentMargins(.horizontal,16,for:.scrollContent).scrollTargetBehavior(.viewAligned).scrollIndicators(.hidden)
                            }
                        } else { ProgressView().frame(maxWidth:.infinity,minHeight:140) }
                       }
                      }
                    }
                }
            }.padding(.vertical,14)
        }.oledSurface(plain:true).navigationTitle("Лента")
        .toolbar(.hidden,for:.navigationBar)
        .task(id:randomRequest) { if let ticket = randomRequest { await pickRandom(ticket) } }
        .onDisappear { randomRequest = nil }
        .onChange(of:api.network.revision) { _,_ in randomRequest = nil; randomPool = [] }
        .alert("Случайный тайтл",isPresented:Binding(get:{randomError != nil},set:{if !$0 {randomError = nil}})) {
            Button("Повторить попытку") { randomError = nil; randomRequest = UUID() }
            Button("Закрыть",role:.cancel) {}
        } message: { Text(randomError ?? "") }
        .task(id:api.network.revision) { await news.refresh(api) }
        .task(id:api.network.revision) {
            let ticket = api.network.revision
            do { try await Task.sleep(for:.seconds(7)) } catch { return }
            guard ticket == api.network.revision,api.online != false,checking || api.online == nil else { return }
            attempted = ticket
            checking = false
            for i in headings.indices where !completed.contains(i) { failed[i] = "RanobeLib не ответил вовремя" }
        }
        .refreshable { retryAll() }
        .task(id:api.network.revision) { await reloadHome() }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) { _ in
            if !failed.isEmpty && !checking && api.online == true { retryAll() }
        }
        .onChange(of:api.owner) { _,_ in selected = nil; randomRequest = nil; randomPool = []; randomHistory = []; randomError = nil }
        .sheet(item:$selected) { Contents(book:$0) }
    }
}
