import SwiftUI
import Charts

struct StatisticsView:View {
    @EnvironmentObject var api:Service
    let uid:Int
    @State private var key = "last_7_days"
    @State private var stats:ReadingStats?
    @State private var errorText:String?
    @State private var busy = true
    let options = ["last_7_days","last_30_days","last_365_days","all_time"]
    let labels = ["7 дней","30 дней","365 дней","Всё время"]
    func refresh() async {
        guard api.user == uid else { return }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            let response = try await api.request("/user/\(uid)/view-statistics",query:["site_ids[]":"3"])
            let result = ReadingStats(response["data"] as? Object ?? [:])
            guard !result.periods.isEmpty else { throw Problem("Статистика недоступна для этого аккаунта.") }
            if result.periods[key] == nil { key = options.first{result.periods[$0] != nil} ?? "all_time" }
            stats = result
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
    }
    func graph(_ value:ReadingStats.Period) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Прочитано глав").font(.subheadline).foregroundStyle(.secondary)
            Text(value.chapters,format:.number).font(.system(.largeTitle,design:.rounded,weight:.bold))
            if let time = value.time,!time.isEmpty { Label(time,systemImage:"clock").font(.subheadline).foregroundStyle(.secondary) }
            if !value.values.isEmpty {
                Chart {
                    ForEach(value.values.indices,id:\.self) { i in
                        BarMark(x:.value("Период",i),y:.value("Главы",value.values[i]))
                            .foregroundStyle(Accent.color(accent))
                            .accessibilityLabel(Text(value.labels.indices.contains(i) ? value.labels[i] : "\(i+1)"))
                            .accessibilityValue(Text("\(value.values[i])"))
                    }
                }.chartXAxis(.hidden).frame(height:175).padding(.top)
                if let first = value.labels.first, let last = value.labels.last {
                    HStack { Text(first); Spacer(); Text(last) }.font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.vertical,8)
    }
    @AppStorage("accent") var accent = Accent.standard
    var body:some View {
        AppList {
            if let stats {
                AccentSegments("Период",selection:$key,items:options.indices.filter{ stats.periods[options[$0]] != nil }.map{ (labels[$0],options[$0]) })
                if let value = stats.periods[key] { graph(value) }
            }
            if busy { ProgressView() }
            if let errorText { Text(errorText).font(.subheadline).foregroundStyle(.secondary) }
            Section {
                Button("Обновить") { Task { await refresh() } }.disabled(busy)
                WebLink("Полная статистика на сайте",destination:URL(string:"https://ranobelib.me/ru/user/\(uid)/statistics")!)
            } footer: { Text("Данные из профиля RanobeLib. Сайт может учитывать чтение в приложении и браузере по-разному.") }
        }.oledSurface().navigationTitle("Статистика").task { await refresh() }
    }
}
