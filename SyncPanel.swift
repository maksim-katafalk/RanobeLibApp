import SwiftUI
import UniformTypeIdentifiers

struct SyncPanel:View {
    let owner:Int
    @EnvironmentObject private var api:Service
    @ObservedObject private var store = SyncStore.shared
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage private var enabled:Bool
    @AppStorage private var folder:Bool
    @AppStorage private var linked:String
    @AppStorage private var label:String
    @AppStorage private var last:Double
    @AppStorage private var statsLast:Double
    @AppStorage("manualOnly") private var manualOnly = false
    @AppStorage("google.client.override") private var customClient = ""
    @State private var draft = ""
    @State private var showSetup = false
    @State private var pendingClient:String?
    @State private var setupError = false
    @State private var confirmDisconnect = false
    @State private var choosing = false
    @State private var candidate:String?
    @State private var notice:String?
    private var bundle:String { Bundle.main.bundleIdentifier ?? "" }
    private var currentClient:String? { GoogleClient.choose(linked:connected ? linked : "",custom:customClient) }
    private var connected:Bool {
        folder ? !label.isEmpty : !linked.isEmpty && GoogleAccess.shared.connected(SyncStore.account(owner,linked))
    }
    private var availableVersions:[String] {
        store.displayedOwner == owner ? store.versions : []
    }
    private func startLogin() {
        guard api.owner == owner,!privacy,enabled,!folder else { return }
        if let client = currentClient { store.connect(api,client) }
        else { openSetup() }
    }
    private func openSetup() {
        draft = GoogleClient.validated(customClient) ?? GoogleClient.validated(linked) ?? ""
        setupError = false
        showSetup = true
    }
    init(owner:Int) {
        self.owner = owner
        let key = SyncStore.key(owner)
        _enabled = AppStorage(wrappedValue:false,key+"enabled")
        _folder = AppStorage(wrappedValue:false,key+"folder")
        _linked = AppStorage(wrappedValue:"",key+"client")
        _label = AppStorage(wrappedValue:"",key+"label")
        _statsLast = AppStorage(wrappedValue:0.0,key+"statsLast")
        _last = AppStorage(wrappedValue:0.0,key+"last")
    }
    private func pick(_ url:URL) throws {
        guard api.owner == owner,!privacy,url.startAccessingSecurityScopedResource() else { throw Problem("Папка недоступна.") }
        defer { url.stopAccessingSecurityScopedResource() }
        let bookmark = try url.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
        store.resetTarget(owner)
        UserDefaults.standard.set(bookmark,forKey:SyncStore.key(owner)+"bookmark")
        label = url.lastPathComponent
        store.run(api)
    }
    @ViewBuilder private var connection:some View {
        if folder {
            Button { choosing = true } label: {
                HStack {
                    AccentRow(label.isEmpty ? "Выбрать папку" : label,systemImage:"folder")
                    Spacer()
                    Image(systemName:"chevron.right").font(.footnote.weight(.semibold)).actionForeground()
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if connected {
            Menu {
                Button("Повторить вход",systemImage:"person.crop.circle.badge.checkmark") { startLogin() }
                Button("Отключить Google",systemImage:"rectangle.portrait.and.arrow.right",role:.destructive) { confirmDisconnect = true }
            } label: {
                HStack {
                    AccentRow("Google подключён",systemImage:"checkmark.circle.fill")
                    Spacer()
                    Image(systemName:"ellipsis.circle").foregroundStyle(Accent.color(accent))
                }.contentShape(Rectangle())
            }
        } else {
            Button(action:startLogin) {
                HStack {
                    Text("Войти через Google").actionForeground()
                    Spacer()
                }.contentShape(Rectangle())
            }
        }
    }
    private var setup:some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField("Client ID",text:$draft,axis:.vertical).appInput("ranobelib.input.client")
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                        .onChange(of:draft) { _,_ in setupError = false }
                    if setupError {
                        Text("Введите полный Client ID для iOS.").font(.footnote).foregroundStyle(.red)
                    }
                    AccentButton("Сохранить и войти") {
                        guard let client = GoogleClient.validated(draft) else { setupError = true; return }
                        customClient = client
                        pendingClient = client
                        showSetup = false
                    }
                } header: {
                    Text("Первое подключение")
                } footer: {
                    Text("Для этой сборки нужно один раз настроить вход. После сохранения достаточно нажать «Войти через Google».")
                }
                Section {
                    AccentValue("Bundle ID",value:bundle).font(.footnote).textSelection(.enabled)
                    AccentButton("Скопировать Bundle ID") { UIPasteboard.general.string = bundle }
                    Link("Создать клиент Google",destination:URL(string:"https://console.cloud.google.com/auth/overview/personal")!)
                    Link("Включить Google Drive API",destination:URL(string:"https://console.cloud.google.com/apis/library/drive.googleapis.com")!)
                } header: {
                    Text("Дополнительно")
                } footer: {
                    Text("Создайте клиент iOS с указанным Bundle ID и включите Drive API в том же проекте. Скопируйте Client ID в поле выше. Доступ ограничен папкой приложения.")
                }
            }.oledSurface().navigationTitle("Подключение Google").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.cancellationAction) { AccentButton("Закрыть") { showSetup = false } } }
        }
    }
    private func disconnect() {
        do {
            try GoogleAccess.shared.disconnect(SyncStore.account(owner,linked))
            linked = ""
            enabled = false
            store.resetTarget(owner)
        } catch { notice = error.localizedDescription }
    }
    private func title(_ name:String) -> String {
        let value = String(name.dropFirst("RanobeLib-\(owner)-".count).dropLast(5))
        if value.hasPrefix("before-"),let stamp = Double(value.dropFirst(7)) {
            return "До отката · " + Date(timeIntervalSince1970:stamp/1000).formatted(date:.abbreviated,time:.shortened)
        }
        let f = DateFormatter()
        f.calendar = Calendar(identifier:.gregorian)
        f.dateFormat = "yyyyMMdd"
        return f.date(from:value)?.formatted(date:.long,time:.omitted) ?? value
    }
    private var saved:some View {
        AppList {
            if !availableVersions.isEmpty {
                Section {
                    ForEach(availableVersions,id:\.self) { name in
                        Button { candidate = name } label: {
                            HStack {
                                AccentRow(title(name),systemImage:"clock.arrow.circlepath")
                                Spacer()
                                Image(systemName:"arrow.uturn.backward").actionForeground()
                            }.contentShape(Rectangle())
                        }.disabled(store.busy || privacy || api.owner != owner)
                    }
                } footer: {
                    if store.busy { ProgressView("Обмен данными…") }
                    else if store.displayedOwner == owner && !store.status.isEmpty && !store.status.contains("синхронизированы") { Text(store.status) }
                    else { Text("Выберите дату, чтобы восстановить копию. Сначала приложение сохранит текущие данные.") }
                }
            }
        }
        .overlay {
            if availableVersions.isEmpty {
                ContentUnavailableView("Нет сохранённых версий",systemImage:"clock.arrow.circlepath",
                    description:Text("Первая копия появится после успешной синхронизации."))
            }
        }.oledSurface().navigationTitle("Сохранённые версии").navigationBarTitleDisplayMode(.inline)
        .alert("Восстановить версию?",isPresented:Binding(get:{candidate != nil},set:{if !$0 {candidate = nil}}),presenting:candidate) { name in
            Button("Отмена",role:.cancel) {}
            Button("Восстановить",role:.destructive) { store.run(api,restore:name,automatic:false) }
        } message: { name in
            Text("\(title(name))\nТекущие данные сохранятся отдельной копией. Настройки, история и статистика заменятся на подключённых устройствах. Неотправленные позиции сбросятся. Закладки на сайте сохранятся.")
        }
    }
    var body:some View {
        AppForm {
            Section {
                Toggle("Синхронизация",isOn:$enabled)
                if enabled {
                    Picker("Где хранить",selection:$folder) {
                        Text("Google Drive").tag(false)
                        Text("Папка").tag(true)
                    }.actionForeground()
                    connection
                }
            } footer: {
                if privacy { Text("Синхронизация приостановлена в приватном режиме.") }
                else if !enabled {
                    Text("Сохраняйте настройки, историю и статистику чтения между устройствами.")
                } else if folder {
                    Text("Выберите одну личную папку, например в iCloud Drive, на всех устройствах. Копии содержат историю чтения.")
                } else {
                    Text("Войдите на всех устройствах в один аккаунт Google и используйте один профиль RanobeLib. Общими станут история, статистика и настройки, включая фон, отступы, жесты, панели и счётчик читалки.")
                }
            }.disabled(store.busy || privacy)
            Section {
                Toggle("Автосинхронизация прогресса",isOn:Binding(get:{!manualOnly},set:{manualOnly = !$0}))
            } header: { Text("RanobeLib") } footer: {
                Text("После паузы обновляет позицию на сайте только для тайтлов с закладкой. Чтобы добавить тайтл, нажмите на значок закладки в карточке и выберите папку. Google Drive работает отдельно.")
            }.disabled(privacy)
            if enabled && !privacy {
                if !folder && connected {
                    Section {
                        AccentValue("Статистика чтения",value:"Раз в 24 часа")
                        if statsLast > 0 { AccentValue("Последний обмен",value:Date(timeIntervalSince1970:statsLast).formatted(date:.abbreviated,time:.shortened)) }
                    } header: { Text("Google Drive") } footer: {
                        Text("История и настройки обновляются чаще. Если iOS отложит фоновый обмен статистикой, он пройдёт при следующем открытии. Кнопка ниже отправляет всё сразу.")
                    }
                }
                Section {
                    NavigationLink { saved } label: {
                        HStack {
                            Text("Сохранённые версии").foregroundStyle(Accent.color(accent))
                            Spacer()
                            Text(String(availableVersions.count)).foregroundStyle(Accent.color(accent)).monospacedDigit()
                        }
                    }.disabled(store.busy)
                } footer: {
                    Text("Копия создаётся при первом полном обмене за день. Из неё можно восстановить историю, настройки и статистику. Для переноса всех параметров читалки обновите приложение на обоих устройствах.")
                }
                if connected || (store.displayedOwner == owner && (store.busy || !store.status.isEmpty)) {
                    Section {
                        if connected {
                            AccentButton("Синхронизировать сейчас") { store.run(api,automatic:false) }.disabled(store.busy)
                            if last > 0 { AccentValue("Последний обмен",value:Date(timeIntervalSince1970:last).formatted(date:.abbreviated,time:.shortened)) }
                        }
                        if store.displayedOwner == owner && !store.status.isEmpty {
                            HStack {
                                if store.busy { ProgressView() }
                                Text(store.status).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }.oledSurface().tint(Accent.color(accent)).navigationTitle("Синхронизация").navigationBarTitleDisplayMode(.inline)
        .toggleStyle(AccentSwitchStyle())
        .onChange(of:folder) { _,_ in store.resetTarget(owner); LifeCycle.planStats(); store.run(api) }
        .onChange(of:enabled) { _,on in LifeCycle.planStats(); if on { store.run(api) } else { store.stop() } }
        .onAppear { if enabled && connected { store.run(api) } }
        .sheet(isPresented:$showSetup,onDismiss:{
            if let client = pendingClient {
                pendingClient = nil
                if api.owner == owner && enabled && !folder && !privacy {
                    store.connect(api,client)
                }
            }
        }) { setup }
        .confirmationDialog("Отключить Google?",isPresented:$confirmDisconnect,titleVisibility:.visible) {
            Button("Отключить",role:.destructive) { disconnect() }
            Button("Отмена",role:.cancel) {}
        } message: { Text("Настройки и история останутся на этом устройстве.") }
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.folder]) { result in
            do { try pick(result.get()) } catch { notice = "Не удалось открыть папку. Выберите другую." }
        }
        .alert("Синхронизация",isPresented:Binding(get:{notice != nil},set:{if !$0 {notice = nil}})) {
            Button("Закрыть",role:.cancel) {}
        } message: { Text(notice ?? "") }
    }
}
