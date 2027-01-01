import Foundation
import CryptoKit
import ImageIO

// Public posters are small, regenerable assets. Unlike the reader cache they must
// survive URLCache eviction, offline launches and a change of CDN.
actor CoverCache {
    static let shared = CoverCache()
    private let fs = FileManager.default
    private let root:URL
    private let limit:Int
    private var budget = 0
    private var inflight = Set<String>()
    init(at directory:URL = URL.applicationSupportDirectory.appendingPathComponent("Posters-v1",isDirectory:true), limit:Int = 128*1024*1024) {
        var url = directory
        self.limit = limit
        try? FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? url.setResourceValues(flags)
        root = url
    }
    static func key(_ url:URL) -> String? {
        guard Pool.group(url) == .covers, url.query == nil else { return nil }
        var path = url.deletingPathExtension().path
        if path.hasSuffix("_thumb") { path.removeLast(6) }
        return SHA256.hash(data:Data(path.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    private func files() -> [(URL,Int,Date)] {
        let keys:Set<URLResourceKey> = [.fileSizeKey,.contentModificationDateKey]
        let urls = (try? fs.contentsOfDirectory(at:root,includingPropertiesForKeys:Array(keys),options:.skipsHiddenFiles)) ?? []
        return urls.compactMap { file in
            guard let meta = try? file.resourceValues(forKeys:keys) else { return nil }
            return (file,meta.fileSize ?? 0,meta.contentModificationDate ?? .distantPast)
        }
    }
    func inventory(_ urls:[URL]) -> (Int,Int,Int) {
        let entries = files()
        let names = Set(entries.map{$0.0.lastPathComponent})
        let wanted = Set(urls.compactMap(Self.key))
        return (wanted.intersection(names).count,wanted.count,entries.reduce(0){$0+$1.1})
    }
    private func prune() {
        let entries = files().sorted{$0.2 < $1.2}
        var total = entries.reduce(0){$0+$1.1}
        for entry in entries where total > limit {
            do { try fs.removeItem(at:entry.0); total -= entry.1 } catch { continue }
        }
        budget = min(3*1024*1024,max(0,limit-total))
    }
    func read(_ url:URL) -> Data? {
        guard let key = Self.key(url) else { return nil }
        let file = root.appendingPathComponent(key)
        guard let data = try? Data(contentsOf:file,options:.mappedIfSafe) else { return nil }
        guard Pool.covers.valid(data) else {
            if !Privacy.isOn { try? fs.removeItem(at:file) }
            return nil
        }
        if !Privacy.isOn { try? fs.setAttributes([.modificationDate:Date()],ofItemAtPath:file.path) }
        return data
    }
    func save(_ bytes:Data,_ url:URL) {
        guard !Privacy.isOn,let key = Self.key(url),bytes.count <= 12*1024*1024,
              let source = CGImageSourceCreateWithData(bytes as CFData,nil),
              CGImageSourceGetStatus(source) == .statusComplete else { return }
        let file = root.appendingPathComponent(key)
        guard !fs.fileExists(atPath:file.path) else { return }
        let options:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:url.path.contains("/background/") ? 1100 : 480]
        let out = NSMutableData()
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary),
              let dest = CGImageDestinationCreateWithData(out,"public.jpeg" as CFString,1,nil) else { return }
        let props:[CFString:Any] = [kCGImageDestinationLossyCompressionQuality:0.85]
        CGImageDestinationAddImage(dest,thumb,props as CFDictionary)
        guard CGImageDestinationFinalize(dest), !Privacy.isOn else { return }
        do {
            try (out as Data).write(to:file,options:.atomic)
            budget -= out.length
            if budget <= 0 { prune() }
        } catch { return }
    }
    #if !ROUTE_TESTS
    func get(_ url:URL,online:Bool,wifi:Bool = false) async throws -> Data {
        if let local = read(url) { return local }
        guard online || url.isFileURL else { throw URLError(.notConnectedToInternet) }
        let persist = !Privacy.isOn
        let data = try await PageBytes.shared.get(url,wifiOnly:wifi)
        if persist && !Task.isCancelled { save(data,url) }
        return data
    }
    func warm(_ urls:[URL],maxRequests:Int,wifi:Bool) async {
        var remaining = maxRequests
        var seen = Set<String>()
        for url in urls {
            guard remaining > 0,!Privacy.isOn,!Task.isCancelled else { break }
            guard let key = Self.key(url),seen.insert(key).inserted,!inflight.contains(key),
                  !fs.fileExists(atPath:root.appendingPathComponent(key).path) else { continue }
            remaining -= 1
            inflight.insert(key)
            _ = try? await get(url,online:true,wifi:wifi)
            inflight.remove(key)
            try? await Task.sleep(for:.milliseconds(120))
        }
    }
    #endif
}
#if ROUTE_TESTS
extension CoverCache {
    static func checks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let a = URL(string:"https://cover.cdnlibs.org/uploads/cover/title/cover/xyz.jpg")!
        let b = URL(string:"https://cover.imglib.info/uploads/cover/title/cover/xyz_thumb.jpg")!
        precondition(key(a) == key(b) && key(a) != nil)
        precondition(key(URL(string:"https://cover.cdnlibs.org/uploads/avatar/a.jpg")!) == nil)
        let png = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let first = CoverCache(at:dir)
        await first.save(png,a)
        let cold = CoverCache(at:dir)
        let read = await cold.read(b)
        precondition(read.map(Pool.covers.valid) == true)
        try Data("invalid".utf8).write(to:dir.appendingPathComponent(key(a)!))
        let invalid = await cold.read(a)
        precondition(invalid == nil)
        let tiny = CoverCache(at:dir,limit:1)
        await tiny.save(png,a)
        let removed = await tiny.read(a)
        precondition(removed == nil)
        print("Offline cover checks passed")
    }
}
#endif
