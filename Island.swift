import Foundation

// Shared by the build tool, the app and the extension. Send the actual
// installed icon key through ActivityKit; widgets have separate defaults.
struct IslandBadge:Codable,Hashable {
    let bundleName:String
    let revision:Int
    typealias Palette = (name:String,label:String,rgb:UInt32,background:UInt32,trim:UInt32)
    static let palettes:[Palette] = [
        ("Icon","RanobeLib",0xffffff,0x20232a,0x009aff),
        ("Noir","Белая на чёрном",0xffffff,0,0xffffff),
        ("Paper","Чёрная на белом",0,0xffffff,0),
        ("Ember","Синяя на чёрном",0x009aff,0,0x009aff),
        ("Sun","Чёрная на синем",0,0x009aff,0),
        ("Classic","Мятная",0x65e7bd,0x101214,0x65e7bd)
    ]
    static let keys = palettes.map { $0.name }
    var palette:Palette {
        let logical = Self.identify(bundleName)
        return Self.palettes.first { $0.name == logical } ?? Self.palettes[0]
    }
    static func identify(_ value:String?) -> String? {
        var name = ((value ?? "") as NSString).lastPathComponent.lowercased()
        for suffix in [".png","~ipad","~iphone","@3x","@2x","~ipad","~iphone","60x60","40x40","29x29","20x20","83.5","76","60","40","29","20"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        if name == "appicon" { return "Icon" }
        if name == "monodark" { return "Noir" }
        return keys.first { $0.lowercased() == name }
    }
    static func resolve(saved:String?,reported:String?) -> String {
        identify(saved) ?? identify(reported) ?? "Icon"
    }
    init(key:String?,revision:Int = 0) {
        let logical = Self.identify(key) ?? "Icon"
        self.bundleName = logical == "Noir" ? "MonoDark" : logical
        self.revision = revision
    }
}

#if !ICON_BUILD
import SwiftUI
import ActivityKit
import UIKit

enum LivePalette {
    static let colors:[Color] = [.white,.mint,.cyan,.blue,.pink,.purple,.green,.yellow]
}
struct DownloadActivity:ActivityAttributes {
    struct ContentState:Codable,Hashable {
        let job:UUID
        let title:String
        let percent:Int
        let done:Int
        let total:Int
        var icon:String? = nil
        var badge:IslandBadge? = nil
        var artwork:IslandBadge { badge ?? IslandBadge(key:icon) }
        var accentIndex:Int? = nil
        var accent:Color {
            let i = accentIndex ?? 3
            return LivePalette.colors.indices.contains(i) ? LivePalette.colors[i] : .blue
        }
    }
    static let sampleID = UUID(uuidString:"64429971-5AFB-4F60-9F17-87B217BA374A")!
    let batch:UUID
}
#if WIDGET
import WidgetKit
// Live Activities are rendered out of process. Use only native shapes and
// the palette in the activity state, without looking up an app or widget PNG.
private struct Brand:View {
    let size:CGFloat
    let badge:IslandBadge
    private func ink(_ rgb:UInt32) -> Color {
        Color(.sRGB,red:Double(rgb >> 16)/255,green:Double((rgb >> 8) & 255)/255,
              blue:Double(rgb & 255)/255,opacity:1)
    }
    // Paths in the same 180-point coordinate system as the original artwork.
    private func polygon(_ points:[(CGFloat,CGFloat)],radius:CGFloat = 0) -> Path {
        let p = points.map { CGPoint(x:$0.0*size/180,y:$0.1*size/180) }
        var path = Path()
        guard let first = p.first,let last = p.last else { return path }
        path.move(to:CGPoint(x:(first.x+last.x)/2,y:(first.y+last.y)/2))
        for i in p.indices {
            if radius == 0 { path.addLine(to:p[i]) }
            else {
                path.addArc(tangent1End:p[i],tangent2End:p[(i+1)%p.count],radius:radius*size/180)
            }
        }
        path.closeSubpath()
        return path
    }
    var body:some View {
        let colors = badge.palette
        ZStack {
            ink(colors.background)
            polygon([(25,25),(77,25),(77,41),(41,41),(41,77),(25,77)],radius:2.5).fill(ink(colors.trim))
            polygon([(155,155),(103,155),(103,139),(139,139),(139,103),(155,103)],radius:2.5).fill(ink(colors.trim))
            Text("R").font(.system(size:size*0.52,weight:.heavy)).foregroundStyle(ink(colors.rgb))
        }
        .frame(width:size,height:size)
        .clipShape(RoundedRectangle(cornerRadius:size*0.22,style:.continuous))
        .accessibilityHidden(true)
    }
}
private struct ProgressRing:View {
    let percent:Int
    var color:Color
    var stop = false
    var body:some View {
        ZStack {
            Circle().inset(by:stop ? 2 : 1.25).stroke(Color.white.opacity(0.26),lineWidth:stop ? 4 : 2.5)
            Circle().inset(by:stop ? 2 : 1.25).trim(from:0,to:CGFloat(percent)/100)
                .stroke(color,style:StrokeStyle(lineWidth:stop ? 4 : 2.5,lineCap:.round))
                .rotationEffect(.degrees(-90))
            if stop { RoundedRectangle(cornerRadius:3).fill(.white).frame(width:13,height:13) }
        }.frame(width:stop ? 36 : 20,height:stop ? 36 : 20)
            .accessibilityLabel(stop ? "Остановить загрузку" : "Загрузка")
            .accessibilityValue("\(percent)%")
    }
}
private struct TransferSummary:View {
    let info:DownloadActivity.ContentState
    var body:some View {
        HStack(alignment:.center,spacing:10) {
            Brand(size:34,badge:info.artwork)
            VStack(alignment:.leading,spacing:3) {
                Text(info.title).font(.subheadline.weight(.semibold)).lineLimit(1).privacySensitive()
                Text(info.job == DownloadActivity.sampleID ? "Тест Live Activities" : "\(info.percent)%  ·  Главы \(info.done) из \(info.total)")
                    .font(.caption).foregroundStyle(.white.opacity(0.72)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            }.frame(maxWidth:.infinity,alignment:.leading)
            if info.job == DownloadActivity.sampleID {
                ProgressRing(percent:info.percent,color:info.accent).frame(width:36,height:36)
            } else {
            Link(destination:URL(string:"ranobelibapp://stop/\(info.job.uuidString)")!) {
                ProgressRing(percent:info.percent,color:info.accent,stop:true).frame(width:44,height:44)
            }.accessibilityLabel("Подтвердить остановку в RanobeLib")
            }
        }.frame(minHeight:44,alignment:.center).foregroundStyle(.white)
    }
}
@main struct DownloadWidgets:WidgetBundle {
    var body:some Widget { RanobeLibProgress() }
}
struct RanobeLibProgress:Widget {
    private let destination = URL(string:"ranobelibapp://downloads")
    var body:some WidgetConfiguration {
        ActivityConfiguration(for:DownloadActivity.self) { context in
            VStack(spacing:10) {
                TransferSummary(info:context.state)
                ProgressView(value:Double(context.state.percent),total:100).tint(context.state.accent)
            }.padding(16).activityBackgroundTint(.black.opacity(0.88)).activitySystemActionForegroundColor(.white)
                .widgetURL(destination)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    TransferSummary(info:context.state).frame(maxWidth:.infinity).padding(.horizontal,6).padding(.bottom,12)
                }
            } compactLeading: { Brand(size:20,badge:context.state.artwork).frame(width:24,height:24) }
              compactTrailing: { ProgressRing(percent:context.state.percent,color:context.state.accent).frame(width:24,height:24) }
              minimal: { ProgressRing(percent:context.state.percent,color:context.state.accent) }
              .widgetURL(destination).keylineTint(context.state.accent)
        }
    }
}
#else
@MainActor final class IslandController:ObservableObject {
    static let shared = IslandController()
    typealias Live = Activity<DownloadActivity>
    typealias State = DownloadActivity.ContentState
    @Published private(set) var status = "Готово к проверке"
    @Published private(set) var testing = false
    @Published private(set) var activeJob = false
    @Published private(set) var problem = false
    private var current:Live?
    private var previous:State?
    private var wanted:State?
    private var sample:State?
    private var timer:Task<Void,Never>?
    private var pump:Task<Void,Never>?
    private var progressWake:Task<Void,Never>?
    private var artworkRevision = 0
    private var observe:Task<Void,Never>?
    private var dismissed:UUID?
    private var nextAttempt = Date.distantPast
    private var updateAfter = Date.distantPast
    private var enabled:Bool { !Privacy.isOn && !UserDefaults.standard.bool(forKey:"hideIsland") }
    private var target:State? {
        guard enabled, var value = wanted ?? sample else { return nil }
        let key = ChosenIcon.name
        value.icon = key
        value.badge = IslandBadge(key:key,revision:artworkRevision)
        value.accentIndex = UserDefaults.standard.object(forKey:"accent") as? Int ?? Accent.standard
        return value
    }
    func iconChanged() {
        artworkRevision &+= 1
        updateAfter = .distantPast
        cancelWake()
        schedule()
    }
    private func cancelWake() {
        progressWake?.cancel()
        progressWake = nil
    }
    private func wakeForProgress(in delay:TimeInterval) {
        guard progressWake == nil else { return }
        progressWake = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(min(delay,1.0))) } catch { return }
            self?.progressWake = nil
            self?.schedule()
        }
    }

    // Inspect the installed package, which can differ from the original IPA.
    private static let installationIssue:StaticString? = {
        let app = Bundle.main
        guard app.object(forInfoDictionaryKey:"NSSupportsLiveActivities") as? Bool == true else {
            return "В установленном приложении отсутствует поддержка Live Activities"
        }
        guard let directory = app.builtInPlugInsURL,
              let urls = try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil) else {
            return "В установленном приложении нет расширений. При подписи сохраните PlugIns"
        }
        for ext in urls where ext.pathExtension == "appex" {
            guard let data = try? Data(contentsOf:ext.appendingPathComponent("Info.plist")),
                  let plist = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
                  let extensionInfo = plist["NSExtension"] as? [String:Any],
                  extensionInfo["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension" else { continue }
            guard let appID = app.bundleIdentifier,let widgetID = plist["CFBundleIdentifier"] as? String,
                  widgetID.hasPrefix(appID+".") else { return "Идентификатор виджета не соответствует приложению. Проверьте подпись расширения" }
            guard let binary = plist["CFBundleExecutable"] as? String,
                  FileManager.default.fileExists(atPath:ext.appendingPathComponent(binary).path) else {
                return "В расширении виджета нет исполняемого файла"
            }
            return nil
        }
        return "Расширение WidgetKit отсутствует. При подписи сохраните RanobeLibProgress.appex"
    }()
    private func report(_ label:StaticString,failed:Bool = false,error:Error? = nil) {
        let message = String(describing:label)
        guard message != status || error != nil else { return }
        status = message
        problem = failed || error != nil
        EventLog.shared.write(.island,label,failed:failed,error:error)
    }
    func inspect() {
        if !enabled { status = Privacy.isOn ? "Приватный режим" : "Выключено в приложении"; problem = false; return }
        if let issue = Self.installationIssue { report(issue,failed:true) }
        else if !ActivityAuthorizationInfo().areActivitiesEnabled { report("Live Activities недоступны. Проверьте разрешение в настройках iOS",failed:true) }
        else if current == nil { report("Расширение на месте, iOS разрешает Live Activities") }
    }
    func beginTest() {
        guard enabled, wanted == nil else { return }
        nextAttempt = .distantPast; dismissed = nil
        testing = true
        sample = State(job:DownloadActivity.sampleID,title:"Проверка RanobeLib",percent:65,done:0,total:1)
        timer?.cancel()
        timer = Task {
            do { try await Task.sleep(for:.seconds(30)) } catch { return }
            stopTest()
        }
        schedule()
    }
    private func removeSample() {
        timer?.cancel()
        timer = nil; sample = nil
        if testing { testing = false }
    }
    func stopTest() { removeSample(); schedule() }
    func show(_ state:State?) {
        if state != nil || !enabled { removeSample() }
        if wanted?.job != state?.job { nextAttempt = .distantPast; dismissed = nil }
        wanted = state
        let busy = state != nil
        if busy != activeJob { activeJob = busy }
        schedule()
    }
    func foreground() {
        ChosenIcon.rememberInstalledVariant()
        nextAttempt = .distantPast
        DownloadQueue.shared.refreshProgress()
        schedule()
    }
    private func schedule() {
        guard pump == nil else { return }
        pump = Task { @MainActor in
            defer { pump = nil }
            while true {
                let state = target
                await apply(state)
                if state == target { break }
            }
        }
    }
    private func attach(_ live:Live) {
        current = live
        observe?.cancel()
        observe = Task {
            for await phase in live.activityStateUpdates {
                guard !Task.isCancelled,current?.id == live.id else { return }
                if phase == .dismissed || phase == .ended {
                    dismissed = live.attributes.batch
                    current = nil; previous = nil
                    if testing { removeSample() }
                    report("Активность закрыта в iOS")
                    return
                }
            }
        }
    }
    private func apply(_ value:State?) async {
        let allowed = enabled && ActivityAuthorizationInfo().areActivitiesEnabled
        let state = allowed ? value : nil
        let id = state?.job
        if state == nil || previous?.job != id { cancelWake() }
        if let old = current,old.attributes.batch != id {
            observe?.cancel(); current = nil; previous = nil
            await old.end(nil,dismissalPolicy:.immediate)
            if !problem && enabled { report("Активность завершена") }
        }
        // Recover a running download after an app relaunch and retire abandoned sessions.
        if current == nil {
            for live in Live.activities {
                if live.attributes.batch == id && current == nil { attach(live) }
                else { await live.end(nil,dismissalPolicy:.immediate) }
            }
        }
        guard value == target else { return }
        guard let state else {
            if value != nil { inspect(); removeSample() }
            return
        }
        guard dismissed != id else { return }
        let isTest = state.job == DownloadActivity.sampleID
        let content = ActivityContent(state:state,staleDate:Date().addingTimeInterval(isTest ? 30 : 900))
        if let live = current {
            guard previous != state else { return }
            let delay = updateAfter.timeIntervalSinceNow
            // Only percent updates are throttled. Never sleep inside the pump:
            // a new icon, a new batch or a stop must be handled straight away.
            if delay > 0 && previous?.done == state.done && previous?.artwork == state.artwork &&
               previous?.accentIndex == state.accentIndex {
                wakeForProgress(in:delay)
                return
            }
            cancelWake()
            await live.update(content)
        } else {
            guard UIApplication.shared.applicationState == .active else {
                report("Запуск отложен до открытия приложения")
                return
            }
            guard Date() >= nextAttempt else { return }
            if let issue = Self.installationIssue { report(issue,failed:true); removeSample(); return }
            do {
                let live = try Live.request(attributes:DownloadActivity(batch:state.job),content:content,pushType:nil)
                attach(live)
                if isTest { report("iOS запустила тест. Сверните приложение и проверьте островок или экран блокировки") }
                else { report("iOS запустила индикатор загрузки") }
            } catch {
                nextAttempt = Date().addingTimeInterval(10)
                switch error as? ActivityAuthorizationError {
                case .denied: report("Live Activities отключены в iOS",error:error)
                case .unentitled: report("iOS отклонила разрешения. Проверьте подпись приложения и виджета",error:error)
                case .targetMaximumExceeded, .globalMaximumExceeded: report("Достигнут лимит активных Live Activities",error:error)
                case .attributesTooLarge: report("Слишком большой объём данных для Live Activity",error:error)
                default: report("iOS не запустила Live Activity. Подробности в журнале событий",error:error)
                }
                removeSample()
                return
            }
        }
        previous = state
        updateAfter = Date().addingTimeInterval(1)
    }
}

#endif

#endif
