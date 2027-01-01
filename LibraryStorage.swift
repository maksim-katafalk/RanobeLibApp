import SwiftUI

enum CachedLibrary {
    private static func key(_ owner:Int) -> String { "offline.books.v1.\(owner)" }
    static func clear(_ owner:Int) { UserDefaults.standard.removeObject(forKey:key(owner)) }
    static func read(_ owner:Int) -> [Book] {
        guard owner > 0, let data = UserDefaults.standard.data(forKey:key(owner)) else { return [] }
        return (try? JSONDecoder().decode([Book].self,from:data)) ?? []
    }
    static func store(_ books:[Book],owner:Int,partial:Bool) {
        guard owner > 0,!Privacy.isOn else { return }
        var items = books
        if partial {
            let ids = Set(books.map(\.id))
            items += read(owner).filter{!ids.contains($0.id)}
        }
        if let data = try? JSONEncoder().encode(Array(items.prefix(3000))) {
            UserDefaults.standard.set(data,forKey:key(owner))
        }
    }
    @MainActor static func covers(_ api:Service) -> [URL] {
        guard !Privacy.isOn else { return [] }
        let owner = api.owner
        var books = Shelf.shared.items.filter{$0.owner == owner}.map(\.book)
        books += Visit.list(owner).map(\.book)
        books += api.books
        books += Following.shared.entries.filter{$0.owner == owner}.map(\.book)
        let pins = UserDefaults.standard.data(forKey:"library.pins.\(owner).books") ?? Data()
        books += (try? JSONDecoder().decode([Book].self,from:pins)) ?? []
        books += read(owner)
        var seen = Set<URL>()
        return books.compactMap(\.cover).filter{seen.insert($0).inserted}
    }
}

struct PosterWarmup:View {
    @EnvironmentObject private var api:Service
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("downloads.wifi") private var wifi = false
    @State private var revision = 0
    var body:some View {
        Color.clear.frame(width:0,height:0)
            .onReceive(NotificationCenter.default.publisher(for:.cloudApplied)) { _ in revision += 1 }
            .task(id:"\(api.owner).\(api.network.revision).\(api.books.count).\(privacy).\(wifi).\(revision)",priority:.utility) {
                guard !privacy,api.online == true,!wifi || Shelf.shared.wireless else { return }
                do { try await Task.sleep(for:.milliseconds(600)) } catch { return }
                let urls = CachedLibrary.covers(api)
                await CoverCache.shared.warm(urls,maxRequests:Shelf.shared.wireless ? 120 : 12,wifi:wifi)
            }
    }
}
