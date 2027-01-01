import SwiftUI
import UserNotifications

struct VersionFooter:View {
    @State private var count = 0
    @State private var last = Date.distantPast
    @State private var show = false
    var body:some View {
        Text(EventLog.version)
            .frame(maxWidth:.infinity,minHeight:44)
            .contentShape(Rectangle())
            .onTapGesture {
                let now = Date()
                count = now.timeIntervalSince(last) < 1 ? count + 1 : 1
                last = now
                if count >= 7 { count = 0; show = true }
            }
            .accessibilityAction(named:Text("Открыть отладку")) { show = true }
            .sheet(isPresented:$show) {
                NavigationStack {
                    DebugPanel()
                        .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Готово") { show = false } } }
                }
            }
    }
}

enum ChapterTest {
    static let id = "debug.chapter.test"
    static let intervals = [30,60,120,240]
    static func cancel() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers:[id])
    }
    static func schedule(_ delay:Int) async throws {
        guard intervals.contains(delay), !Privacy.isOn else { throw CancellationError() }
        let content = UNMutableNotificationContent()
        content.title = "Новая глава · Тест"
        content.body = "Вышла новая глава тестового тайтла. Уведомления RanobeLib работают."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval:TimeInterval(delay),repeats:false)
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:id,content:content,trigger:trigger))
        if Privacy.isOn { cancel(); throw CancellationError() }
    }
}

private struct DebugPanel:View {
    @Environment(\.scenePhase) private var phase
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("hideIsland") private var hidden = false
    @AppStorage("debug.oled") private var oled = false
    @AppStorage("debug.oledKeyboardMode") private var keyboardMode = 0
    @AppStorage("debug.keyboard") private var darkKeyboard = false
    @AppStorage("debug.scrollTiming") private var scrollTiming = false
    @AppStorage("debug.readerTiming") private var readerTiming = false
    @State private var delay = 30
    @State private var due:Date?
    @State private var busy = false
    @State private var keyboardTest = ""
    @State private var issue:String?
    @State private var denied = false
    @ObservedObject private var controller = IslandController.shared
    private func check() async {
        let list = await UNUserNotificationCenter.current().pendingNotificationRequests()
        if !busy { due = (list.first(where:{$0.identifier == ChapterTest.id})?.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() }
    }
    private func schedule() {
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            guard await Notices.enable() else { denied = true; return }
            do {
                try await ChapterTest.schedule(delay)
                due = Date().addingTimeInterval(TimeInterval(delay))
                EventLog.shared.write(.alerts,"Тест новой главы запланирован, секунд",code:delay)
            } catch {
                if !privacy { issue = "Не удалось запланировать уведомление." }
                EventLog.shared.write(.alerts,"Ошибка теста новой главы",error:error)
            }
        }
    }
    var body:some View {
        AppForm {
            Section {
                Toggle("OLED-интерфейс",isOn:$oled)
                Toggle("OLED-клавиатура",isOn:Binding(
                    get:{ OLEDLayout.enabled(mode:keyboardMode,oled:oled) },
                    set:{ keyboardMode = $0 ? 1 : 2 }))
                Toggle("Тёмная системная клавиатура",isOn:Binding(get:{oled || darkKeyboard},set:{darkKeyboard = $0})).disabled(oled)
                TextField("Проверить клавиатуру",text:$keyboardTest).appInput("ranobelib.input.test")
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
            } header: { Text("Оформление") } footer: {
                Text("OLED включает чёрный фон во всём приложении. Для клавиатуры доступны русская и английская раскладки. Нажмите iOS для системной клавиатуры, эмодзи и диктовки. Вход в аккаунт использует системную клавиатуру.")
            }
            Section {
                Toggle("Время открытия главы",isOn:$readerTiming)
            } footer: { Text("Показывает время до первой видимой страницы и источник данных в читалке. Замеры не сохраняются.") }
            Section {
                Toggle("Замер прокрутки",isOn:$scrollTiming).disabled(privacy)
            } footer: {
                Text("После свайпа в журнале «Читалка» появятся число пауз длиннее 33 мс, самый долгий интервал между кадрами и время ожидания изображений, если оно было. В приватном режиме замер отключён.")
            }
            SwipeTraceSection(canStart:true)
            Section {
                AccentSegments("Задержка",selection:$delay,items:ChapterTest.intervals.map{ ("\($0) с",$0) })
                AccentButton(due == nil ? "Запланировать уведомление" : "Перенести уведомление",systemImage:"bell.badge") { schedule() }
                if let due {
                    HStack { Text("До отправки"); Spacer(); Text(due,style:.timer).monospacedDigit().multilineTextAlignment(.trailing) }
                        .task(id:due) {
                            try? await Task.sleep(for:.seconds(max(0,due.timeIntervalSinceNow)))
                            if !Task.isCancelled && self.due == due { self.due = nil }
                        }
                    Button("Отменить тест",role:.destructive) { ChapterTest.cancel(); self.due = nil }
                }
                if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("Новая глава") } footer: {
                Text(privacy ? "Тесты недоступны в приватном режиме." : "iOS отправит одно тестовое уведомление. Можно свернуть приложение. Подписки и история не изменятся.")
            }.disabled(privacy || busy)
            Section {
                Label(controller.status,systemImage:controller.problem ? "exclamationmark.triangle" : "info.circle").font(.subheadline)
                Button {
                    if controller.testing { controller.stopTest() } else { controller.beginTest() }
                } label: {
                    AccentRow(controller.testing ? "Завершить проверку" : "Проверить на 30 секунд",systemImage:controller.testing ? "stop.circle" : "play.circle")
                }.disabled(hidden || privacy || controller.activeJob)
            } header: { Text("Dynamic Island и Live Activities") } footer: {
                Text(hidden ? "Включите показ загрузок в настройках уведомлений RanobeLib." : controller.activeJob ? "Дождитесь окончания загрузки." : "После запуска сверните приложение или заблокируйте экран, чтобы увидеть индикатор.")
            }
            Section {
                NavigationLink { Diagnostics() } label: { AccentRow("Диагностика",systemImage:"stethoscope") }
                NavigationLink { LogView() } label: { AccentRow("Журнал событий",systemImage:"doc.text.magnifyingglass") }
                AccentButton("Настройки iOS",systemImage:"gear") { UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) }
            }
        }
        .toggleStyle(AccentSwitchStyle()).oledSurface().navigationTitle("Отладка").navigationBarTitleDisplayMode(.inline)
        .task(id:phase) { if phase == .active { controller.inspect(); await check() } }
        .alert("Уведомления выключены в iOS",isPresented:$denied) {
            Button("Настройки") { UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) }
            Button("Закрыть",role:.cancel) {}
        }
    }
}
