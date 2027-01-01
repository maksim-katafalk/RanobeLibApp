import SwiftUI
import BackgroundTasks
import UserNotifications
import ActivityKit

struct Diagnostics:View {
    @EnvironmentObject private var api:Service
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var queue = DownloadQueue.shared
    @ObservedObject private var shelf = Shelf.shared
    @ObservedObject private var sync = SyncStore.shared
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("downloads.wifi") private var wifiOnly = false
    @AppStorage("downloads.foreground") private var foregroundOnly = false
    @State private var transferCount = 0
    @State private var alerts = "Проверка…"
    @State private var tasks = Set<String>()
    @State private var ping = "Нет замера"
    @State private var drive = "Нет замера"
    @State private var checking = false
    @State private var copied = false
    @State private var action = ""
    @State private var refreshID = 0

    private var key:String { SyncStore.key(api.owner) }
    private var client:String? {
        let d = UserDefaults.standard
        guard d.bool(forKey:key+"enabled"), !d.bool(forKey:key+"folder"),
              let id = GoogleClient.validated(d.string(forKey:key+"client")),
              GoogleAccess.shared.connected(SyncStore.account(api.owner,id)) else { return nil }
        return id
    }
    private var network:String {
        guard let online = api.online else { return "Определяется" }
        return online ? (shelf.wireless ? "Wi-Fi" : "Другая сеть") : "Нет сети"
    }
    private var background:String {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: return "Разрешено"
        case .restricted: return "Ограничено"
        default: return "Выключено"
        }
    }
    private var disk:String {
        let free = try? URL.applicationSupportDirectory.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
        guard let bytes = free?.volumeAvailableCapacityForImportantUsage else { return "Нет данных" }
        return ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
    }
    private var system:[(String,String)] {
        [("iOS",UIDevice.current.systemVersion),("Свободно",disk),
         ("Энергосбережение",ProcessInfo.processInfo.isLowPowerModeEnabled ? "Вкл." : "Выкл."),
         ("Уведомления",alerts),("Live Activities",ActivityAuthorizationInfo().areActivitiesEnabled ? "Разрешены" : "Выключены"),
         ("Обновление в фоне",background),
         ("Проверка глав",tasks.contains(LifeCycle.refreshID) ? "В плане iOS" : "Вне плана"),
         ("Статистика",tasks.contains(LifeCycle.statsID) ? "В плане iOS" : "Вне плана")]
    }
    private var connection:[(String,String)] {
        [("Сеть",network),("API RanobeLib",ping),("Google Drive",client == nil ? "Не подключён" : drive)]
    }
    private var downloads:[(String,String)] {
        let files = shelf.items.filter { $0.owner == api.owner }
        let batches = queue.batches.filter { $0.owner == api.owner }
        let waiting = batches.reduce(0) { $0 + $1.pending.count }
        let failures = batches.reduce(0) { $0 + $1.failed.count } + files.filter { !$0.failures.isEmpty }.count
        let progress = files.filter { !$0.complete }
        return [("Режим",foregroundOnly ? "На экране" : "С фоном"),
                ("Только Wi-Fi",wifiOnly ? "Да" : "Нет"),
                ("В фоновой очереди iOS",String(transferCount)),
                ("Ожидают подготовки",String(waiting)),
                ("Неполных глав",String(progress.count)),
                ("Глав с ошибкой",String(failures)),
                ("Осталось страниц",String(progress.reduce(0) { $0 + max(0,$1.leaves.count - $1.done.count) }))]
    }
    private func sampleTransfers() async {
        let ids = Set(shelf.items.filter { $0.owner == api.owner }.map(\.id))
        var count = 0
        for session in Transfer.shared.backgrounds {
            for task in await session.allTasks {
                if let (id,_) = Transfer.decode(task),ids.contains(id),task.state == .running || task.state == .suspended { count += 1 }
            }
        }
        if !Task.isCancelled { transferCount = count }
    }
    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: alerts = "Разрешены"
        case .provisional,.ephemeral: alerts = "Частично"
        case .denied: alerts = "Выключены"
        default: alerts = "Не запрошены"
        }
        let requests = await BGTaskScheduler.shared.pendingTaskRequests()
        tasks = Set(requests.map(\.identifier))
    }
    private func probe(_ google:Bool) async {
        guard !checking,!privacy else { return }
        let owner = api.owner, revision = api.network.revision
        checking = true
        defer { checking = false }
        let start = ProcessInfo.processInfo.systemUptime
        let result:String
        do {
            if google {
                guard let client,!sync.busy else { return }
                let token = try await GoogleAccess.shared.access(client,account:SyncStore.account(owner,client))
                guard !privacy, api.owner == owner else { return }
                let files = try await DriveFiles(token).list("RanobeLib-\(owner)-")
                result = files.isEmpty ? "Доступ есть, файлов нет" : "Чтение доступно"
            } else {
                let books = try await api.feed(0)
                let ms = Int((ProcessInfo.processInfo.systemUptime - start)*1000)
                result = books.isEmpty ? "Пустой ответ" : "Ответ за \(ms) мс"
            }
        } catch {
            result = api.online == false ? "Нет сети" : "Ошибка запроса"
            EventLog.shared.write(google ? .sync : .network,"Ошибка проверки доступа",error:error)
        }
        guard !privacy,owner == api.owner,revision == api.network.revision else { return }
        if google { drive = result } else { ping = result }
    }
    private func rows(_ values:[(String,String)]) -> some View {
        ForEach(values.indices,id:\.self) { i in LabeledContent(values[i].0,value:values[i].1) }
    }
    private func copy() {
        let values = system + connection + downloads
        let lines = [EventLog.version] + values.map { $0.0 + " — " + $0.1 }
        UIPasteboard.general.setItems([["public.utf8-plain-text":lines.joined(separator:"\n")]],
            options:[.localOnly:true,.expirationDate:Date(timeIntervalSinceNow:600)])
        copied = true
    }
    var body:some View {
        AppList {
            Section {
                rows(connection)
                if checking { ProgressView("Проверка…") }
                AccentButton("Проверить RanobeLib") { Task { await probe(false) } }
                AccentButton("Проверить доступ к Google Drive") { Task { await probe(true) } }
                    .disabled(client == nil || sync.busy)
                AccentButton("Перепроверить сеть и обновить данные") { api.retryConnection() }
            } header: { Text("Подключение") } footer: {
                Text("Проверка Drive запрашивает только список файлов приложения. Копии остаются без изменений.")
            }.disabled(checking || privacy)
            Section("Сеть и файлы") {
                NavigationLink { ServerPanel(debug:true) } label: { AccentRow("Серверы и отклик",systemImage:"network") }
                NavigationLink { OfflineInspector() } label: { AccentRow("Офлайн-данные",systemImage:"internaldrive") }
            }.disabled(privacy)
            Section("Система") {
                rows(system)
                AccentButton("Обновить сведения") { refreshID += 1 }
            }
            if !privacy {
                Section {
                    rows(downloads)
                    AccentButton("Продолжить очередь") {
                        queue.wake(api)
                        shelf.schedule()
                        action = "Очередь проверена с учётом настроек сети и загрузок."
                    }.disabled(api.online != true || (wifiOnly && !shelf.wireless))
                    if !action.isEmpty { Text(action).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Загрузки") } footer: { Text("В очереди iOS каждая задача соответствует одной странице. Повторить главы с ошибкой можно в разделе «Загрузки».") }
                Section {
                    AccentButton(copied ? "Сводка скопирована" : "Скопировать сводку",systemImage:"doc.on.doc") { copy() }
                } footer: { Text("Только версия, системные параметры, результаты проверок и счётчики очереди. Без данных аккаунта, названий и ключей доступа.") }
            }
        }.oledSurface().navigationTitle("Диагностика").navigationBarTitleDisplayMode(.inline)
        .task(id:phase) { if phase == .active { await refresh() } }
        .task(id:phase == .active && !privacy) {
            guard phase == .active, !privacy else { return }
            while !Task.isCancelled {
                await sampleTransfers()
                do { try await Task.sleep(for:.seconds(4)) } catch { return }
            }
        }
        .onChange(of:refreshID) { _,_ in Task { await refresh() } }
        .onChange(of:api.network.revision) { _,_ in ping = "Нет замера"; drive = "Нет замера" }
        .onChange(of:api.owner) { _,_ in drive = "Нет замера" }
        .task(id:copied) { if copied { try? await Task.sleep(for:.seconds(2)); copied = false } }
    }
}
