import Foundation

// A valid JSON array may contain individual rows from a different schema.
// Only local files use salvage. Imported / remote snapshots still fail closed.
private struct RecoverableRow<T:Decodable>:Decodable {
    let value:T?
    init(from decoder:Decoder) throws { value = try? T(from:decoder) }
}
struct LocalRecords<T:Codable & Identifiable> {
    let rows:[T]
    let repaired:Bool
    init(_ raw:Data?,backup:Data? = nil,accepting:(T)->Bool = { _ in true }) {
        let decoder = JSONDecoder()
        if let raw,let clean = try? decoder.decode([T].self,from:raw),clean.allSatisfy(accepting) {
            rows = clean
            repaired = false
            return
        }
        let surviving = raw.flatMap { try? decoder.decode([RecoverableRow<T>].self,from:$0) } ?? []
        let fallback = backup.flatMap { try? decoder.decode([T].self,from:$0) } ?? []
        var ids = Set<T.ID>()
        rows = (surviving.compactMap(\.value) + fallback).filter { accepting($0) && ids.insert($0.id).inserted }
        repaired = raw != nil || backup != nil
    }
}

// One mirror for recovery and one quarantined original. Never replace an
// unreadable file before its bytes have been safely copied.
struct LocalIndex<T:Codable & Identifiable> {
    let file:URL
    private var mirror:URL { file.appendingPathExtension("backup") }
    private var damaged:URL { file.appendingPathExtension("damaged") }
    private(set) var writable = false
    init(_ file:URL) { self.file = file }
    mutating func load(accepting:(T)->Bool = { _ in true }) throws -> LocalRecords<T> {
        writable = false
        let data:Data?
        do { data = try Data(contentsOf:file) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { data = nil }
        if let data,let rows = try? JSONDecoder().decode([T].self,from:data),rows.allSatisfy(accepting) {
            writable = true
            return LocalRecords(clean:rows)
        }
        let backup:Data?
        do { backup = try Data(contentsOf:mirror) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { backup = nil }
        let result = LocalRecords<T>(data,backup:backup,accepting:accepting)
        if let data { try data.write(to:damaged,options:.atomic) }
        writable = true
        return result
    }
    func save(_ items:[T]) throws {
        guard writable else { throw CocoaError(.fileWriteNoPermission) }
        let bytes = try JSONEncoder().encode(items)
        try bytes.write(to:file,options:.atomic)
        // The primary write has committed. A failed mirror refresh must not
        // roll back only the in-memory state.
        try? bytes.write(to:mirror,options:.atomic)
    }
}
private extension LocalRecords {
    init(clean:[T]) { rows = clean; repaired = false }
}
