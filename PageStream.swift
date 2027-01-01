import Foundation

// A failed URLSession download can mean its own staging file could not be
// created. Stream the retry into the chapter folder on Transfer's serial
// delegate queue. Only a complete, validated image gets a numeric filename.
final class PageStream {
    let path:URL
    private var handle:FileHandle?
    private(set) var failure:Error?
    init(destination:URL) {
        path = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".part")
    }
    func append(_ data:Data) {
        guard failure == nil else { return }
        do {
            if handle == nil {
                try Data().write(to:path,options:.withoutOverwriting)
                handle = try FileHandle(forWritingTo:path)
            }
            try handle?.write(contentsOf:data)
        } catch { failure = error }
    }
    func close() {
        do { try handle?.close() } catch { if failure == nil { failure = error } }
        handle = nil
    }
    func discard() {
        close()
        try? FileManager.default.removeItem(at:path)
    }
    static func removeInterrupted(in folder:URL) {
        let fs = FileManager.default
        guard let names = try? fs.contentsOfDirectory(atPath:folder.path) else { return }
        for name in names where name.hasSuffix(".part") && UUID(uuidString:String(name.dropLast(5))) != nil {
            try? fs.removeItem(at:folder.appendingPathComponent(name))
        }
    }
    static func outOfSpace(_ error:Error?) -> Bool {
        var cause = error as NSError?
        for _ in 0..<5 {
            guard let e = cause else { return false }
            if (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError) ||
               (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC)) { return true }
            cause = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
