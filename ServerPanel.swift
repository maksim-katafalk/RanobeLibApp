import SwiftUI
import ImageIO

private struct Sample:Sendable {
    let url:URL
    let time:Int?
    let message:String
    var thumbnail:URL? = nil
    static let apiURL = URL(string:"https://api.cdnlibs.org/api/media/top-views?time=month")!
    private static let http:URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.timeoutIntervalForResource = 10
        return URLSession(configuration:c,delegate:RedirectGuard(),delegateQueue:nil)
    }()
    private static func check(_ url:URL,group:Pool) async -> Sample {
        let start = ProcessInfo.processInfo.systemUptime
        var request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:8)
        request.allHTTPHeaderFields = ["Referer":"https://ranobelib.me/","Origin":"https://ranobelib.me",
            "Site-Id":"3","Accept":group == .api ? "application/json" : "image/*"]
        func failure(_ text:String) -> Sample { Sample(url:url,time:nil,message:text) }
        do {
            try Task.checkCancellation()
            guard !Privacy.isOn else { return failure("Отменено") }
            let (data,response) = try await http.data(for:request)
            let ms = max(1,Int((ProcessInfo.processInfo.systemUptime-start)*1000))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { return failure("HTTP \(status)") }
            guard group.valid(data) else { return failure("Неверный ответ") }
            var thumbnail:URL?
            if group == .api {
                guard let json = try JSONSerialization.jsonObject(with:data) as? Object,
                      let payload = json["data"] as? Object, let items = payload["items"] as? [String:[Object]],
                      let media = items.values.flatMap({$0}).compactMap({$0["media"] as? Object}).first else {
                    return failure("Нет подборки")
                }
                if let info = media["cover"] as? Object, let value = info["thumbnail"] as? String { thumbnail = URL(string:value) }
            }
            return Sample(url:url,time:ms,message:"\(ms) мс",thumbnail:thumbnail)
        } catch { return failure((error as? URLError)?.code == .timedOut ? "Таймаут" : "Нет ответа") }
    }
    static func test(_ url:URL,_ group:Pool) async -> [Sample] {
        await withTaskGroup(of:Sample.self) { jobs in
            for host in group.hosts {
                guard let target = group.replacing(url,by:host) else { continue }
                jobs.addTask { await check(target,group:group) }
            }
            var values = [Sample]()
            for await result in jobs { values.append(result) }
            return values.sorted { ($0.time ?? Int.max) < ($1.time ?? Int.max) }
        }
    }
}

struct ServerPanel:View {
    @EnvironmentObject private var api:Service
    @AppStorage("network.apiHost") private var manual = ""
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("privateReading") private var privacy = false
    @State private var results = [Pool:[Sample]]()
    @State private var measuring = false
    @State private var key = 0
    @State private var current = ""
    var debug = false
    private var color:Color { Accent.color(accent) }
    private func update() { current = Routes.shared.ordered(Sample.apiURL).first?.host ?? "—" }
    private func measure() async {
        guard measuring,api.online == true,!privacy else { return }
        let epoch = Routes.shared.epoch
        let owner = api.owner
        defer { if !Task.isCancelled { measuring = false; update() } }
        let page = debug && (!DownloadPolicy.wifiOnly || Shelf.shared.wireless) ? Shelf.shared.items.first(where:{$0.owner == owner})?.leaves.first?.url : nil
        for pool in Pool.allCases {
            var url:URL?
            switch pool {
            case .api:url = Sample.apiURL
            case .covers:url = results[.api]?.compactMap(\.thumbnail).first ?? CachedLibrary.covers(api).first
            case .pages:url = page
            }
            guard !Task.isCancelled,!privacy,epoch == Routes.shared.epoch,owner == api.owner else { return }
            guard let url else { continue }
            let values = await Sample.test(url,pool)
            guard !Task.isCancelled,!privacy,epoch == Routes.shared.epoch,owner == api.owner else { return }
            results[pool] = values
            if (pool != .api || manual.isEmpty), let best = values.first,best.time != nil {
                Routes.shared.report(best.url,success:true,prefer:true,epoch:epoch)
            }
            if !debug { break }
        }
    }
    private func option(_ host:String,_ name:String) -> some View {
        Button {
            guard host != manual else { return }
            manual = host
            Routes.shared.reset()
            update()
            api.retryConnection()
        } label: {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text(name).actionForeground()
                    if !host.isEmpty { Text(host).actionForeground().opacity(0.82).font(.caption) }
                }
                Spacer()
                if let sample = results[.api]?.first(where:{$0.url.host == host}) {
                    Text(sample.message).font(.caption.monospacedDigit()).actionForeground()
                }
                if manual == host { Image(systemName:"checkmark").bold().foregroundStyle(color) }
            }.frame(minHeight:38).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(manual == host ? .isSelected : [])
    }
    var body:some View {
        AppList {
            Section {
                option("","Авто")
                option(Pool.api.hosts[0],"Основной")
                option(Pool.api.hosts[1],"Запасной")
            } header: { Text("Сервер API") } footer: {
                Text(manual.isEmpty ? "Сначала используем основной сервер. При сбое попробуем другой. После проверки выберем самый быстрый доступный на 10 минут." : "Для публичных данных будет использоваться только выбранный сервер. Для переключения при сбоях выберите «Авто».")
            }.disabled(measuring)
            Section {
                AccentValue("Выбран",value:current).font(.subheadline)
                if measuring { ProgressView("Проверяем ответы…") }
                else {
                    AccentButton(debug ? "Проверить все серверы" : "Проверить скорость") {
                        results.removeAll()
                        measuring = true
                        key += 1
                    }.disabled(api.online != true || privacy)
                }
                if privacy { Text("В приватном режиме проверка отключена.").font(.footnote) }
                else if api.online == false { Text(ConnectionNotice.offline).font(.footnote) }
                else if let values = results[.api],values.allSatisfy({$0.time == nil}) {
                    Text("Оба сервера недоступны. Повторите проверку позже.").font(.footnote)
                }
            } footer: {
                Text("Замеряем время загрузки «Топа месяца» и проверяем ответ. Вход и закладки работают только через основной сервер. После входа оглавление и главы сначала запрашиваются там же. На запасном доступны только публичные данные.")
            }
            if debug {
                ForEach([Pool.covers,Pool.pages],id:\.self) { pool in
                    Section {
                        if let values = results[pool],!values.isEmpty {
                            ForEach(values,id:\.url) { item in
                                AccentValue(item.url.host ?? "",value:item.message).font(.subheadline.monospacedDigit())
                            }
                        } else { Text("Нет замера").foregroundStyle(.secondary) }
                    } header: { Text(pool.rawValue) } footer: {
                        Text(pool == .covers ? "Проверяем одну обложку на трёх серверах." : "Для теста загружаем одну и ту же страницу скачанной главы с каждого сервера. Нужна хотя бы одна загрузка. Расходуется трафик.")
                    }
                }
            }
        }.oledSurface().tint(color).navigationTitle("Серверы RanobeLib").navigationBarTitleDisplayMode(.inline)
        .onAppear { update() }
        .onChange(of:"\(api.network.revision).\(api.owner).\(privacy)") { _,_ in
            measuring = false; results.removeAll(); key += 1; update()
        }
        .task(id:key) { await measure() }
    }
}

struct OfflineInspector:View {
    @EnvironmentObject private var api:Service
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("downloads.wifi") private var wifi = false
    @State private var stats = (0,0,0)
    @State private var status = ""
    @State private var busy = false
    @State private var operation = 0
    @State private var revision = 0
    private func run() async {
        guard !privacy else { return }
        busy = true
        defer { if !Task.isCancelled { busy = false; operation = 0 } }
        let urls = CachedLibrary.covers(api)
        if operation == 1 && api.online == true && (!wifi || Shelf.shared.wireless) {
            await CoverCache.shared.warm(urls,maxRequests:urls.count,wifi:wifi)
            guard !Task.isCancelled else { return }
            status = "Загрузка обложек завершена."
        } else if operation == 2 {
            let chapters = Shelf.shared.items.filter{$0.owner == api.owner && $0.complete}
            let result = await Self.checkFiles(chapters)
            guard !Task.isCancelled else { return }
            status = "Проверено страниц \(result.0). Повреждены или отсутствуют \(result.1)."
        }
        let value = await CoverCache.shared.inventory(urls)
        if !Task.isCancelled { stats = value }
    }
    nonisolated static func checkFiles(_ chapters:[SavedChapter]) async -> (Int,Int) {
        var count = 0, broken = 0
        for chapter in chapters {
            for i in chapter.leaves.indices {
                guard !Task.isCancelled,!Privacy.isOn else { return (count,broken) }
                count += 1
                let url = SavedChapter.file(chapter.id,i)
                if chapter.leaves[i].prose != nil {
                    if SavedChapter.readText(url) == nil { broken += 1 }
                    continue
                }
                guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
                      CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete
                else { broken += 1; continue }
            }
        }
        return (count,broken)
    }
    var body:some View {
        AppList {
            Section {
                AccentValue("Обложки профиля",value:"\(stats.0) из \(stats.1)")
                AccentValue("Кеш на устройстве",value:ByteCountFormatter.string(fromByteCount:Int64(stats.2),countStyle:.file))
                AccentButton("Дозагрузить обложки") { operation = 1; revision += 1 }
                    .disabled(api.online != true || stats.0 == stats.1 || (wifi && !Shelf.shared.wireless))
                AccentButton("Обновить сведения") { revision += 1 }
            } footer: { Text("Учитываются уникальные обложки из истории, загрузок, отслеживаемых и сохранённой библиотеки. Учитывается настройка «Только Wi-Fi».") }
            Section {
                AccentButton("Проверить скачанные главы") { operation = 2; revision += 1 }
            } footer: { Text("Проверяем наличие и формат страниц завершённых глав. Файлы останутся без изменений.") }
            if busy { ProgressView("Проверка…") }
            else if !status.isEmpty { Text(status).font(.footnote) }
        }.disabled(busy || privacy)
        .oledSurface().navigationTitle("Офлайн-данные").navigationBarTitleDisplayMode(.inline)
        .onChange(of:"\(api.owner).\(privacy).\(api.network.revision)") { _,_ in
            status = ""; stats = (0,0,0); busy = false; operation = 0; revision += 1
        }
        .task(id:revision) { await run() }
    }
}
