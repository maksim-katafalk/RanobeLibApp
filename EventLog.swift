import Foundation

// Only fixed messages and numeric diagnostics can enter the file. URL, response
// and userInfo from an Error may contain credentials, so never serialize them.
enum LogArea:String, Codable,CaseIterable {
    case news = "Новости", app = "Приложение", network = "Сеть", account = "Аккаунт", sync = "Синхронизация"
    case reader = "Читалка", download = "Загрузки", island = "Dynamic Island", alerts = "Уведомления"
}
struct LogLine:Codable,Identifiable {
    let id:UUID
    let time:Date
    let area:LogArea
    let text:String
    let failed:Bool
}
struct LogBuffer {
    static let limit = 350
    private(set) var rows:[LogLine] = []
    init(_ data:Data? = nil,now:Date = Date()) {
        if let data, let decoded = try? JSONDecoder().decode([LogLine].self,from:data) {
            rows = Array(decoded.filter{now.timeIntervalSince($0.time) < 7*86400}.suffix(Self.limit))
        }
    }
    mutating func add(_ area:LogArea,_ label:StaticString,failed:Bool = false,code:Int? = nil,
                      error:Error? = nil,duration:Int? = nil,now:Date = Date()) {
        var text = String(describing:label)
        if let code { text += " · \(code)" }
        if let duration { text += " · \(duration) мс" }
        if let error {
            let item = error as NSError
            if error is CancellationError || (item.domain == NSURLErrorDomain && item.code == NSURLErrorCancelled) { return }
            let domain = [NSURLErrorDomain,NSCocoaErrorDomain,NSPOSIXErrorDomain,NSOSStatusErrorDomain,"WKErrorDomain"].contains(item.domain) ? item.domain : "код"
            text += " · \(domain) \(item.code)"
        }
        let isError = failed || error != nil
        if let last = rows.last,last.text == text,last.area == area,last.failed == isError,
           (0..<3).contains(now.timeIntervalSince(last.time)) { return }
        rows.removeAll{now.timeIntervalSince($0.time) >= 7*86400}
        rows.append(LogLine(id:UUID(),time:now,area:area,text:text,failed:isError))
        if rows.count > Self.limit { rows.removeFirst(rows.count-Self.limit) }
    }
    static func report(_ rows:[LogLine],header:String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        return ([header,""] + rows.map { line in
            "\(formatter.string(from:line.time))  \(line.failed ? "ERROR" : "INFO")  [\(line.area.rawValue)]  \(line.text)"
        }).joined(separator:"\n")
    }
}
#if LOG_TESTS
@main enum LogTests {
    static func main() throws {
        var log = LogBuffer()
        let url = URL(string:"https://example.org/private?token=forbidden")!
        log.add(.network,"Запрос",error:URLError(.cancelled))
        precondition(log.rows.isEmpty)
        log.add(.network,"Запрос",error:NSError(domain:"forbidden",code:456,userInfo:[NSLocalizedDescriptionKey:"forbidden",NSURLErrorFailingURLErrorKey:url]))
        let text = LogBuffer.report(log.rows,header:"Test")
        precondition(!text.contains("forbidden") && text.contains("456") && text.contains("ERROR"))
        log.add(.news,"Обсуждение",code:200,duration:430)
        precondition(log.rows.last?.text == "Обсуждение · 200 · 430 мс")
        for n in 0...400 { log.add(.reader,"Событие",code:n) }
        let data = try JSONEncoder().encode(log.rows)
        precondition(LogBuffer(data).rows.count == LogBuffer.limit)
        precondition(LogBuffer(data,now:Date().addingTimeInterval(8*86400)).rows.isEmpty)
        print("Log privacy and retention checks passed")
    }
}
#else
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

@MainActor final class EventLog:ObservableObject {
    static let shared = EventLog()
    private let file = URL.cachesDirectory.appendingPathComponent("ranobelib-events-v1.json")
    @Published private(set) var buffer:LogBuffer
    private let disk = DispatchQueue(label:"RanobeLib.EventLog",qos:.utility)
    private init() { buffer = LogBuffer(try? Data(contentsOf:URL.cachesDirectory.appendingPathComponent("ranobelib-events-v1.json"))) }
    func write(_ area:LogArea,_ label:StaticString,failed:Bool = false,code:Int? = nil,error:Error? = nil,duration:Int? = nil) {
        guard !Privacy.isOn,!UserDefaults.standard.bool(forKey:"log.disabled") else { return }
        var copy = buffer
        copy.add(area,label,failed:failed,code:code,error:error,duration:duration)
        guard copy.rows.last?.id != buffer.rows.last?.id else { return }
        buffer = copy
        let rows = copy.rows, url = file
        disk.async {
            guard let data = try? JSONEncoder().encode(rows) else { return }
            try? data.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        }
    }
    func clear() {
        SwipeTrace.shared.clear()
        buffer = LogBuffer()
        let url = file
        disk.async { try? FileManager.default.removeItem(at:url) }
    }
    static var version:String {
        let info = Bundle.main.infoDictionary
        return "RanobeLib \(info?["CFBundleShortVersionString"] as? String ?? "—") (\(info?["CFBundleVersion"] as? String ?? "—"))"
    }
}

private struct DiagnosticFile:Transferable {
    let data:Data
    static var transferRepresentation:some TransferRepresentation {
        DataRepresentation(exportedContentType:.plainText) { (file:DiagnosticFile) in file.data }
            .suggestedFileName("RanobeLib-Log.txt")
    }
}

struct LogView:View {
    @ObservedObject private var log = EventLog.shared
    @AppStorage("log.disabled") private var disabled = false
    @AppStorage("privateReading") private var privacy = false
    @State private var errors = false
    @State private var area:LogArea?
    @State private var clear = false
    @State private var copied = false
    var body:some View {
        let cutoff = Date().addingTimeInterval(-7*86400)
        let rows = log.buffer.rows.filter{$0.time >= cutoff && (!errors || $0.failed) && (area == nil || area == $0.area)}
        let summary = "\(EventLog.version) · iOS \(UIDevice.current.systemVersion)"
        let settings = UserDefaults.standard
        let mode = settings.integer(forKey:"reader.mode")
        let flags = "Режим \(mode) · OCR \(settings.bool(forKey:"hideCredits")) · предзагрузка \(!settings.bool(forKey:"reader.noPrefetch")) · акцент \(settings.integer(forKey:"accent"))"
        let output = LogBuffer.report(rows,header:summary + "\n" + flags)
        AppList {
            Section {
                Toggle("Вести журнал",isOn:Binding(get:{!disabled},set:{enabled in
                    disabled = !enabled
                    if !enabled { SwipeTrace.shared.clear() }
                })).disabled(privacy)
                if !privacy {
                    AccentSegments("События",selection:$errors,items:[("Все",false),("Ошибки",true)])
                    Picker("Раздел",selection:$area) {
                        Text("Все разделы").tag(nil as LogArea?)
                        ForEach(LogArea.allCases,id:\.self) { item in Text(item.rawValue).tag(Optional(item)) }
                    }.foregroundStyle(.tint)
                }
            } footer: {
                Text(privacy ? "В приватном режиме журнал скрыт и запись приостановлена." : "На устройстве хранятся до 350 событий за последние 7 дней. В отчёт попадут только выбранные события, версия приложения и iOS. Адреса, токены и названия тайтлов не записываются.")
            }
            if !privacy {
                SwipeTraceSection(canStart:false)
                Section {
                    ShareLink(item:DiagnosticFile(data:Data(output.utf8)),preview:SharePreview("RanobeLib-Log.txt",image:Image(systemName:"doc.text"))) {
                        AccentRow("Поделиться файлом",systemImage:"square.and.arrow.up")
                    }.disabled(rows.isEmpty)
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:output]],options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(300)])
                        copied = true
                    } label: { AccentRow(copied ? "Скопировано" : "Скопировать текст",systemImage:copied ? "checkmark" : "doc.on.doc") }
                    .disabled(rows.isEmpty)
                    .task(id:copied) { if copied { try? await Task.sleep(for:.seconds(2)); copied = false } }
                } footer: { Text(summary) }
                Section("События · \(rows.count)") {
                    if rows.isEmpty { Text("Нет событий для этого фильтра").foregroundStyle(.secondary) }
                    ForEach(Array(rows.reversed())) { line in
                        VStack(alignment:.leading,spacing:4) {
                            HStack {
                                Label(line.area.rawValue,systemImage:line.failed ? "exclamationmark.triangle.fill" : "info.circle")
                                    .foregroundStyle(line.failed ? Color.red : Color.secondary)
                                Spacer()
                                Text(line.time,format:.dateTime.day().month().hour().minute().second()).monospacedDigit().foregroundStyle(.secondary)
                            }.font(.caption)
                            Text(line.text).font(.subheadline).textSelection(.enabled)
                        }.padding(.vertical,2)
                    }
                }
            }
        }.toggleStyle(AccentSwitchStyle()).oledSurface().navigationTitle("Журнал событий").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !log.buffer.rows.isEmpty {
                Button("Очистить",systemImage:"trash",role:.destructive) { clear = true }.tint(.red)
            }
        }
        .alert("Очистить весь журнал?",isPresented:$clear) {
            Button("Отмена",role:.cancel) {}
            Button("Очистить",role:.destructive) { log.clear() }
        }
    }
}
#endif
