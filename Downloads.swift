import SwiftUI

struct DownloadBatch:Codable,Identifiable {
    let id:UUID
    let owner:Int
    let book:Book
    let baseline:Mark?
    var pending:[Edition]
    var failed:[Edition] = []
    var message:String?
    var preparationError:String?
    mutating func finishPreparation(_ edition:Edition,error:String?) {
        if let error {
            failed.append(edition)
            preparationError = error
        }
        message = failed.isEmpty ? nil : (preparationError ?? message)
    }
    static func currentEdition(_ catalogue:[Edition],local:Int?,remote:Int?) -> Edition? {
        catalogue.first{$0.id == local} ?? catalogue.first{$0.id == remote}
    }
    static func clearing(owner:Int,in jobs:[DownloadBatch],save:([DownloadBatch]) throws -> Void) throws -> [DownloadBatch] {
        let remaining = jobs.filter{$0.owner != owner}
        try save(remaining)
        return remaining
    }
    static func cancelling(_ id:UUID,in jobs:[DownloadBatch],save:([DownloadBatch]) throws -> Void) throws -> [DownloadBatch] {
        let remaining = jobs.filter { $0.id != id }
        try save(remaining)
        return remaining
    }
    var expected:Set<Int>?
    var ids:Set<Int> { expected ?? Set((pending + failed).map(\.id)) }
    func missing(_ items:[SavedChapter]) -> Set<Int> {
        let stored = items.lazy.filter { $0.owner == owner && $0.book.id == book.id && !$0.leaves.isEmpty }.map { $0.edition.id }
        return ids.subtracting(stored).subtracting(pending.map(\.id)).subtracting(failed.map(\.id))
    }
    // Rebuild pending work by stable edition ID. Never substitute another team.
    mutating func requeue(_ items:[SavedChapter],from catalogue:[Edition]) -> Set<Int> {
        let lost = missing(items)
        let found = catalogue.filter { lost.contains($0.id) }
        let unavailable = lost.subtracting(found.map(\.id))
        expected = ids.subtracting(unavailable)
        pending += failed + found
        failed = []
        preparationError = nil
        message = nil
        return unavailable
    }
    func progress(_ items:[SavedChapter]) -> BatchProgress {
        var pages:[Int:(Int,Int,Int)] = [:]
        for c in items where c.owner == owner && c.book.id == book.id {
            pages[c.edition.id] = (c.done.count,c.leaves.count,c.failures.count)
        }
        return BatchProgress(ids:ids,pending:pending.count,errors:failed.count,pages:pages)
    }
}

@MainActor final class DownloadQueue:ObservableObject {
    static let shared = DownloadQueue()
    private var index = LocalIndex<DownloadBatch>(SavedChapter.root.appendingPathComponent("queue.json"))
    private var recovering = Set<UUID>()
    @Published private(set) var batches:[DownloadBatch] = []
    private var running = false
    private var lease:UIBackgroundTaskIdentifier = .invalid
    private var expired = false
    private func endLease() {
        let id = lease
        lease = .invalid
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
    private weak var service:Service?
    init() {
        do {
            let loaded = try index.load()
            batches = loaded.rows
            if loaded.repaired { EventLog.shared.write(.download,"Восстановлена очередь загрузок, групп",code:batches.count) }
        } catch { EventLog.shared.write(.download,"Очередь недоступна. Запись приостановлена",error:error) }
    }
    @discardableResult private func persist() -> Bool {
        do { try index.save(batches); return true }
        catch { EventLog.shared.write(.download,"Ошибка записи очереди",error:error); return false }
    }
    func waiting(_ owner:Int,_ slug:String) -> Set<Int> {
        Set(batches.filter{$0.owner == owner && $0.book.id == slug}.flatMap{$0.ids})
    }
    func enqueue(_ api:Service,_ book:Book,_ choices:[Edition],_ mark:Mark?) {
        guard !Privacy.isOn else { return }
        let owner = api.owner
        var occupied = waiting(owner,book.id)
        occupied.formUnion(Shelf.shared.items.filter{$0.owner == owner}.map{$0.edition.id})
        let fresh = choices.filter{occupied.insert($0.id).inserted}
        guard !fresh.isEmpty else { return }
        let before = batches
        if let i = batches.firstIndex(where:{$0.owner == owner && $0.book.id == book.id && $0.failed.isEmpty}) {
            let ids = batches[i].ids.union(fresh.map(\.id))
            batches[i].expected = ids
            batches[i].pending += fresh
        } else {
            batches.append(DownloadBatch(id:UUID(),owner:owner,book:book,baseline:mark,pending:fresh,expected:Set(fresh.map(\.id))))
        }
        guard persist() else {
            batches = before
            api.issue = "Не удалось записать очередь. Проверьте свободное место."
            return
        }
        EventLog.shared.write(.download,"Добавлено глав",code:fresh.count)
        wake(api)
    }
    func retry(_ id:UUID,_ api:Service) async {
        guard !Privacy.isOn,Shelf.shared.restored,
              let job = batches.first(where:{$0.id == id && $0.owner == api.owner}),
              recovering.insert(id).inserted else { return }
        defer { recovering.remove(id) }
        EventLog.shared.write(.download,"Повтор загрузки")
        var catalogue:[Edition] = []
        if !job.missing(Shelf.shared.items).isEmpty {
            do {
                let response = try await api.request("/manga/\(job.book.id)/chapters",auth:api.user != nil,wifiOnly:DownloadPolicy.wifiOnly)
                guard let rows = Edition.unpack(response["data"]) else { throw Problem("Не удалось прочитать оглавление.") }
                catalogue = Edition.parse(rows)
                guard !catalogue.isEmpty else { throw Problem("Оглавление пусто. Повторите позже.") }
            } catch {
                if api.owner == job.owner,!Privacy.isOn { api.issue = api.explain(error) }
                return
            }
        }
        guard !Task.isCancelled,api.owner == job.owner,!Privacy.isOn,
              let i = batches.firstIndex(where:{$0.id == id}) else { return }
        let before = batches[i]
        let unavailable = batches[i].requeue(Shelf.shared.items,from:catalogue)
        if !unavailable.isEmpty {
            api.issue = "Некоторых переводов больше нет в оглавлении. Выберите другой перевод для скачивания."
        }
        if batches[i].ids.isEmpty { batches.remove(at:i) }
        guard persist() else {
            if let j = batches.firstIndex(where:{$0.id == id}) { batches[j] = before }
            else { batches.insert(before,at:i) }
            api.issue = "Не удалось записать очередь."
            return
        }
        wake(api)
    }
    func cancel(_ id:UUID,api:Service) {
        let owner = api.owner
        guard let job = batches.first(where:{$0.id == id && $0.owner == owner}) else { return }
        do {
            let remaining = try DownloadBatch.cancelling(id,in:batches) { try index.save($0) }
            batches = remaining
        } catch {
            EventLog.shared.write(.download,"Ошибка записи очереди",error:error)
            api.issue = "Не удалось остановить загрузку. Очередь осталась без изменений."
            return
        }
        EventLog.shared.write(.download,"Группа остановлена")
        let ids = job.ids
        let unfinished = Shelf.shared.items.filter {
            $0.owner == owner && $0.book.id == job.book.id && ids.contains($0.edition.id) && !$0.complete
        }
        Shelf.shared.remove(Set(unfinished.map(\.id)),owner:owner)
    }
    func discard(_ removed:[SavedChapter],owner:Int,all:Bool,commit:() -> Bool) -> Bool {
        let original = batches
        if all {
            do {
                batches = try DownloadBatch.clearing(owner:owner,in:original) { try index.save($0) }
            } catch {
                EventLog.shared.write(.download,"Ошибка записи очереди",error:error)
                return false
            }
        } else {
            let removedIDs = Set(removed.map{$0.edition.id})
            for i in batches.indices.reversed() where batches[i].owner == owner {
                let left = batches[i].ids.subtracting(removedIDs)
                if left.isEmpty { batches.remove(at:i); continue }
                if left.count == batches[i].ids.count { continue }
                batches[i].expected = left
                batches[i].pending.removeAll{removedIDs.contains($0.id)}
                batches[i].failed.removeAll{removedIDs.contains($0.id)}
                if batches[i].progress(Shelf.shared.items).complete { batches.remove(at:i) }
            }
            if !original.isEmpty {
                guard persist() else { batches = original; return false }
            }
        }
        guard commit() else {
            batches = original
            persist()
            return false
        }
        return true
    }
    func refreshProgress() {
        let shelf = Shelf.shared
        guard shelf.restored else { return }
        let current = service?.owner ?? Service().owner
        var finished = [DownloadBatch]()
        var display:DownloadActivity.ContentState?
        for job in batches {
            let p = job.progress(shelf.items)
            if p.complete { finished.append(job) }
            else if current == job.owner && display == nil && p.active {
                display = .init(job:job.id,title:String(job.book.title.prefix(96)),percent:p.percent,done:p.done,total:p.count)
            }
        }
        if !finished.isEmpty {
            let previous = batches
            let ids = Set(finished.map(\.id))
            batches.removeAll{ids.contains($0.id)}
            if !persist() { batches = previous }
            else {
                for job in finished where job.owner == current {
                    let count = job.ids.count
                    EventLog.shared.write(.download,"Группа завершена, глав",code:count)
                    guard UserDefaults.standard.bool(forKey:"offlineAlerts"),!Privacy.isOn else { continue }
                    let message = count == 1 ? "Глава доступна офлайн" : "Все главы скачаны · \(count)"
                    Notices.send("batch."+job.id.uuidString,message,job.book.title)
                }
            }
        }
        IslandController.shared.show(Privacy.isOn ? nil : display)
    }
    func wake(_ api:Service? = nil) {
        if let api { service = api }
        let storage = Shelf.shared
        storage.schedule()
        refreshProgress()
        guard storage.restored, storage.permitted, !running,!Privacy.isOn,let service,!batches.isEmpty else { return }
        guard batches.contains(where:{$0.owner == service.owner && !$0.pending.isEmpty}) else { return }
        running = true
        expired = false
        if DownloadPolicy.background {
            lease = UIApplication.shared.beginBackgroundTask(withName:"Prepare offline chapters") { [weak self] in
                self?.expired = true
                self?.endLease()
            }
        }
        let startedFor = service.owner
        Task {
            var staged = 0
            defer {
                if staged > 0 { EventLog.shared.write(.download,"Передано в очередь iOS, глав",code:staged) }
                running = false
                endLease()
                if startedFor != service.owner { wake(service) }
            }
            while storage.permitted && !expired {
                let owner = service.owner
                guard !service.hasLogin || service.user != nil,
                      let job = batches.first(where:{$0.owner == owner && !$0.pending.isEmpty}),
                      let e = job.pending.first else { return }
                let shelf = Shelf.shared
                let busy = shelf.items.filter{$0.owner == owner && $0.done.count + $0.failures.count < $0.leaves.count}
                let remaining = busy.reduce(0) { $0 + $1.leaves.count - $1.done.count - $1.failures.count }
                if !DownloadPolicy.canStage(chapters:busy.count,remaining:remaining) { return }
                var failure:String?
                if shelf.entry(owner,e) == nil {
                    do {
                        let text = try await service.pages(job.book,e,wifiOnly:DownloadPolicy.wifiOnly)
                        let pages = try await NovelImages.embed(text,wifi:DownloadPolicy.wifiOnly)
                        guard !expired, storage.permitted, owner == service.owner else { return }
                        guard batches.contains(where:{$0.id == job.id}) else { continue }
                        try shelf.add(owner,job.book,e,pages,mark:job.baseline)
                        staged += 1
                    } catch {
                        guard owner == service.owner,!Privacy.isOn else { return }
                        if error is CancellationError {
                            guard !Task.isCancelled,service.online == true else { return }
                            continue
                        }
                        EventLog.shared.write(.download,"Не удалось подготовить главу",error:error)
                        if error is URLError, let i = batches.firstIndex(where:{$0.id == job.id}) {
                            batches[i].message = service.explain(error) + " Очередь сохранена."
                            persist()
                            return
                        }
                        failure = error.localizedDescription
                    }
                }
                guard let i = batches.firstIndex(where:{$0.id == job.id}) else { continue }
                guard batches[i].pending.first?.id == e.id else { continue }
                if batches[i].expected == nil { let ids = batches[i].ids; batches[i].expected = ids }
                batches[i].pending.removeFirst()
                batches[i].finishPreparation(e,error:failure)
                persist()
                refreshProgress()
                if failure != nil { try? await Task.sleep(for:.milliseconds(750)) }
                else if !DownloadPolicy.background { try? await Task.sleep(for:.milliseconds(200)) }
            }
        }
    }
}

struct QueueStatus:View {
    @EnvironmentObject var api:Service
    @ObservedObject var queue = DownloadQueue.shared
    @ObservedObject var shelf = Shelf.shared
    @State private var removing:UUID?
    @AppStorage("privateReading") var incognito = false
    var body:some View {
        let jobs = queue.batches.filter{$0.owner == api.owner}
        if !jobs.isEmpty {
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(jobs) { job in
                        let p = job.progress(shelf.items)
                        VStack(alignment:.leading,spacing:5) {
                            Text(job.book.title).font(.headline).lineLimit(1)
                            Text("Готово \(p.done) из \(p.count) · \(p.percent)% · Ошибок \(p.failed)").font(.caption).foregroundStyle(.secondary)
                            if DownloadPolicy.wifiOnly && !shelf.wireless { Text("Ожидание Wi-Fi").font(.caption).foregroundStyle(.secondary) }
                            else if shelf.restored && !job.missing(shelf.items).isEmpty { Text("Не все главы найдены на устройстве").font(.caption).foregroundStyle(.orange) }
                            else if let text = job.message { Text(text).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                            HStack {
                                if !job.failed.isEmpty || !job.missing(shelf.items).isEmpty {
                                Button("Повторить попытку") { Task { await queue.retry(job.id,api) } }.disabled(incognito || !shelf.restored)
                                }
                                else if !job.pending.isEmpty { Button("Продолжить") { queue.wake(api) }.disabled(incognito) }
                                Spacer()
                                Button("Остановить",role:.destructive) { removing = job.id }.tint(.red)
                            }.font(.subheadline)
                        }.padding(.horizontal)
                    }
                }.padding(.vertical,8)
            }.frame(height:jobs.count == 1 && jobs.first?.message == nil && jobs.first?.missing(shelf.items).isEmpty == true ? 90 : 143).appPanel(.thinMaterial)
            .alert("Остановить загрузку?",isPresented:Binding(get:{removing != nil},set:{if !$0 { removing = nil }}),presenting:removing) { id in
                Button("Отмена",role:.cancel) {}
                Button("Остановить",role:.destructive) { queue.cancel(id,api:api) }
            } message: { _ in Text("Готовые главы останутся, незавершённые будут удалены.") }
        }
    }
}

struct QuickDownloads:View {
    let book:Book
    let list:[Edition]
    let catalogue:[Edition]
    let mark:Mark?
    let local:Spot?
    @EnvironmentObject var api:Service
    @Environment(\.dismiss) var dismiss
    @ObservedObject var shelf = Shelf.shared
    @ObservedObject var queue = DownloadQueue.shared
    @AppStorage("accent") private var accent = Accent.standard
    @State private var selected = Set<Int>()
    @State private var team = ""
    @State private var filter = ""
    @State private var confirm:[Edition] = []
    @State private var confirmOpen = false
    private var translations:[TranslationGroup] { TranslationGroup.groups(catalogue) }
    private var current:Edition? {
        DownloadBatch.currentEdition(catalogue,local:local?.item,remote:mark?.item)
    }
    private var chapters:[Edition] {
        if !team.isEmpty { return catalogue.filter{$0.translatorID == team} }
        return Edition.preferred(list,matching:current)
    }
    private var occupied:Set<Int> {
        let saved = shelf.items.filter{$0.owner == api.owner}.map{$0.edition.id}
        return queue.waiting(api.owner,book.id).union(saved)
    }
    private func prepare(_ items:[Edition]) {
        guard !items.isEmpty else { return }
        confirm = items
        confirmOpen = true
    }
    var body:some View {
        let entries = chapters
        let reserved = occupied
        let available = entries.filter{!reserved.contains($0.id)}
        let bulk = available.filter{!$0.limited}
        let visible = filter.isEmpty ? entries : entries.filter{$0.num.hasPrefix(filter) || $0.lineTitle.localizedCaseInsensitiveContains(filter)}
        let chosen = available.filter{selected.contains($0.id)}
        NavigationStack {
            AppList {
                Section {
                    if !translations.isEmpty {
                        Picker("Перевод",selection:$team) {
                            Text("Автоматически").tag("")
                            ForEach(translations) { Text($0.label).tag($0.id) }
                        }.actionForeground().onChange(of:team) { _,_ in selected.removeAll() }
                    }
                    Button { prepare(bulk) } label: { AccentRow("Скачать все · \(bulk.count)",systemImage:"arrow.down.circle.fill") }.disabled(bulk.isEmpty)
                    Menu {
                        ForEach([5,10,20],id:\.self) { count in
                            Button("Ближайшие \(count)") {
                                let start = current?.order ?? Int.min
                                selected = Set(bulk.filter{$0.order >= start}.prefix(count).map(\.id))
                            }
                        }
                        Button("Выбрать видимые",systemImage:"checkmark.circle") { selected.formUnion(visible.filter{!$0.limited}.map(\.id).filter{!reserved.contains($0)}) }
                        Button("Снять выделение",systemImage:"circle") { selected.removeAll() }
                    } label: {
                        HStack(spacing:12) {
                            AccentRow("Быстрый выбор",systemImage:"checklist")
                            Spacer(minLength:0)
                            Image(systemName:"chevron.up.chevron.down").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth:.infinity,minHeight:46,alignment:.leading)
                        .padding(.horizontal,16).contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden).buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top:0,leading:0,bottom:0,trailing:0))
                    .accessibilityLabel("Быстрый выбор")
                } footer: {
                    Text("В автоматическом режиме берётся один перевод каждой главы с приоритетом текущей команды. Быстрый выбор пропускает скачанные главы и те, что уже в очереди. Закрытые главы и переводы на модерации можно отметить вручную.")
                }
                Section("Главы · \(visible.count)") {
                    ForEach(visible) { e in
                        let taken = reserved.contains(e.id)
                        Button {
                            if !selected.insert(e.id).inserted { selected.remove(e.id) }
                        } label: {
                            HStack(spacing:12) {
                                Image(systemName:taken ? "checkmark.circle" : selected.contains(e.id) ? "checkmark.circle.fill" : "circle").actionForeground()
                                VStack(alignment:.leading,spacing:3) {
                                    Text(e.lineTitle).lineLimit(2).foregroundStyle(.primary)
                                    Text(e.team).font(.caption).foregroundStyle(.secondary)
                                    if let status = e.statusText,!taken {
                                        Label(status,systemImage:e.underReview ? "clock" : "lock").font(.caption).foregroundStyle(.secondary)
                                    }
                                }.multilineTextAlignment(.leading)
                                Spacer(minLength:0)
                            }.frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
                        }.disabled(taken)
                    }
                }
            }
            .oledSurface().navigationTitle("Скачать главы").navigationBarTitleDisplayMode(.inline)
            .toolbar { AccentButton("Закрыть") { dismiss() } }
            .searchable(text:$filter,prompt:"Номер или название главы")
            .safeAreaInset(edge:.bottom) {
                Button { prepare(chosen) } label: {
                    Label("Скачать выбранные · \(chosen.count)",systemImage:"arrow.down.to.line")
                        .font(.headline).frame(maxWidth:.infinity).padding(.vertical,6)
                }.buttonStyle(.borderedProminent).tint(Accent.fill(accent)).foregroundStyle(Accent.ink(accent)).disabled(chosen.isEmpty)
                    .padding(.horizontal).padding(.vertical,8).appPanel(.ultraThinMaterial)
            }
            .alert("Скачать главы (\(confirm.count))?",isPresented:$confirmOpen) {
                Button("Скачать") { queue.enqueue(api,book,confirm,mark); dismiss() }
                Button("Отмена",role:.cancel) {}
            } message: { Text("Может потребоваться много места и трафика.") }
        }
    }
}
