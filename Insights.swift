import SwiftUI
import Charts

@MainActor final class ReadingMeter:ObservableObject {
    private var account:Int?
    private var log = ActivityData()
    private var chapter = 0
    private var page = 0
    private var book = ""
    private var last:TimeInterval?
    private var touch:TimeInterval = 0
    private var fraction = 0.0
    private var dirty = false
    private static func path(_ owner:Int) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("reading-\(owner).json")
    }
    static func read(_ owner:Int) -> ActivityData {
        guard !Privacy.isOn,let data = try? Data(contentsOf:path(owner)) else { return ActivityData() }
        return (try? JSONDecoder().decode(ActivityData.self,from:data)) ?? ActivityData()
    }
    static func importFile(_ file:ReadingArchive,owner:Int,origin:String) throws -> ActivityData {
        guard !Privacy.isOn else { throw ReadingArchive.Invalid.invalid }
        let target = path(owner)
        let manager = FileManager.default
        let local = manager.fileExists(atPath:target.path) ? try JSONDecoder().decode(ActivityData.self,from:Data(contentsOf:target)) : ActivityData()
        let merged = try file.merged(into:local,owner:owner,origin:origin)
        try replace(merged,owner:owner)
        return merged
    }
    static func replace(_ merged:ActivityData,owner:Int) throws {
        guard !Privacy.isOn else { throw ReadingArchive.Invalid.invalid }
        var target = path(owner)
        try FileManager.default.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(merged).write(to:target,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
    static func clear(_ owner:Int) throws {
        let p = path(owner)
        if FileManager.default.fileExists(atPath:p.path) { try FileManager.default.removeItem(at:p) }
    }
    private func save() {
        guard let account, dirty, !Privacy.isOn else { return }
        var file = Self.path(account)
        do {
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONEncoder().encode(log).write(to:file,options:.atomic)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
            dirty = false
        } catch { dirty = true }
    }
    private func accrue(_ now:TimeInterval) {
        guard let last, !Privacy.isOn else { return }
        fraction += max(0,min(now,touch+120)-last)
        self.last = now
        let elapsed = Int(fraction)
        if elapsed > 0 {
            fraction -= Double(elapsed)
            log.record(Date(),book:book,chapter:chapter,page:page,seconds:elapsed)
            dirty = true
        }
    }
    func observe(_ owner:Int,_ slug:String,_ spot:Spot) {
        guard !Privacy.isOn,let id = spot.leaf else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let moved = page != id || chapter != spot.item || last == nil
        if !moved { touch = now; return }
        accrue(now)
        if owner != account {
            save()
            account = owner
            log = Self.read(owner)
        }
        page = id; book = slug; chapter = spot.item
        last = now; touch = now
        log.record(Date(),book:slug,chapter:chapter,page:page)
        dirty = true
    }
    func tick() { accrue(ProcessInfo.processInfo.systemUptime); save() }
    func pause() { accrue(ProcessInfo.processInfo.systemUptime); last = nil }
    func stop() { tick(); last = nil }
}

struct InsightsView:View {
    @EnvironmentObject private var api:Service
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("privateReading") private var privacy = false
    @State private var log = ActivityData()
    @State private var today = Date()
    @State private var year = ActivityData.calendar.component(.year,from:Date())
    @State private var confirm = false
    @State private var error = false
    @State private var selectedDay:Date?
    private var tint:Color { Accent.color(accent) }
    private let names = ["Янв","Фев","Мар","Апр","Май","Июн","Июл","Авг","Сен","Окт","Ноя","Дек"]
    private var years:[Int] {
        Array(Set(log.days.keys.map{$0/10000}+[ActivityData.calendar.component(.year,from:today)])).sorted(by:>)
    }
    func tile(_ amount:String,_ label:String) -> some View {
        VStack(spacing:4) {
            Text(amount).font(.system(size:31,weight:.bold,design:.rounded)).minimumScaleFactor(0.45).lineLimit(1)
            Text(label).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }.padding(9).frame(maxWidth:.infinity,minHeight:98).appCard(13)
    }
    func calendarView() -> some View {
        let weekday = ActivityData.calendar.component(.weekday,from:today)
        let start = ActivityData.shift(today,-21*7-(weekday+5)%7)
        return VStack(alignment:.leading,spacing:9) {
            HStack(spacing:0) {
                ForEach(0..<5,id:\.self) { i in
                    let date = ActivityData.calendar.date(byAdding:.month,value:i-4,to:today) ?? today
                    Text(names[ActivityData.calendar.component(.month,from:date)-1]).font(.caption2).frame(maxWidth:.infinity)
                }
            }
            HStack(alignment:.top,spacing:2) {
                ForEach(0..<22,id:\.self) { week in
                    VStack(spacing:2) {
                        ForEach(0..<7,id:\.self) { i in
                            let day = ActivityData.shift(start,week*7+i)
                            let entry = log.days[ActivityData.key(day)]
                            let count = entry?.pages.count ?? 0
                            let shade = min(1.0,0.3 + sqrt(Double(count))/10)
                            let future = ActivityData.key(day) > ActivityData.key(today)
                            RoundedRectangle(cornerRadius:2)
                                .fill(future ? Color.clear : count == 0 ? Color(uiColor:.systemFill) : tint.opacity(shade))
                                .aspectRatio(1,contentMode:.fit)
                                .onTapGesture { if !future { selectedDay = day } }
                                .accessibilityLabel(day.formatted(date:.long,time:.omitted) + ", страниц \(count)")
                        }
                    }
                }
            }
            if let date = selectedDay {
                let item = log.days[ActivityData.key(date)] ?? ActivityDay()
                Text("\(date.formatted(date:.abbreviated,time:.omitted)) · Глав \(item.chapters.count) · Страниц \(item.pages.count)").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).appCard(13)
    }
    func timeline(_ totals:ActivityDay) -> some View {
        let counts = log.months(year:year)
        return HStack(spacing:14) {
            VStack(alignment:.leading,spacing:3) {
                Text(String(totals.chapters.count)).font(.system(size:46,weight:.bold,design:.rounded)).minimumScaleFactor(0.42).lineLimit(1)
                Text("Глав").font(.headline)
            }.frame(width:83,alignment:.leading)
            Chart {
                ForEach(counts.indices,id:\.self) { i in
                    BarMark(x:.value("Месяц",Double(i)),y:.value("Главы",counts[i]),width:.fixed(4))
                        .cornerRadius(2).foregroundStyle(tint)
                        .accessibilityLabel(Text(names[i]))
                }
            }
            .chartXScale(domain:-0.5...11.5)
            .chartYScale(domain:0...max(4,counts.max() ?? 0))
            .chartXAxis {
                AxisMarks(values:(0..<12).map { Double($0) }) { value in
                    AxisValueLabel { if let i = value.as(Double.self),names.indices.contains(Int(i)) { Text(String(names[Int(i)].prefix(1))).font(.system(size:9)) } }
                }
            }
            .chartYAxis { AxisMarks(values:.automatic(desiredCount:3)) }
        }.frame(height:86).padding(13).appCard(13)
    }
    private func statsRow(_ name:String,_ symbol:String) -> some View {
        HStack(spacing:12) {
            Image(systemName:symbol).frame(width:24)
            Text(name)
            Spacer(minLength:6)
            Image(systemName:"chevron.right").font(.footnote.weight(.semibold))
        }.font(.body).actionForeground().padding(.horizontal,16).padding(.vertical,8)
            .frame(minHeight:54).appCard(13)
            .contentShape(Rectangle())
    }
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:9) {
                if privacy {
                    ContentUnavailableView("Приватный режим",systemImage:"eye.slash",description:Text("Локальная статистика скрыта и не пополняется."))
                } else {
                    let streak = log.streak(today)
                    let totals = log.totals(year:year)
                    Text("Дни чтения подряд").font(.headline).foregroundStyle(.secondary)
                    HStack(spacing:8) { tile(String(streak.current),"Сейчас"); tile(String(streak.best),"Рекорд") }
                    calendarView()
                    HStack {
                        Text("Моя статистика").font(.headline).foregroundStyle(.secondary)
                        Spacer()
                        Menu {
                            Picker("Год",selection:$year) { ForEach(years,id:\.self){ y in Text(String(y)).tag(y) } }
                        } label: { Text(String(year)).foregroundStyle(tint); Image(systemName:"chevron.down").foregroundStyle(tint) }
                    }.padding(.top,12)
                    timeline(totals)
                    HStack(spacing:8) {
                        tile(String(totals.pages.count),"Страниц")
                        tile(String(totals.books.count),"Тайтлов")
                        tile(totals.seconds < 3600 ? String(totals.seconds/60) : String(format:"%.1f",Double(totals.seconds)/3600),totals.seconds < 3600 ? "Минут" : "Часов")
                    }
                    Text("Учитываются открытые главы и страницы с версии 0.4.0. Повторные просмотры за год не дублируются. Время чтения приостанавливается через две минуты без действий.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.vertical,6)
                }
                if !privacy {
                    NavigationLink { TransferStats(owner:api.owner,log:$log).id(api.owner) } label: {
                        statsRow("Перенос статистики","arrow.left.arrow.right")
                    }.buttonStyle(.plain)
                    Text("Перенос через файл пригодится для разовой копии или переноса без Google Drive. Если синхронизация уже включена, вручную переносить данные не нужно.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal,4).padding(.bottom,5)
                }
                if let uid = api.user {
                    NavigationLink { StatisticsView(uid:uid) } label: {
                        statsRow("Статистика RanobeLib","chart.bar")
                    }.buttonStyle(.plain)
                    Text("Здесь показана статистика с сайта RanobeLib. Она может отличаться от подсчётов приложения.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal,4)
                }
                if !privacy && !log.days.isEmpty {
                    Button("Очистить локальную статистику",role:.destructive) { confirm = true }.font(.footnote).padding(.vertical,14)
                }
            }.frame(maxWidth:580).padding(.horizontal,15).padding(.vertical,12)
        }.oledSurface(plain:true).navigationTitle("Статистика").navigationBarTitleDisplayMode(.inline)
        .onAppear { today = Date(); log = ReadingMeter.read(api.owner) }
        .onChange(of:api.user) { _,_ in log = ReadingMeter.read(api.owner) }
        .onChange(of:privacy) { _,_ in log = ReadingMeter.read(api.owner) }
        .onReceive(NotificationCenter.default.publisher(for:.cloudApplied)) { _ in log = ReadingMeter.read(api.owner) }
        .alert("Очистить локальную статистику?",isPresented:$confirm) {
            Button("Отмена",role:.cancel) {}
            Button("Удалить",role:.destructive) {
                do { try ReadingMeter.clear(api.owner); log = ActivityData(); selectedDay = nil }
                catch { self.error = true }
            }
        } message: {
            Text("Будут удалены данные за все годы на этом устройстве. При синхронизации они могут вернуться из облака. История и закладки сохранятся.")
        }.alert("Не удалось очистить статистику",isPresented:$error) { Button("Закрыть") {} }
    }
}
