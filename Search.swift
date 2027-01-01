import SwiftUI

private struct SearchHit:Identifiable {
    let book:Book
    let caption:String
    var id:String { book.id }
    init?(_ media:Object) {
        guard let entry = Book(["media":media]) else { return nil }
        book = entry
        caption = SearchText.caption(media)
    }
}

private struct SearchPage {
    let hits:[SearchHit]
    let hasMore:Bool
}

private extension Service {
    func matches(_ text:String, page:Int, filters:CatalogFilters) async throws -> SearchPage {
        var query = ["site_id[]":"3","page":String(page)]
        if !text.isEmpty { query["q"] = text }
        let reply = try await request("/manga",query:query,auth:false,extra:filters.items)
        guard let rows = reply["data"] as? [Object] else { throw Problem("Не удалось прочитать результаты поиска.") }
        let sorted = SearchText.ranked(rows,query:text)
        var ids = Set<String>()
        let hits = sorted.compactMap(SearchHit.init).filter{ids.insert($0.id).inserted}
        let next = (reply["links"] as? Object)?["next"] as? String
        return SearchPage(hits:hits,hasMore:!hits.isEmpty && !(next ?? "").isEmpty)
    }
}

private struct SearchPoster:View {
    @Environment(\.appOLED) private var oled
    let hit:SearchHit
    @ScaledMetric(relativeTo:.caption) private var titleSize:CGFloat = 12.5
    @ScaledMetric(relativeTo:.caption2) private var detailSize:CGFloat = 11
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            (oled ? Color.black : Color(uiColor:.secondarySystemBackground))
                .aspectRatio(SearchLayout.ratio,contentMode:.fit)
                .overlay { BookCover(url:hit.book.cover) }
                .clipShape(RoundedRectangle(cornerRadius:10,style:.continuous))
                .overlay(RoundedRectangle(cornerRadius:10,style:.continuous).strokeBorder(.primary.opacity(0.09),lineWidth:0.7))
                .accessibilityHidden(true)
            Text(verbatim:hit.book.title)
                .font(.system(size:titleSize,weight:.semibold))
                .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                .foregroundStyle(Color.primary).padding(.top,7)
            if !hit.caption.isEmpty {
                Text(verbatim:hit.caption)
                    .font(.system(size:detailSize)).foregroundStyle(Color.secondary)
                    .lineLimit(1).padding(.top,1)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth:.infinity,alignment:.topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children:.combine)
    }
}

// Only an actual left-edge pan can return to the search field. Ordinary vertical
// scrolling and horizontal gestures over the results are left untouched.
private struct SearchBackGesture:UIGestureRecognizerRepresentable {
    let enabled:Bool
    let update:(UIGestureRecognizer.State,CGPoint,CGFloat)->Void
    func makeUIGestureRecognizer(context:Context) -> UIScreenEdgePanGestureRecognizer {
        let recognizer = UIScreenEdgePanGestureRecognizer()
        recognizer.edges = .left
        recognizer.isEnabled = enabled
        return recognizer
    }
    func updateUIGestureRecognizer(_ recognizer:UIScreenEdgePanGestureRecognizer,context:Context) {
        if recognizer.isEnabled != enabled { recognizer.isEnabled = enabled }
    }
    func handleUIGestureRecognizerAction(_ recognizer:UIScreenEdgePanGestureRecognizer,context:Context) {
        update(recognizer.state,recognizer.translation(in:nil),recognizer.velocity(in:nil).x)
    }
}

// Keep the results and their ScrollView alive until the slide has finished.
// Only this wrapper tracks the finger, so moving it never rebuilds the grid.
private struct SearchBackTransition<Preview:View>:ViewModifier {
    let request:CatalogQuery
    let preview:Preview
    let close:()->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appOLED) private var oled
    private enum Phase:Equatable { case idle, dragging, settling(UUID) }
    @State private var phase = Phase.idle
    @State private var progress:CGFloat = 0

    func body(content:Content) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack {
                if phase != .idle {
                    preview
                        .offset(x:reduceMotion ? 0 : -width*0.22*(1-progress))
                        .overlay(Color.black.opacity(reduceMotion ? 0 : 0.12*Double(1-progress)))
                        .allowsHitTesting(false).accessibilityHidden(true)
                        .transition(.identity)
                }
                content
                    .background(oled ? Color.black : Color(uiColor:.systemBackground))
                    .offset(x:reduceMotion ? 0 : width*progress)
                    .opacity(reduceMotion ? Double(1-progress) : 1)
            }
            .contentShape(Rectangle())
            .gesture(SearchBackGesture(enabled:!request.empty) { state,delta,velocity in
                guard !request.empty, width > 0 else { return }
                switch state {
                case .began:
                    guard phase == .idle else { return }
                    phase = .dragging
                    fallthrough
                case .changed:
                    guard phase == .dragging else { return }
                    progress = SearchSwipe.progress(delta.x,width:width)
                case .ended, .cancelled, .failed:
                    guard phase == .dragging else { return }
                    let finish = state == .ended && SearchSwipe.shouldFinish(delta,velocity:velocity,width:width)
                    settle(finish:finish,velocity:velocity,width:width)
                default: break
                }
            })
        }
        .onChange(of:request) { _,_ in reset() }
        .onDisappear { reset() }
    }

    private func settle(finish:Bool,velocity:CGFloat,width:CGFloat) {
        let id = UUID()
        phase = .settling(id)
        let target:CGFloat = finish ? 1 : 0
        let distance = (target-progress)*width
        let speed = abs(distance) < 1 ? 0 : min(12,max(0,velocity/distance))
        let animation:Animation = reduceMotion ? .easeOut(duration:0.14)
            : .interpolatingSpring(mass:1,stiffness:380,damping:39,initialVelocity:Double(speed))
        withAnimation(animation,completionCriteria:.removed) {
            progress = target
        } completion: {
            guard phase == .settling(id) else { return }
            reset()
            if finish { close() }
        }
    }

    private func reset() {
        guard phase != .idle else { return }
        phase = .idle
        progress = 0
    }
}

struct CatalogSearch:View {
    let resetID:Int
    private func startNewSearch() {
        query = ""
        filters = CatalogFilters()
        hits = []
        suggested = nil
        errorText = nil
        loading = false
        nextPage = nil
        pageFailure = false
        loadedQuery = nil
        focused = true
    }
    private func backFromResults() {
        guard !request.empty else { return }
        startNewSearch()
    }

    @EnvironmentObject private var api:Service
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("searchList") private var rows = false
    @FocusState private var focused:Bool
    @AppStorage("searchColumns") private var columns = 3
    @State private var query = ""
    @State private var hits:[SearchHit] = []
    @State private var selected:Book?
    @State private var loading = false
    @State private var errorText:String?
    @State private var suggested:String?
    @State private var retry = 0
    private struct SearchTaskID:Hashable { let key:CatalogQuery; let retry:Int }
    @State private var nextPage:Int?
    @State private var pageFailure = false
    @State private var filters = CatalogFilters()
    @State private var filtering = false
    @State private var loadedQuery:CatalogQuery?
    private var request:CatalogQuery { CatalogQuery(phrase:phrase,filters:filters) }
    private var phrase:String { SearchText.trim(query) }
    private var list:Bool { rows || typeSize.isAccessibilitySize }
    private var compact:Bool { !focused && !phrase.isEmpty }

    var body:some View {
        VStack(spacing:0) {
            header()
            if filters.count > 0 {
                HStack {
                    AccentButton("Фильтры · \(filters.count)") { focused = false; filtering = true }
                    Spacer()
                    AccentButton("Сбросить") { filters = CatalogFilters() }
                }.font(.subheadline.weight(.medium)).padding(.horizontal,20).frame(minHeight:40)
            }
            GeometryReader { proxy in
                let layout = SearchLayout(width:proxy.size.width,list:rows,accessibility:typeSize.isAccessibilitySize,columns:columns)
                results(layout)
            }
        }
        .modifier(SearchBackTransition(request:request,preview:searchStart,close:backFromResults))
        .oledSurface(plain:true)
        .accessibilityAction(.escape) { backFromResults() }
        .onChange(of:resetID) { _,_ in startNewSearch() }
        .onDisappear { focused = false }
        .onChange(of:api.network.revision) { _,_ in
            if api.online == true {
                if errorText != nil || loading { retry += 1 }
                pageFailure = false
            }
        }
        .task(id:SearchTaskID(key:request,retry:retry)) { await search(request) }
        .sheet(isPresented:$filtering) { FilterSheet(draft:filters) { filters = $0 } }
        .onAppear { if request.empty { focused = true } }
        .sheet(item:$selected) { Contents(book:$0) }
    }

    private var emptyResults:some View {
        ContentUnavailableView("Поиск по RanobeLib",systemImage:"magnifyingglass",description:Text("Введите часть названия или выберите жанр в фильтрах"))
    }
    private var searchStart:some View {
        VStack(spacing:0) {
            header(preview:true)
            emptyResults.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }
    private func filterButton(preview:Bool = false) -> some View {
        Button {
            focused = false
            filtering = true
        } label: {
            Image(systemName:!preview && filters.count > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle").actionForeground()
                .font(.title2).frame(width:44,height:44).contentShape(Rectangle())
        }.accessibilityLabel("Фильтры").accessibilityValue("Выбрано \(filters.count)")
    }
    private func header(preview:Bool = false) -> some View {
        let compact = !preview && self.compact
        return ZStack {
            HStack(spacing:8) {
                HStack(spacing:8) {
                    Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                    if preview {
                        Text("Название или его часть").lineLimit(1)
                            .foregroundStyle(Color(uiColor:.placeholderText))
                            .frame(maxWidth:.infinity,alignment:.leading)
                    } else {
                        TextField("Название или его часть",text:$query).appInput("ranobelib.input.catalog")
                            .focused($focused)
                            .submitLabel(.search)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { focused = false }
                    }
                    if !preview && !query.isEmpty {
                        Button { query = ""; focused = true } label: {
                            Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                        }.accessibilityLabel("Очистить запрос")
                    }
                }
                .padding(.horizontal,13).frame(minHeight:42)
                .appPanel(.thinMaterial,in:Capsule())
                filterButton(preview:preview)
                Menu {
                    Picker("Отображение поиска",selection:Binding(get:{rows ? 1 : columns},set:{ n in
                        if n != 1 { columns = n }
                        rows = n == 1
                    })) {
                        Text("2 столбца").tag(2)
                        Text("3 столбца").tag(3)
                        Text("Список").tag(1)
                    }
                } label: {
                    Image(systemName:rows ? "list.bullet" : (columns == 2 ? "square.grid.2x2" : "square.grid.3x3")).actionForeground()
                        .font(.system(size:18,weight:.medium)).frame(width:44,height:44)
                }.accessibilityLabel("Отображение поиска")
            }
            .opacity(compact ? 0 : 1)
            .allowsHitTesting(!compact)
            .accessibilityHidden(compact)
            if compact {
                Button { focused = true } label: {
                    Text(verbatim:phrase).font(.system(.subheadline,weight:.semibold))
                        .lineLimit(1).foregroundStyle(Color.primary)
                        .frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                }.padding(.horizontal,50).accessibilityHint("Изменить запрос")
                HStack {
                    Button(action:startNewSearch) {
                        Image(systemName:"chevron.left").font(.system(size:18,weight:.semibold))
                            .foregroundStyle(.tint).frame(width:40,height:40)
                            .appPanel(.thinMaterial,in:Circle())
                            .overlay(Circle().strokeBorder(.primary.opacity(0.13),lineWidth:0.7))
                            .frame(width:44,height:44)
                    }.accessibilityLabel("К новому поиску")
                    Spacer()
                    filterButton()
                }
            }
        }
        .padding(.horizontal,16).padding(.bottom,5)
    }

    private func results(_ layout:SearchLayout) -> some View {
        ScrollView {
            if let suggested, !loading {
                Text("Похожие результаты по запросу «\(suggested)»")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.top,4)
            }
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(minimum:0),spacing:layout.gap,alignment:.topLeading),count:layout.count),
                      alignment:.leading,spacing:list ? 16 : 11) {
                ForEach(hits) { hit in
                    Button { focused = false; selected = hit.book } label: {
                        if list { BookLine(book:hit.book,detail:hit.caption) }
                        else { SearchPoster(hit:hit) }
                    }.buttonStyle(.plain)
                }
                if let page = nextPage, loadedQuery == request, !loading {
                    if pageFailure {
                        Button("Повторить") { pageFailure = false }.font(.caption).frame(height:44)
                    } else {
                        ProgressView().frame(maxWidth:.infinity,minHeight:48)
                            .task(id:"\(phrase).\(page)") { await append(page,key:request) }
                    }
                }
            }
            .padding(.horizontal,layout.inset)
            .padding(.top,10).padding(.bottom,24)
        }
        .id(request)
        .scrollDismissesKeyboard(.immediately)
        .onScrollPhaseChange { _,phase in
            if phase == .interacting && !phrase.isEmpty { focused = false }
        }
        .overlay {
            if request.empty {
                emptyResults
            } else if loading || loadedQuery != request {
                ProgressView()
            } else if let errorText {
                ContentUnavailableView { Label("Поиск недоступен",systemImage:"wifi.exclamationmark") } description: { Text(errorText) } actions: { Button("Повторить") { retry += 1 } }
            } else if hits.isEmpty {
                ContentUnavailableView("Ничего не найдено",systemImage:"magnifyingglass",description:Text("Попробуйте изменить запрос или фильтры"))
            }
        }
    }

    private func search(_ key:CatalogQuery) async {
        let term = key.phrase
        if loadedQuery == key, !hits.isEmpty, !loading { return }
        loading = !key.empty
        errorText = nil
        hits = []
        suggested = nil
        nextPage = nil
        pageFailure = false
        guard !key.empty else { loadedQuery = key; return }
        do {
            try await Task.sleep(for:.milliseconds(240))
            var answer = try await api.matches(term,page:1,filters:key.filters)
            var hint:String?
            if answer.hits.isEmpty && term.count >= 4 {
                let parts = term.split(separator:" ")
                let shorter = parts.count > 1 ? parts.dropLast().joined(separator:" ") : String(term.dropLast())
                try Task.checkCancellation()
                answer = try await api.matches(shorter,page:1,filters:key.filters)
                if !answer.hits.isEmpty { hint = shorter }
            }
            try Task.checkCancellation()
            guard key == request else { return }
            hits = answer.hits
            suggested = hint
            nextPage = answer.hasMore ? 2 : nil
        } catch {
            guard !Task.isCancelled, key == request else { return }
            errorText = api.explain(error)
        }
        loadedQuery = key
        loading = false
    }

    private func append(_ page:Int,key:CatalogQuery) async {
        do {
            let answer = try await api.matches(suggested ?? key.phrase,page:page,filters:key.filters)
            try Task.checkCancellation()
            guard loadedQuery == key, key == request, nextPage == page else { return }
            let seen = Set(hits.map(\.id))
            let incoming = answer.hits.filter{!seen.contains($0.id)}
            hits.append(contentsOf:incoming)
            nextPage = answer.hasMore && !incoming.isEmpty ? page+1 : nil
        } catch {
            if !Task.isCancelled, key == request, nextPage == page { pageFailure = true }
        }
    }
}

private struct FilterSheet:View {
    @State var draft:CatalogFilters
    let apply:(CatalogFilters)->Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var api:Service
    @AppStorage("accent") private var accent = Accent.standard
    @State private var find = ""
    // Fallback catalogue when the constants endpoint is unavailable.
    @State private var genres:[(Int,String)] = [(32,"Арт"), (91,"Безумие"), (34,"Боевик"), (36,"Вампиры"), (89,"Военное"), (37,"Гарем"), (38,"Гендерная интрига"), (39,"Героическое фэнтези"), (81,"Демоны"), (40,"Детектив"), (41,"Дзёсэй"), (43,"Драма"), (44,"Игра"), (79,"Исекай"), (45,"История"), (46,"Киберпанк"), (76,"Кодомо"), (47,"Комедия"), (83,"Космос"), (85,"Магия"), (48,"Махо-сёдзё"), (90,"Машины"), (49,"Меха"), (50,"Мистика"), (80,"Музыка"), (51,"Научная фантастика"), (77,"Омегаверс"), (86,"Пародия"), (52,"Повседневность"), (82,"Полиция"), (53,"Постапокалиптика"), (54,"Приключения"), (55,"Психология"), (56,"Романтика"), (57,"Самурайский боевик"), (58,"Сверхъестественное"), (59,"Сёдзё"), (61,"Сёнэн"), (63,"Спорт"), (87,"Супер сила"), (64,"Сэйнэн"), (65,"Трагедия"), (66,"Триллер"), (67,"Ужасы"), (68,"Фантастика"), (69,"Фэнтези"), (70,"Школа"), (71,"Эротика"), (72,"Этти")]
    @State private var types:[(Int,String)] = [(1,"Манга"), (4,"OEL-манга"), (5,"Манхва"), (6,"Маньхуа"), (8,"Руманга"), (9,"Комикс")]
    @State private var status:[(Int,String)] = [(1,"Онгоинг"), (2,"Завершён"), (3,"Анонс"), (4,"Приостановлен"), (5,"Выпуск прекращён")]

    private func choices(_ values:[(Int,String)],_ selection:Binding<Set<Int>>) -> some View {
        ForEach(values,id:\.0) { item in
            let checked = selection.wrappedValue.contains(item.0)
            Button {
                var value = selection.wrappedValue
                if !value.insert(item.0).inserted { value.remove(item.0) }
                selection.wrappedValue = value
            } label: {
                HStack {
                    Text(item.1).foregroundStyle(checked ? Accent.color(accent) : Color.primary)
                    Spacer()
                    Image(systemName:checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(checked ? Accent.color(accent) : Color.secondary)
                }.contentShape(Rectangle())
            }.accessibilityAddTraits(checked ? .isSelected : [])
        }
    }
    var body:some View {
        NavigationStack {
            AppList {
                if find.isEmpty {
                    Section {
                        DisclosureGroup("Тип тайтла · \(draft.types.count)") { choices(types,$draft.types) }
                        DisclosureGroup("Статус · \(draft.status.count)") { choices(status,$draft.status) }
                    }
                }
                Section("Жанры · \(draft.genres.count)") {
                    if draft.genres.count > 1 {
                        AccentSegments("Совпадение",selection:$draft.anyGenre,items:[("Все выбранные",false),("Любой",true)])
                    }
                    choices(genres.filter{find.isEmpty || $0.1.localizedCaseInsensitiveContains(find)},$draft.genres)
                }
            }
            .oledSurface().navigationTitle("Фильтры").navigationBarTitleDisplayMode(.inline)
            .searchable(text:$find,prompt:"Найти жанр")
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { AccentButton("Отмена") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("Сбросить") { draft = CatalogFilters(); find = "" } }
            }
            .safeAreaInset(edge:.bottom) {
                Button { apply(draft); dismiss() } label: {
                    Text(draft.count == 0 ? "Применить" : "Применить · \(draft.count)")
                        .font(.headline).frame(maxWidth:.infinity,minHeight:36)
                }.buttonStyle(.borderedProminent).tint(Accent.fill(accent)).foregroundStyle(Accent.ink(accent)).padding().appPanel(.bar)
            }
            .task {
                guard let response = try? await api.request("/constants",auth:false,fields:["genres","types","status"]),
                      let data = response["data"] as? Object else { return }
                func options(_ key:String,_ fallback:[(Int,String)]) -> [(Int,String)] {
                    let values:[(Int,String)] = (data[key] as? [Object] ?? []).compactMap { row in
                        guard let id = number(row["id"]), let name = (row["name"] ?? row["label"]) as? String,
                              (row["site_ids"] as? [Int] ?? [3]).contains(3) else { return nil }
                        return (id,name)
                    }
                    return values.isEmpty ? fallback : values
                }
                genres = options("genres",genres)
                types = options("types",types)
                status = options("status",status)
            }
        }
    }
}
