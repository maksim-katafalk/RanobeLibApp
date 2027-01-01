import SwiftUI

@MainActor private final class Discussion:ObservableObject {
    @Published var article:NewsBody?
    @Published var likes = NewsRating(nil)
    @Published var count = 0
    @Published var comments = [NewsComment]()
    @Published var closed = false
    @Published var ownArticle = false
    @Published var loaded = false
    @Published var busy = false
    @Published var sending = false
    @Published var errorText:String?
    @Published var commentError:String?
    @Published var actionError:String?
    @Published var nextPage:Int?
    private var revision = 0

    func read(_ api:Service,_ item:Bulletin) async {
        guard !sending else { return }
        revision += 1
        let ticket = revision
        let key = "news.body.\(item.id)"
        busy = false
        errorText = nil
        if article == nil,let data = UserDefaults.standard.data(forKey:key) {
            article = try? JSONDecoder().decode(NewsBody.self,from:data)
        }
        guard api.online == true else { return }
        busy = true
        defer { if ticket == revision { busy = false } }
        let authenticated = api.user != nil && !Privacy.isOn
        do {
            let response = try await api.request("/news/\(item.slug)",auth:authenticated)
            guard !Task.isCancelled,revision == ticket else { return }
            guard let raw = response["data"] as? Object,let story = NewsBody(raw,post:item.id) else {
                throw Problem("Не удалось прочитать публикацию.")
            }
            article = story
            loaded = true
            likes = NewsRating(raw["votes"])
            let author = number((raw["user"] as? Object)?["id"])
            ownArticle = author != nil && author == api.user
            count = number(raw["comments_count"]) ?? 0
            closed = raw["comments_closed"] as? Bool == true || (raw["metadata"] as? Object)?["comments"] as? String == "disabled"
            // Cache only the public article, never the discussion, votes or draft.
            if !Privacy.isOn,(raw["visible_for"] as? Object)?["id"] as? String == "all",
               let bytes = try? JSONEncoder().encode(story),bytes.count <= 200_000 {
                let defaults = UserDefaults.standard
                var keys = defaults.stringArray(forKey:"news.saved") ?? []
                keys.removeAll{$0 == key}
                keys.insert(key,at:0)
                while keys.count > 25 { defaults.removeObject(forKey:keys.removeLast()) }
                defaults.set(bytes,forKey:key)
                defaults.set(keys,forKey:"news.saved")
            }
            nextPage = nil
            commentError = nil
            if count > 0 { await fetchComments(api,item.id,page:1,ticket:ticket) }
            else { comments.removeAll() }
        } catch {
            if ticket == revision && !Task.isCancelled { errorText = api.explain(error) }
        }
    }

    private func fetchComments(_ api:Service,_ post:Int,page:Int,ticket:Int) async {
        commentError = nil
        do {
            let query = ["post_type":"post","post_id":String(post),"page":String(page)]
            let response = try await api.request("/comments",query:query,auth:api.user != nil && !Privacy.isOn)
            guard !Task.isCancelled,revision == ticket else { return }
            guard let data = response["data"] as? Object,let rows = NewsComment.thread(data) else {
                throw Problem("Не удалось прочитать обсуждение.")
            }
            var merged = page == 1 ? [] : comments
            var seen = Set(merged.map(\.id))
            merged.append(contentsOf:rows.filter{seen.insert($0.id).inserted})
            comments = merged
            let meta = response["meta"] as? Object
            nextPage = meta?["has_next_page"] as? Bool == true && !rows.isEmpty ? page+1 : nil
        } catch {
            if ticket == revision && !Task.isCancelled {
                commentError = api.explain(error)
                nextPage = page
            }
        }
    }

    func more(_ api:Service,_ post:Int) async {
        guard let page = nextPage,!busy,!sending else { return }
        let ticket = revision
        busy = true
        defer { if ticket == revision { busy = false } }
        await fetchComments(api,post,page:page,ticket:ticket)
    }

    private func canWrite(_ api:Service,_ account:Int?) -> Bool {
        loaded && errorText == nil && !sending && !busy && account != nil && account == api.user &&
            api.online == true && !Privacy.isOn
    }
    func vote(_ api:Service,_ account:Int?,post:Int,comment:Int?) async {
        guard canWrite(api,account) else { return }
        sending = true
        actionError = nil
        defer { sending = false }
        do {
            let path = comment.map{"/comments/\($0)/vote"} ?? "/news/\(post)/vote"
            let response = try await api.request(path,body:["vote":1])
            guard account == api.user,!Privacy.isOn else { return }
            if let comment {
                if let i = comments.firstIndex(where:{$0.id == comment}) { comments[i].likes.confirm(response) }
            } else { likes.confirm(response) }
        } catch { actionError = api.explain(error) }
    }
    func publish(_ api:Service,_ account:Int?,post:Int,text:String,reply:NewsComment?) async -> Bool {
        let clean = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard canWrite(api,account),!closed,!clean.isEmpty else { return false }
        sending = true
        actionError = nil
        defer { sending = false }
        do {
            let data = NewsComment.payload(clean,post:post,reply:reply)
            let response = try await api.request("/comments",body:data)
            guard account == api.user,!Privacy.isOn else { return true }
            guard let raw = response["data"] as? Object,let added = NewsComment(raw) else {
                actionError = "Сервер принял запрос. Обновите обсуждение, чтобы проверить публикацию."
                return true
            }
            if !comments.contains(where:{$0.id == added.id}) {
                let root = reply.map{$0.root ?? $0.id}
                let index = root.flatMap { parent in comments.lastIndex { $0.root == parent || $0.id == parent } }
                comments.insert(added,at:index.map{$0+1} ?? 0)
                count += 1
            }
            return true
        } catch {
            actionError = api.explain(error) + " Проверьте обсуждение перед повторной отправкой."
            return false
        }
    }
}

struct BulletinDetail:View {
    let item:Bulletin
    @EnvironmentObject private var api:Service
    @AppStorage("privateReading") private var incognito = false
    var body:some View {
        NewsReader(item:item,account:incognito ? nil : api.user,incognito:incognito)
            .id("\(item.id).\(api.user ?? 0).\(incognito)")
    }
}

private struct NewsReader:View {
    let item:Bulletin
    let account:Int?
    let incognito:Bool
    @EnvironmentObject private var api:Service
    @StateObject private var model = Discussion()
    @State private var draft = ""
    @State private var reply:NewsComment?
    @State private var revealed = Set<Int>()
    @FocusState private var typing:Bool
    @AppStorage("accent") private var accent = Accent.standard

    private var canAct:Bool {
        account != nil && !incognito && api.online == true && model.loaded &&
        !model.busy && !model.sending && model.errorText == nil
    }
    var body:some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:17) {
                if let date = item.date { Text(date,style:.date).font(.subheadline).foregroundStyle(.secondary) }
                Text(item.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                if api.online == false { Label(ConnectionNotice.offline,systemImage:"wifi.slash").foregroundStyle(.secondary) }
                if let problem = model.errorText {
                    Text(problem).font(.footnote)
                    Button("Повторить") { Task { await model.read(api,item) } }
                }
                if let article = model.article {
                    ForEach(article.blocks.indices,id:\.self) { i in block(article.blocks[i]) }
                } else {
                    Text(item.excerpt).foregroundStyle(.secondary)
                    if api.online == false { Text("Полный текст ещё не сохранён.").font(.footnote) }
                }
                if model.loaded { discussion }
                if model.busy { ProgressView().frame(maxWidth:.infinity) }
            }.padding(.horizontal,20).padding(.bottom,24)
        }
        .oledSurface(plain:true).navigationTitle("Новости сайта").navigationBarTitleDisplayMode(.inline).tint(Accent.color(accent))
        .toolbar { ToolbarItem(placement:.topBarTrailing) { ShareLink(item:item.link,subject:Text(item.title)) { AccentRow("Поделиться",systemImage:"square.and.arrow.up").labelStyle(.iconOnly) } } }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge:.bottom,spacing:0) {
            if model.loaded && !model.closed && account != nil && !incognito { composer }
        }
        .refreshable { await model.read(api,item) }
        .task(id:api.network.revision) { await model.read(api,item) }
        .alert("Обсуждение",isPresented:Binding(get:{model.actionError != nil},set:{if !$0 { model.actionError = nil }})) {
            Button("Закрыть",role:.cancel) {}
        } message: { Text(model.actionError ?? "") }
    }
    @ViewBuilder private func block(_ block:NewsBody.Block) -> some View {
        switch block {
        case let .prose(runs,heading):
            Text(formatted(runs)).font(heading ? .title3.bold() : .body).lineSpacing(3).textSelection(.enabled)
        case let .image(url):
            NewsImage(url:url).id(url)
        case let .unsupported(label):
            WebLink(label,destination:item.link).font(.footnote)
        }
    }
    private func formatted(_ runs:[NewsBody.Run]) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            var style:InlinePresentationIntent = []
            if run.bold { style.insert(.stronglyEmphasized) }
            if run.italic { style.insert(.emphasized) }
            part.inlinePresentationIntent = style
            if let url = run.link { part.link = url }
            result.append(part)
        }
        return result
    }
    @ViewBuilder private var discussion:some View {
        HStack(spacing:18) {
            vote(model.likes,id:nil,own:model.ownArticle)
            Label("\(model.count)",systemImage:"bubble.left")
            Spacer()
            if model.sending { ProgressView() }
        }.font(.subheadline.weight(.medium))
        Divider()
        Text("Комментарии").font(.title3.bold()).accessibilityAddTraits(.isHeader)
        if incognito { Text("В приватном режиме доступно только чтение.").font(.footnote).foregroundStyle(.secondary) }
        else if account == nil { SignIn() }
        if model.closed { Text("Обсуждение закрыто.").font(.footnote).foregroundStyle(.secondary) }
        if model.count == 0 && !model.closed { Text("Комментариев пока нет.").foregroundStyle(.secondary) }
        ForEach(model.comments) { comment in
            commentRow(comment)
        }
        if let message = model.commentError { Text(message).font(.footnote).foregroundStyle(.secondary) }
        if model.nextPage != nil && !model.busy {
            AccentButton(model.commentError == nil ? "Показать ещё" : "Повторить загрузку") {
                Task { await model.more(api,item.id) }
            }.disabled(model.sending || api.online != true)
        }
    }
    private func vote(_ rating:NewsRating,id:Int?,own:Bool) -> some View {
        Button {
            Task { await model.vote(api,account,post:item.id,comment:id) }
        } label: {
            Label("\(rating.count)",systemImage:rating.mine ? "heart.fill" : "heart")
                .foregroundStyle(rating.mine ? Accent.color(accent) : Color.secondary)
                .frame(minHeight:38)
        }.buttonStyle(.plain).disabled(!canAct || own)
            .accessibilityLabel(rating.mine ? "Убрать лайк" : "Поставить лайк")
            .accessibilityValue(String(rating.count))
    }
    private func commentRow(_ row:NewsComment) -> some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(alignment:.firstTextBaseline) {
                Text(row.name).font(.subheadline.bold()).lineLimit(2)
                if let date = row.date { Text(date,style:.relative).font(.caption).foregroundStyle(.secondary) }
            }
            if let parent = row.parent,let target = model.comments.first(where:{$0.id == parent}) {
                Label(target.name,systemImage:"arrowshape.turn.up.left").font(.caption).foregroundStyle(.secondary)
            }
            if row.spoiler && !revealed.contains(row.id) {
                AccentButton("Показать спойлер") { revealed.insert(row.id) }
            } else { Text(row.text).font(.callout).textSelection(.enabled) }
            HStack(spacing:18) {
                vote(row.likes,id:row.id,own:row.author == account)
                if !model.closed && account != nil {
                    AccentButton("Ответить") { reply = row; typing = true }.disabled(!canAct)
                }
            }.font(.footnote.weight(.medium))
            Divider()
        }.padding(.leading,row.root == nil ? 0 : 20)
    }
    private var composer:some View {
        VStack(alignment:.leading,spacing:8) {
            if let reply {
                HStack {
                    Label("Ответ для \(reply.name)",systemImage:"arrowshape.turn.up.left").lineLimit(1)
                    Spacer()
                    AccentButton("Отмена") { self.reply = nil }.disabled(model.sending)
                }.font(.footnote)
            }
            HStack(alignment:.bottom,spacing:12) {
                TextField("Комментарий",text:$draft,axis:.vertical).appInput("ranobelib.input.comment").lineLimit(1...5)
                    .focused($typing).disabled(model.sending)
                    .padding(.horizontal,14).padding(.vertical,10)
                    .background(Color.primary.opacity(0.08),in:RoundedRectangle(cornerRadius:20))
                Button {
                    Task {
                        if await model.publish(api,account,post:item.id,text:draft,reply:reply) {
                            draft = ""
                            reply = nil
                            typing = false
                        }
                    }
                } label: { Image(systemName:"arrow.up.circle.fill").actionForeground().font(.system(size:34)).frame(width:44,height:44) }
                    .disabled(!canAct || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Отправить комментарий")
            }
        }.padding(.horizontal).padding(.vertical,9).appPanel(.bar)
    }
}

private struct NewsImage:View {
    let url:URL
    @EnvironmentObject private var api:Service
    @State private var picture:UIImage?
    @State private var failed = false
    @State private var retry = 0
    var body:some View {
        Group {
            if let picture { Image(uiImage:picture).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius:14)) }
            else if failed && api.online == true { AccentButton("Повторить загрузку изображения") { retry += 1 }.font(.footnote) }
            else if api.online == true { ProgressView().frame(maxWidth:.infinity,minHeight:90) }
        }.task(id:"\(retry).\(api.network.revision)") {
            guard picture == nil,api.online == true else { return }
            failed = false
            do { picture = try await Artwork.image(url,width:1400) }
            catch { if !Task.isCancelled { failed = true } }
        }
    }
}
