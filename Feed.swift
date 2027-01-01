import SwiftUI

struct Bulletin:Identifiable,Codable {
    let id:Int
    let title:String
    let excerpt:String
    let date:Date?
    let slug:String
    var link:URL { URL(string:"https://ranobelib.me/ru/news/")!.appendingPathComponent(slug) }
    init?(_ row:Object) {
        guard let id = number(row["id"]),let slug = row["slug_url"] as? String,
              slug.hasPrefix("\(id)--"),!slug.contains("/"),let title = row["title"] as? String,
              (row["type"] as? Object)?["id"] as? String == "news" else { return nil }
        self.id = id
        self.slug = slug
        self.title = title
        excerpt = row["excerpt"] as? String ?? ""
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let created = row["created_at"] as? String ?? ""
        date = iso.date(from:created) ?? ISO8601DateFormatter().date(from:created)
    }
}

@MainActor final class BulletinStore:ObservableObject {
    @Published var entries = (try? JSONDecoder().decode([Bulletin].self,from:UserDefaults.standard.data(forKey:"site.news") ?? Data())) ?? []
    @Published var errorText:String?
    @Published var busy = false
    private var request = 0
    func refresh(_ api:Service) async {
        request += 1
        let token = request
        let revision = api.network.revision
        busy = false
        errorText = nil
        guard api.online == true else { return }
        busy = true
        defer { if token == request { busy = false } }
        do {
            let response = try await api.request("/news",query:["page":"1","type[]":"news"],auth:false)
            guard !Task.isCancelled,token == request,api.network.accepts(revision) else { return }
            var seen = Set<Int>()
            let items = (response["data"] as? [Object] ?? []).compactMap(Bulletin.init).filter{seen.insert($0.id).inserted}
            guard !items.isEmpty else { throw Problem("Пока нет новостей сайта.") }
            entries = items
            if !Privacy.isOn,let data = try? JSONEncoder().encode(items) {
                UserDefaults.standard.set(data,forKey:"site.news")
            }
        } catch {
            if !Task.isCancelled,token == request,api.network.accepts(revision) { errorText = api.explain(error) }
        }
    }
}

struct BulletinList:View {
    @EnvironmentObject private var api:Service
    @ObservedObject var store:BulletinStore
    var body:some View {
        AppList {
            if api.online == false { Label(ConnectionNotice.offline,systemImage:"wifi.slash").font(.footnote) }
            else if let problem = store.errorText {
                Text(problem)
                Button("Повторить") { Task { await store.refresh(api) } }
            } else if store.busy && store.entries.isEmpty { ProgressView() }
            ForEach(store.entries) { item in
                NavigationLink { BulletinDetail(item:item) } label: {
                    VStack(alignment:.leading,spacing:7) {
                        if let date = item.date { Text(date,style:.date).font(.caption).foregroundStyle(.tint) }
                        Text(item.title).font(.headline).foregroundStyle(.primary)
                        if !item.excerpt.isEmpty { Text(item.excerpt).lineLimit(5).font(.subheadline).foregroundStyle(.secondary) }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,6).contentShape(Rectangle())
                }
            }
        }.oledSurface().navigationTitle("Новости сайта")
        .refreshable { await store.refresh(api) }
        .task(id:api.network.revision) { if !store.busy { await store.refresh(api) } }
    }
}

extension TitleInfo {
    static func cached(_ id:String) -> TitleInfo? {
        guard let data = UserDefaults.standard.data(forKey:"title.card."+id) else { return nil }
        return try? JSONDecoder().decode(TitleInfo.self,from:data)
    }
    func save(_ id:String) {
        guard !Privacy.isOn, let data = try? JSONEncoder().encode(self), data.count < 65536 else { return }
        let d = UserDefaults.standard
        var recent = d.stringArray(forKey:"title.recentCards") ?? []
        recent.removeAll{$0 == id}
        recent.insert(id,at:0)
        while recent.count > 80 { d.removeObject(forKey:"title.card."+recent.removeLast()) }
        d.set(recent,forKey:"title.recentCards")
        d.set(data,forKey:"title.card."+id)
    }
    @MainActor static func fetch(_ api:Service,_ book:Book,forCard:Bool = false) async -> TitleInfo? {
        let ticket = api.network.revision
        guard api.network.accepts(ticket) else { return nil }
        let persist = !Privacy.isOn
        let path = "/manga/"+book.id
        let fields = ["summary","authors","genres","rate","releaseDate","chap_count","background"]
        let previous = cached(book.id)
        let response = try? await api.request(path,auth:false,fields:fields)
        guard !Task.isCancelled,api.network.accepts(ticket) else { return nil }
        var data = response?["data"] as? Object
        if data?["id"] == nil { data = nil }
        // Some titles omit fields in the public card. Keep the extra request
        // limited to an open detail screen, never a row in the main feed.
        var names = GenreNames.parse(data?["genres"])
        if names.isEmpty,forCard {
            let member = persist && !Privacy.isOn && api.user != nil
            let fallback = try? await api.request(path,auth:member,fields:["genres"])
            guard !Task.isCancelled,api.network.accepts(ticket) else { return nil }
            if let row = fallback?["data"] as? Object,row["id"] != nil {
                names = GenreNames.parse(row["genres"])
                if data == nil && previous == nil { data = row }
            }
        }
        if names.isEmpty { names = book.genreNames ?? GenreNames.parse(previous?.genres) }
        guard var info = data.map({ TitleInfo($0) }) ?? previous else { return nil }
        if !names.isEmpty { info.genres = names.joined(separator:" · ") }
        if persist && !Privacy.isOn { info.save(book.id) }
        return info
    }
}

private struct FeatureCard:View {
    let book:Book
    let focused:Bool
    @EnvironmentObject private var api:Service
    @AppStorage("accent") private var accent = Accent.standard
    @State private var info:TitleInfo?
    @State private var art:UIImage?
    private var caption:String {
        var items = [String]()
        if let rating = info?.rating ?? book.score { items.append("★ "+rating) }
        if let genres = info?.genres,!genres.isEmpty { items += genres.components(separatedBy:" · ").prefix(2) }
        if items.isEmpty,let kind = book.kind { items.append(kind) }
        return items.joined(separator:" · ")
    }
    var body:some View {
        ZStack(alignment:.bottomLeading) {
            GeometryReader { geo in
                Group {
                    if let art { Image(uiImage:art).resizable().scaledToFill() }
                    else { BookCover(url:book.cover).blur(radius:4).scaleEffect(1.05) }
                }.frame(width:geo.size.width,height:geo.size.height).clipped()
            }
            LinearGradient(colors:[.clear,.black.opacity(0.26),.black.opacity(0.92)],startPoint:.top,endPoint:.bottom)
            HStack(alignment:.bottom,spacing:12) {
                BookCover(url:book.cover).frame(width:82,height:120).clipShape(RoundedRectangle(cornerRadius:9))
                    .overlay(RoundedRectangle(cornerRadius:9).stroke(.white.opacity(0.18),lineWidth:1))
                VStack(alignment:.leading,spacing:5) {
                    Text(info?.status ?? book.state ?? "Топ месяца").font(.caption.bold())
                        .foregroundStyle(Accent.fill(accent)).shadow(color:.black,radius:3)
                    Text(book.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.8)
                    if !caption.isEmpty { Text(caption).font(.caption).foregroundStyle(.white.opacity(0.9)).lineLimit(2) }
                }.multilineTextAlignment(.leading)
            }.padding(14).padding(.bottom,12)
        }.clipShape(RoundedRectangle(cornerRadius:16,style:.continuous)).contentShape(Rectangle())
        .task(id:"\(book.id).\(focused).\(api.network.revision)") {
            info = TitleInfo.cached(book.id)
            guard focused else { return }
            if info == nil,api.online == true,let fresh = await TitleInfo.fetch(api,book) { info = fresh }
            guard !Task.isCancelled, let url = info?.banner, Pool.group(url) == .covers else { return }
            if let image = try? await Artwork.image(url,width:1000,coverOnline:api.online == true),!Task.isCancelled { art = image }
        }
    }
}
struct FeatureRail:View {
    let books:[Book]
    @Binding var selected:Book?
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var slot:Int? = 0
    @State private var idle = true
    @State private var visible = true
    private var slides:[Int] { books.count > 1 ? Array(-1...books.count) : Array(books.indices) }
    private func index(_ i:Int) -> Int { (i+books.count) % max(1,books.count) }
    private var auto:Bool { books.count > 1 && visible && idle && !reduced && !voiceOver && phase == .active && selected == nil }
    var body:some View {
        ScrollView(.horizontal) {
            HStack(spacing:0) {
                ForEach(slides,id:\.self) { i in
                    let book = books[index(i)]
                    Button { selected = book } label: {
                        FeatureCard(book:book,focused:index(slot ?? 0) == index(i)).id(book.id)
                    }.buttonStyle(.plain).padding(.horizontal,16).containerRelativeFrame(.horizontal).id(i)
                        .accessibilityHidden(!books.indices.contains(i))
                }
            }.scrollTargetLayout()
        }.scrollIndicators(.hidden).scrollTargetBehavior(.paging)
        .scrollPosition(id:$slot,anchor:.center)
        .scrollDisabled(books.count < 2)
        .frame(height:size.isAccessibilitySize ? 336 : 248)
        .overlay(alignment:.bottom) {
            HStack(spacing:5) {
                ForEach(books.indices,id:\.self) { i in
                    let current = index(slot ?? 0) == i
                    Capsule().fill(.white.opacity(current ? 1 : 0.46)).frame(width:current ? 15 : 5,height:5)
                }
            }.padding(.bottom,9).allowsHitTesting(false).accessibilityHidden(true)
        }
        .onScrollPhaseChange { _,new in
            idle = new == .idle
            if idle,let i = slot,!books.indices.contains(i) {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { slot = index(i) }
            }
        }
        .onScrollVisibilityChange(threshold:0.5) { visible = $0 }
        .onChange(of:books.map(\.id)) { _,_ in slot = 0 }
        .task(id:"\(auto).\(slot ?? 0).\(books.count)") {
            guard auto else { return }
            do { try await Task.sleep(for:.seconds(7)) } catch { return }
            guard auto,let i = slot,books.indices.contains(i) else { return }
            withAnimation(.easeInOut(duration:0.48)) { slot = i+1 }
        }
    }
}
