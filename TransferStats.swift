import SwiftUI
import UniformTypeIdentifiers

private struct ReadingFile:FileDocument {
    static let readableContentTypes:[UTType] = [.json]
    let archive:ReadingArchive
    init(_ archive:ReadingArchive) { self.archive = archive }
    init(configuration:ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw ReadingArchive.Invalid.invalid }
        archive = try JSONDecoder().decode(ReadingArchive.self,from:data)
    }
    func fileWrapper(configuration:WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:try JSONEncoder().encode(archive))
    }
}
struct TransferStats:View {
    let owner:Int
    @Binding var log:ActivityData
    @EnvironmentObject private var api:Service
    @State private var document:ReadingFile?
    @State private var exporting = false
    @State private var importing = false
    @State private var incoming:ReadingArchive?
    @State private var confirm = false
    @State private var notice = ""
    private var origin:String {
        let defaults = UserDefaults.standard
        let key = "stats.installation.uuid"
        if let id = defaults.string(forKey:key) { return id }
        let id = UUID().uuidString
        defaults.set(id,forKey:key)
        return id
    }
    private func read(_ url:URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let input = try FileHandle(forReadingFrom:url)
            defer { try? input.close() }
            let limit = 16*1024*1024
            guard try input.seekToEnd() <= UInt64(limit) else { throw ReadingArchive.Invalid.invalid }
            try input.seek(toOffset:0)
            let data = try input.read(upToCount:limit) ?? Data()
            let file = try JSONDecoder().decode(ReadingArchive.self,from:data)
            guard file.owner == owner else { notice = "Файл создан в другом профиле. Откройте тот же аккаунт на обоих устройствах."; return }
            guard !file.data.days.isEmpty,!Privacy.isOn else { return }
            incoming = file; confirm = true
        } catch { notice = "Не удалось открыть статистику. Выберите JSON из RanobeLib до 16 МБ." }
    }
    var body:some View {
        AppList {
            Section {
                Button {
                    guard api.owner == owner,!Privacy.isOn else { return }
                    document = ReadingFile(ReadingArchive(owner:owner,data:log,origin:origin))
                    exporting = true
                } label: { AccentRow("Сохранить в файл",systemImage:"square.and.arrow.up") }.disabled(log.days.isEmpty)
                Button { importing = true } label: { AccentRow("Объединить из файла",systemImage:"square.and.arrow.down") }
                if !notice.isEmpty { Text(notice).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("Экспорт сохраняет только статистику чтения в JSON. В файле есть ID профиля, тайтлов и страниц, даты и время чтения. Передайте его через AirDrop или «Файлы» и объедините данные в том же профиле. Повторный импорт не удвоит время.")
            }.buttonStyle(.borderless).disabled(Privacy.isOn || api.owner != owner)
            Section("Синхронизация") {
                Text("Google Drive автоматически объединяет статистику между устройствами и синхронизирует историю и настройки. Для этого в настройках включите синхронизацию с Google Drive.").font(.subheadline)
            }
        }.oledSurface().navigationTitle("Перенос статистики").navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented:$exporting,document:document,contentType:.json,defaultFilename:"RanobeLib-Stats") { result in
            if case .failure = result { notice = "Не удалось сохранить файл." }
            document = nil
        }
        .fileImporter(isPresented:$importing,allowedContentTypes:[.json]) { result in
            if case .success(let url) = result { read(url) }
        }
        .confirmationDialog("Объединить статистику за \(incoming?.data.days.count ?? 0) дн.? Повторный импорт не удвоит время.",isPresented:$confirm,titleVisibility:.visible) {
            Button("Объединить") {
                guard let file = incoming,owner == api.owner else { return }
                do {
                    log = try ReadingMeter.importFile(file,owner:owner,origin:origin)
                    notice = "Статистика объединена."
                } catch { notice = "Не удалось проверить файл или сохранить статистику." }
                incoming = nil
            }
            Button("Отмена",role:.cancel) { incoming = nil }
        }
    }
}
