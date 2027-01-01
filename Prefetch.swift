import UIKit
import Combine
import Foundation
import ImageIO
import CryptoKit

// File writes and directory enumeration never occupy the actor that serves
// visible images. The writer also orders an explicit clear after prior writes.
private final class PageDisk:@unchecked Sendable {
    private let writer = DispatchQueue(label:"RanobeLib.PageDisk",qos:.utility)
    let folder = URL.cachesDirectory.appendingPathComponent("Reader",isDirectory:true)
    private let fs = FileManager.default
    private var bytesSinceTrim = 0
    init() {
        try? fs.createDirectory(at:folder,withIntermediateDirectories:true)
    }
    func write(_ data:Data,to url:URL) {
        writer.async { [self] in
            guard !Privacy.isOn else { return }
            do { try data.write(to:url,options:.atomic) } catch { return }
            bytesSinceTrim += data.count
            if bytesSinceTrim >= 16*1024*1024 { trim() }
        }
    }
    func touch(_ url:URL) {
        writer.async { [self] in try? fs.setAttributes([.modificationDate:Date()],ofItemAtPath:url.path) }
    }
    func clear() async {
        await withCheckedContinuation { (done:CheckedContinuation<Void,Never>) in
            writer.async { [self] in
                for file in files() { try? fs.removeItem(at:file.0) }
                bytesSinceTrim = 0
                done.resume()
            }
        }
    }
    func size() async -> Int {
        await withCheckedContinuation { done in
            writer.async { [self] in done.resume(returning:files().reduce(0){$0+$1.1}) }
        }
    }
    private func files() -> [(URL,Int,Date)] {
        let keys:Set<URLResourceKey> = [.fileSizeKey,.contentModificationDateKey]
        let urls = (try? fs.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys))) ?? []
        return urls.compactMap { url in
            guard let props = try? url.resourceValues(forKeys:keys) else { return nil }
            return (url,props.fileSize ?? 0,props.contentModificationDate ?? .distantPast)
        }
    }
    private func trim() {
        let found = files().sorted{$0.2 < $1.2}
        var bytes = found.reduce(0){$0 + $1.1}
        for item in found where bytes > 384*1024*1024 {
            try? fs.removeItem(at:item.0)
            bytes -= item.1
        }
        bytesSinceTrim = 0
    }
}

actor PageBytes {
    static let shared = PageBytes()
    private var credits = [URL:Bool]()
    private func cachedCredit(_ url:URL) -> Bool? { Privacy.isOn ? nil : credits[url] }
    private func storeCredit(_ result:Bool,_ url:URL,epoch:Int) {
        guard !Privacy.isOn,epoch == generation else { return }
        if credits.count >= 48 { credits.removeAll(keepingCapacity:true) }
        credits[url] = result
    }
    private let ram = NSCache<NSURL,NSData>()
    private struct Fetch:Hashable { let url:URL; let wifi:Bool; let revision:Int }
    private var pending:[Fetch:(id:UUID,task:Task<Data,Error>)] = [:]
    func interruptPending(before revision:Int) {
        for (key,entry) in pending where key.revision < revision {
            entry.task.cancel()
            pending.removeValue(forKey:key)
        }
    }
    private let disk = PageDisk()
    private var clearing = 0
    private var generation = 0
    init() { ram.totalCostLimit = 72 * 1024 * 1024 }
    private func cacheFile(_ url:URL) -> URL {
        let hash = SHA256.hash(data:Data(url.absoluteString.utf8)).map{String(format:"%02x",$0)}.joined()
        return disk.folder.appendingPathComponent(hash)
    }
    func size() async -> Int { await disk.size() }
    func clear() async {
        generation += 1
        Artwork.opening.removeAllObjects()
        ram.removeAllObjects()
        credits.removeAll()
        clearing += 1
        await disk.clear()
        clearing -= 1
    }
    func releaseMemory() {
        Artwork.opening.removeAllObjects()
        generation += 1
        ram.removeAllObjects()
        credits.removeAll()
        Artwork.http.configuration.urlCache?.removeAllCachedResponses()
    }
    func get(_ url:URL,wifiOnly:Bool = false,clock:SwipeImageClock? = nil) async throws -> Data {
        try Task.checkCancellation()
        if url.isFileURL { clock?.source(.download); return try Data(contentsOf:url,options:.mappedIfSafe) }
        if let data = ram.object(forKey:url as NSURL) { clock?.source(.ram); return data as Data }
        let key = Fetch(url:url,wifi:wifiOnly,revision:Routes.shared.epoch)
        if let task = pending[key]?.task { clock?.source(.shared); return try await task.value }
        let epoch = generation
        let retain = clearing == 0 && !Privacy.isOn && Leaf.location(url.absoluteString) != nil
        let path = cacheFile(url)
        if retain, let bytes = try? Data(contentsOf:path,options:.mappedIfSafe) {
            clock?.source(.cache)
            disk.touch(path)
            ram.setObject(bytes as NSData,forKey:url as NSURL,cost:bytes.count)
            return bytes
        }
        clock?.source(.network)
        let task = Task<Data,Error> {
            var request = URLRequest(url:url)
            if wifiOnly { request.allowsCellularAccess = false }
            request.setValue("https://ranobelib.me/",forHTTPHeaderField:"Referer")
            let (bytes,response) = try await Routes.shared.get(request) { try await Artwork.http.data(for:$0) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = CGImageSourceCreateWithData(bytes as CFData,nil),
                  CGImageSourceGetCount(image) > 0 else { throw Problem("Нет изображения.") }
            return bytes
        }
        let token = UUID()
        pending[key] = (token,task)
        defer { if pending[key]?.id == token { pending[key] = nil } }
        let bytes = try await task.value
        if epoch == generation {
            ram.setObject(bytes as NSData,forKey:url as NSURL,cost:bytes.count)
            if retain && !Privacy.isOn {
                disk.write(bytes,to:path)
            }
        }
        return bytes
    }
    // The visible viewport owns the first requests. Only use one additional
    // connection to warm the next few pages, never an entire chapter.
    nonisolated static func warm(_ pages:[Leaf],from page:Int,wifiOnly:Bool) async {
        let pivot = PageRules.index(pages,at:page)
        for leaf in pages.dropFirst(pivot+2).prefix(5) {
            guard !Task.isCancelled,!Privacy.isOn else { return }
            _ = try? await PageBytes.shared.get(leaf.url,wifiOnly:wifiOnly)
        }
    }
    nonisolated static func credit(_ leaf:Leaf,wifiOnly:Bool = false) async -> Bool {
        if let result = await shared.cachedCredit(leaf.url) { return result }
        let epoch = await shared.generation
        let retain = !Privacy.isOn
        guard !Task.isCancelled, let data = try? await shared.get(leaf.url,wifiOnly:wifiOnly), !Task.isCancelled else { return false }
        let result = CreditOCR.check(data)
        if retain && !Task.isCancelled { await shared.storeCredit(result,leaf.url,epoch:epoch) }
        return result
    }
}

// Keep a bounded, ordered window of page descriptors. PageStrip owns the images.
// A completed request extends the window but never selects or opens a chapter.
@MainActor final class ChapterStream:ObservableObject {
    @Published var chapters:[ReaderChapter] = []
    @Published var hints:[Int:String] = [:]
    private var loads:[Int:Task<Void,Never>] = [:]
    private var warm:Task<Void,Never>?
    private var warming:Int?
    private var generation = 0

    func cancel() {
        generation += 1
        for work in loads.values { work.cancel() }
        loads.removeAll()
        stopWarming()
    }
    func stopWarming() {
        warm?.cancel()
        warm = nil
        warming = nil
    }
    func reset() {
        cancel()
        chapters = []
        hints = [:]
    }
    func trim(around item:Int) {
        guard chapters.count > 4,let i = chapters.firstIndex(where:{$0.edition.id == item}) else { return }
        let lower = max(0,i-2),upper = min(chapters.count,i+3)
        if lower > 0 || upper < chapters.count { chapters = Array(chapters[lower..<upper]) }
    }
    func update(_ id:Int,_ body:(inout ReaderChapter)->Void) {
        guard let i = chapters.firstIndex(where:{$0.edition.id == id}) else { return }
        body(&chapters[i])
    }
    func extend(_ api:Service,_ book:Book,from edge:Edition,to target:Edition,owner:Int,
                offline:Bool,filter:Bool,speculative:Bool) {
        let id = target.id
        guard owner == api.owner,loads[id] == nil,!chapters.contains(where:{$0.edition.id == id}) else { return }
        let backwards = target.order < edge.order
        let wifi = speculative && DownloadPolicy.wifiOnly
        let stamp = generation
        let privateMode = Privacy.isOn
        if speculative && privateMode { return }
        hints[id] = "Загружаем главу…"
        loads[id] = Task(priority:speculative ? .utility : .userInitiated) { [weak self] in
            guard let self else { return }
            defer { if stamp == generation { loads[id] = nil } }
            do {
                var chunk:ReaderChapter
                if let copy = Shelf.shared.entry(owner,target),copy.complete {
                    chunk = ReaderChapter(edition:target,pages:copy.local,file:copy.id,source:"Скачано")
                } else {
                    if offline { throw Problem("Глава не скачана.") }
                    let pages = try await api.pages(book,target,wifiOnly:wifi)
                    chunk = ReaderChapter(edition:target,pages:pages,source:speculative ? "Предзагрузка" : "Запрос")
                }
                try Task.checkCancellation()
                guard !chunk.pages.isEmpty else { throw Problem("Нет страниц") }
                // Resolve only the boundary credits first. The remaining OCR is
                // performed when this chapter becomes current.
                if filter && chunk.pages.count > 1 {
                    let opening = backwards ? Array(chunk.pages.suffix(3).reversed()) : Array(chunk.pages.prefix(3))
                    for leaf in opening {
                        let credit = await PageBytes.credit(leaf,wifiOnly:wifi)
                        try Task.checkCancellation()
                        chunk.scanned.insert(leaf.page)
                        guard credit,chunk.hidden.count < chunk.pages.count-1 else { break }
                        chunk.hidden.insert(leaf.page)
                    }
                }
                guard generation == stamp,owner == api.owner,privateMode == Privacy.isOn else { return }
                let boundary = backwards ? chapters.first : chapters.last
                guard boundary?.edition.id == edge.id else { hints[id] = nil; return }
                hints[id] = nil
                if backwards { chapters.insert(chunk,at:0) } else { chapters.append(chunk) }
                if speculative && !privateMode && chunk.pages.first?.prose == nil {
                    warmNext(chunk.visible(filter),id:id,api:api,owner:owner,wifi:wifi && chunk.file == nil)
                }
            } catch {
                guard !Task.isCancelled,generation == stamp else { return }
                if let reason = error as? ChapterUnavailable {
                    hints[id] = reason == .pending ? "Перевод на модерации. Коснитесь для проверки." : "Глава недоступна. Коснитесь для проверки."
                } else {
                    hints[id] = "Не удалось загрузить главу. Коснитесь, чтобы повторить."
                }
                EventLog.shared.write(.reader,"Не удалось подгрузить соседнюю главу",error:error)
            }
        }
    }

    private func warmNext(_ pages:[Leaf],id:Int,api:Service,owner:Int,wifi:Bool) {
        stopWarming()
        warming = id
        warm = Task(priority:.utility) { [weak self] in
            for (index,leaf) in pages.prefix(3).enumerated() {
                guard !Task.isCancelled,self?.warming == id,owner == api.owner,!Privacy.isOn,
                      !wifi || Shelf.shared.wireless else { return }
                if index < 2 {
                    if let image = try? await Artwork.image(leaf.url,width:1440,wifiOnly:wifi),
                       !Task.isCancelled,!Privacy.isOn,owner == api.owner {
                        Artwork.opening.setObject(image,forKey:leaf.url as NSURL,cost:Int(image.size.width*image.size.height*4))
                    }
                } else { _ = try? await PageBytes.shared.get(leaf.url,wifiOnly:wifi) }
            }
        }
    }
}
