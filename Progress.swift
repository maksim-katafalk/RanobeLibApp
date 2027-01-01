import SwiftUI

struct Visit:Equatable,Codable, Identifiable {
    var id:String { book.id }
    let book:Book
    let edition:Edition
    let page:Int
    let date:Date
    static func key(_ owner:Int) -> String { "history.v1.\(owner)" }
    static func decodeHistory(_ data:Data?) -> [Visit] {
        guard let data else { return [] }
        return LocalRecords<Visit>(data).rows
    }
    static func list(_ owner:Int) -> [Visit] {
        let d = UserDefaults.standard, k = key(owner)
        let raw = d.data(forKey:k)
        let records = LocalRecords<Visit>(raw,backup:d.data(forKey:k+".backup"))
        let rows = Array(records.rows.prefix(150))
        if records.repaired, d.data(forKey:k) == raw {
            if let raw { d.set(raw,forKey:k+".damaged") }
            save(owner,rows)
        }
        return rows
    }
    func prepending(to data:Data?,backup:Data? = nil) -> (data:Data, repaired:Bool)? {
        let records = LocalRecords<Visit>(data,backup:backup)
        let rows = records.rows.filter { $0.id != id }
        guard let bytes = try? JSONEncoder().encode([self] + Array(rows.prefix(149))) else { return nil }
        return (bytes,records.repaired)
    }
    static func save(_ owner:Int, _ items:[Visit]) {
        if let data = try? JSONEncoder().encode(Array(items.prefix(150))) {
            store(data,owner:owner)
        }
    }
    static func store(_ data:Data,owner:Int) {
        let d = UserDefaults.standard, k = key(owner)
        d.set(data,forKey:k)
        d.set(data,forKey:k+".backup")
    }
    static func cuts(_ owner:Int) -> [String:Date] {
        UserDefaults.standard.dictionary(forKey:key(owner)+".removed") as? [String:Date] ?? [:]
    }
    static func recordCuts(_ dates:[String:Date],_ owner:Int) {
        UserDefaults.standard.set(dates,forKey:key(owner)+".removed")
    }
    func record(_ owner:Int) {
        guard !Privacy.isOn else { return }
        Self.save(owner,[self] + Self.list(owner).filter { $0.id != id })
    }
    static func erase(_ owner:Int, book:String? = nil,explicit:Bool = true) {
        let history = list(owner)
        if explicit {
            var removed = cuts(owner)
            for v in history where book == nil || book == v.id {
                removed[v.id] = max(v.date,removed[v.id] ?? .distantPast)
            }
            recordCuts(removed,owner)
            UserDefaults.standard.removeObject(forKey:key(owner)+".damaged")
        }
        let prefix = "place.\(owner)." + (book ?? "")
        for key in UserDefaults.standard.dictionaryRepresentation().keys where
          book == nil ? key.hasPrefix(prefix) : (key == prefix || key.hasPrefix(prefix+".")) {
            UserDefaults.standard.removeObject(forKey:key)
        }
        save(owner,book == nil ? [] : history.filter{$0.id != book})
    }
}

@MainActor final class ProgressWriter:ObservableObject {
    struct Change {
        let owner:Int
        let edition:Edition
        let chapter:Chapter
        let spot:Spot
        let manual:Bool
    }
    @Published var note:String?
    private var working = false
    private var delay:Task<Void,Never>?
    private var pending:Change?
    private var blocked = false
    private var revision = 0
    // The next page turn supersedes the queued retry, but a POST already
    // sent to the server may have succeeded before its response was lost.
    private var uncertain:(owner:Int,book:String,base:Mark,spot:Spot)?

    static func temporary(_ error:Error) -> Bool {
        if let url = error as? URLError {
            return [.timedOut,.notConnectedToInternet,.networkConnectionLost,.cannotConnectToHost,
                    .cannotFindHost,.dnsLookupFailed,.dataNotAllowed,.internationalRoamingOff].contains(url.code)
        }
        return (error as? Problem)?.retryable == true
    }
    func offer(_ api:Service,_ book:Book,_ mark:Binding<Mark?>,_ e:Edition,_ spot:Spot,_ count:Int, manual:Bool = false) {
        guard let owner = api.user, !Privacy.isOn, manual || Privacy.autoSync, (mark.wrappedValue?.status ?? 0) > 0, !blocked else { return }
        pending = Change(owner:owner,edition:e,chapter:Chapter(title:e.title,order:e.order,count:count),spot:spot,manual:manual)
        delay?.cancel()
        revision += 1
        if manual { flush(api,book,mark); return }
        let ticket = revision
        delay = Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(1250))
            guard !Task.isCancelled, self?.revision == ticket else { return }
            self?.flush(api,book,mark)
        }
    }
    func flush(_ api:Service,_ book:Book,_ mark:Binding<Mark?>) {
        guard !working, !blocked, let change = pending, let old = mark.wrappedValue else { return }
        pending = nil
        guard api.user == change.owner, !Privacy.isOn, change.manual || Privacy.autoSync else { return }
        let ticket = revision
        let p = change.spot
        if uncertain?.owner != change.owner || uncertain?.book != book.id || uncertain?.base != old {
            uncertain = nil
        }
        guard uncertain != nil || old.item != p.item || old.page != p.page else { if note != nil { note = nil }; return }
        working = true
        if note != nil { note = nil }
        Task {
            defer {
                working = false
                if pending != nil { flush(api,book,mark) }
            }
            var base = old
            var submitted = false
            let valid = {
                api.user == change.owner && !Privacy.isOn && (change.manual || Privacy.autoSync)
            }
            do {
                guard valid() else { return }
                if let previous = uncertain {
                    let current = try await api.mark(book)
                    guard valid(), mark.wrappedValue == old else { return }
                    guard current == old || current.acknowledges(previous.spot,from:old) else {
                        throw Problem("Закладка изменилась на сайте. Запись отменена. Нажмите «Обновить».")
                    }
                    uncertain = nil
                    base = current
                    mark.wrappedValue = current
                }
                let fresh:Mark
                if base.item == p.item && base.page == p.page {
                    fresh = base
                } else {
                    fresh = try await api.update(book,from:base,chapter:change.chapter,to:p.page,item:p.item,
                                                 submitting:{ submitted = true },valid:valid)
                }
                guard api.user == change.owner else { return }
                mark.wrappedValue = fresh
                if let i = api.books.firstIndex(where:{$0.id == book.id}) { api.books[i].page = p.page }
                if change.manual { note = "Сохранено на RanobeLib" }
            } catch {
                EventLog.shared.write(.sync,"Не удалось сохранить позицию",error:error)
                if submitted, valid(), Self.temporary(error), mark.wrappedValue == base {
                    uncertain = (change.owner,book.id,base,p)
                }
                if ticket == revision, api.user == change.owner, !change.manual, Privacy.autoSync,
                   Self.temporary(error), mark.wrappedValue == base {
                    let key = "place.\(change.owner).\(book.id)"
                    // A close or a newer reader can have saved a different position.
                    if let latest = Spot.read(key), latest.item == p.item, latest.page == p.page {
                        OfflineSync.shared.record(change.owner,book,change.edition,p,base,change.chapter.count,unconfirmed:uncertain?.spot) { [weak self,weak api,base] fresh in
                            guard let self, self.revision == ticket,api?.user == change.owner,mark.wrappedValue == base else { return }
                            self.uncertain = nil
                            mark.wrappedValue = fresh
                            self.note = nil
                        }
                        OfflineSync.shared.retrySoon(api)
                        note = "Позиция сохранена на устройстве. Повторим отправку автоматически."
                        return
                    }
                }
                if error.localizedDescription.contains("изменилась") { blocked = true }
                note = error is Problem ? error.localizedDescription : "Нет связи с RanobeLib. Позиция сохранена на устройстве."
            }
        }
    }
}

private extension Mark {
    func acknowledges(_ target:Spot?,from original:Mark) -> Bool {
        guard let target else { return false }
        return status == original.status && item == target.item && page == target.page
    }
}

// Only an already verified RanobeLib bookmark can be updated after offline reading.
struct DeferredPosition:Codable,Identifiable {
    var id:UUID { revision }
    let owner:Int
    let book:Book
    let edition:Edition
    let pages:Int
    let spot:Spot
    let baseline:Mark
    let revision:UUID
    var unconfirmed:Spot? = nil
    var key:String { "place.\(owner).\(book.id)" }
}

@MainActor final class OfflineSync:ObservableObject {
    static let shared = OfflineSync()
    private var completions:[UUID:(Mark)->Void] = [:]
    @Published var entries:[DeferredPosition] = [] {
        didSet {
            completions = completions.filter { pair in entries.contains { $0.revision == pair.key } }
            if let bytes = try? JSONEncoder().encode(entries) {
                UserDefaults.standard.set(bytes,forKey:"pendingPositions.v1")
            }
        }
    }
    private var running = false
    private var retryTask:Task<Void,Never>?
    func retrySoon(_ api:Service) {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self,weak api] in
            defer { self?.retryTask = nil }
            for delay in [3,12,45] {
                do { try await Task.sleep(for:.seconds(delay)) } catch { return }
                guard let self,let api,let uid = api.user, Privacy.autoSync,
                      self.entries.contains(where:{$0.owner == uid}) else { return }
                await self.drain(api)
            }
        }
    }
    init() {
        if let data = UserDefaults.standard.data(forKey:"pendingPositions.v1") {
            entries = LocalRecords<DeferredPosition>(data).rows
        }
    }
    func forget(_ owner:Int,_ id:String? = nil) {
        if entries.contains(where:{$0.owner == owner && (id == nil || $0.book.id == id)}) {
            entries.removeAll{$0.owner == owner && (id == nil || $0.book.id == id)}
        }
    }
    func record(_ owner:Int,_ book:Book,_ edition:Edition,_ p:Spot,_ baseline:Mark?,_ count:Int,
                unconfirmed:Spot? = nil,done:((Mark)->Void)? = nil) {
        guard owner > 0, Privacy.autoSync, let baseline,baseline.status > 0 else { return }
        let prior = unconfirmed ?? entries.first(where: { $0.owner == owner && $0.book.id == book.id && $0.baseline == baseline })?.unconfirmed
        forget(owner,book.id)
        guard prior != nil || p.item != baseline.item || p.page != baseline.page else { return }
        let rev = UUID()
        entries.append(DeferredPosition(owner:owner,book:book,edition:edition,pages:count,spot:p,baseline:baseline,revision:rev,unconfirmed:prior))
        completions[rev] = done
    }
    func drain(_ api:Service) async {
        guard !running, Privacy.autoSync, let uid = api.user else { return }
        running = true
        defer { running = false }
        for item in entries where item.owner == uid {
            guard api.user == uid, Privacy.autoSync, !Task.isCancelled else { return }
            let valid = { [self] in
                let latest = Spot.read(item.key)
                return Privacy.autoSync && api.user == uid && latest?.item == item.spot.item && latest?.page == item.spot.page &&
                    entries.contains(where:{$0.revision == item.revision})
            }
            guard valid() else { entries.removeAll{$0.revision == item.revision}; continue }
            do {
                let current = try await api.mark(item.book)
                guard valid() else { continue }
                if current.acknowledges(item.spot,from:item.baseline) {
                    completions[item.revision]?(current)
                    if let i = api.books.firstIndex(where:{$0.id == item.book.id}) { api.books[i].page = current.page }
                } else if current != item.baseline && !current.acknowledges(item.unconfirmed,from:item.baseline) {
                    api.warning = "Закладка «\(item.book.title)» изменилась на сайте. Локальная позиция сохранена отдельно."
                } else {
                    let info = Chapter(title:item.edition.title,order:item.edition.order,count:item.pages)
                    let saved = try await api.update(item.book,from:current,chapter:info,to:item.spot.page,item:item.spot.item,valid:valid)
                    guard valid() else { continue }
                    completions[item.revision]?(saved)
                    if api.user == uid, let i = api.books.firstIndex(where:{$0.id == item.book.id}) { api.books[i].page = saved.page }
                }
                entries.removeAll{$0.revision == item.revision}
            } catch { EventLog.shared.write(.sync,"Ошибка отправки офлайн-прогресса",error:error); if error is URLError { return } }
        }
    }
}
