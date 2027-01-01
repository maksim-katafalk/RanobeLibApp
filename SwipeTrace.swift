import Foundation
import QuartzCore

// Only numeric timing, relative motion and closed enums enter the trace.
// The image ticket is local to one capture and has no relation to a title ID.
enum SwipeSource:String,Sendable {
    case unknown, download, ram, cache, shared, network, prepared
}
enum SwipeImageResult:String,Sendable { case ready, cancelled, failed }
enum SwipePhase:String,Sendable { case drag, glide }
enum SwipeStep:String,Sendable { case begin, interrupt, move, lift, cancel, tap, animate, settle }
struct SwipeImageTimes:Sendable {
    var source = SwipeSource.unknown
    var bytes:Double?
    var decoding:Double?
    var decoded:Double?
}

// One ticket crosses the bytes actor, the rasterizer and UIKit. Synchronize
// only its few timestamps, never the fetch, decoding or a display callback.
final class SwipeImageClock:@unchecked Sendable {
    let id:Int
    private let lock = NSLock()
    private var times = SwipeImageTimes()
    init(id:Int) { self.id = id }
    func source(_ value:SwipeSource) { lock.withLock { times.source = value } }
    func bytesReady() { lock.withLock { times.bytes = CACurrentMediaTime() } }
    func decodeStarted() { lock.withLock { times.decoding = CACurrentMediaTime() } }
    func decodeFinished() { lock.withLock { times.decoded = CACurrentMediaTime() } }
    func snapshot() -> SwipeImageTimes { lock.withLock { times } }
}

struct SwipeBuffer:Sendable {
    enum Event:Sendable {
        case gesture(SwipeStep,CGFloat,CGFloat,CGFloat,CGFloat)
        case frame(SwipePhase,Double,Double,CGFloat,CGFloat?,Int,Int,Int)
        case request(Int,Bool)
        case image(Int,SwipeImageResult,SwipeImageTimes)
        case layout(Double,CGFloat,CGFloat)
        case curve(Double,Float)
    }
    struct Row:Sendable {
        let at:Double
        let turn:Int
        let event:Event
    }
    let origin:Double
    let limit:Int
    private(set) var rows:[Row] = []
    private(set) var dropped = 0
    private(set) var turn = 0
    init(origin:Double,limit:Int = 24000) {
        self.origin = origin
        self.limit = limit
        rows.reserveCapacity(limit)
    }
    mutating func record(_ event:Event,at time:Double) {
        guard rows.count < limit else { dropped += 1; return }
        if case let .gesture(step,_,_,_,_) = event,step == .begin || step == .interrupt || step == .tap {
            turn += 1
        }
        rows.append(Row(at:time,turn:turn,event:event))
    }
    // Called after capture on a utility task. No per-frame formatting or I/O.
    func report(header:String) -> (data:Data,summary:String) {
        func us(_ time:Double?) -> Int { time.map { Int((($0-origin)*1_000_000).rounded()) } ?? -1 }
        func pt(_ value:CGFloat) -> Int { Int(exactly:(value*100).rounded()) ?? 0 }
        var previous:Double?
        var previousPhase:SwipePhase?
        var boundary = false, mixedGaps = 0
        var frames = 0, waits = 0, dragGaps = 0, glideGaps = 0, slowest = 0
        var maxDecode = 0, failures = 0
        var body = ""
        body.reserveCapacity(rows.count*64)
        for row in rows {
            let time = us(row.at)
            body += "\(time)\t\(row.turn)\t"
            switch row.event {
            case let .gesture(step,x,v,position,target):
                if step == .begin || step == .tap || step == .settle {
                    previous = nil
                    previousPhase = nil
                    boundary = false
                } else if step == .lift || step == .cancel || step == .interrupt {
                    boundary = true
                }
                body += "\(step.rawValue)\t\(pt(x))\t\(Int(exactly:v.rounded()) ?? 0)\t\(pt(position))\t\(pt(target))"
            case let .frame(phase,stamp,target,model,presented,left,right,missing):
                let gap = previous.map { us(stamp)-us($0) } ?? 0
                previous = stamp
                frames += 1
                if missing != 0 { waits += 1 }
                slowest = max(slowest,gap)
                if gap > 33833 {
                    if boundary || previousPhase != phase { mixedGaps += 1 }
                    else if phase == .drag { dragGaps += 1 } else { glideGaps += 1 }
                }
                previousPhase = phase
                boundary = false
                let actual = presented.map { String(pt($0)) } ?? "NA"
                body += "\(phase.rawValue)\t\(us(stamp))\t\(us(target))\t\(gap)\t\(pt(model))\t\(actual)\t\(left)\t\(right)\t\(missing)"
            case let .request(id,visible):
                body += "request\t\(id)\t\(visible ? 1 : 0)"
            case let .image(id,result,t):
                if result == .failed { failures += 1 }
                if let start = t.decoding,let end = t.decoded { maxDecode = max(maxDecode,us(end)-us(start)) }
                body += "image\t\(id)\t\(result.rawValue)\t\(t.source.rawValue)\t\(us(t.bytes))\t\(us(t.decoding))\t\(us(t.decoded))"
            case let .curve(duration,control):
                body += "curve\t\(Int((duration*1_000_000).rounded()))\t\(control)"
            case let .layout(duration,width,x):
                body += "layout\t\(Int((duration*1_000_000).rounded()))\t\(pt(width))\t\(pt(x))"
            }
            body += "\n"
        }
        let summary = "Жестов и нажатий — \(turn) · замеров — \(frames) · самый длинный интервал — \((slowest+500)/1000) мс"
        let intro = """
        RanobeLib SwipeTrace v2
        \(header)
        \(summary)
        gapsOver33ms.drag=\(dragGaps) gapsOver33ms.glide=\(glideGaps) gapsOver33ms.boundary=\(mixedGaps) maxGapUs=\(slowest) samplesWaiting=\(waits) maxDecodeUs=\(maxDecode) imageErrors=\(failures) droppedRows=\(dropped)
        Times in us relative to start (-1 unavailable). Positions in 0.01 pt. Velocity in pt/s.
        Callback intervals are not screen FPS. Presentation layer is sampled before compositing.
        A gap spanning release, cancellation, interruption or a phase change is counted only in boundary.
        Columns: callback_us turn event ...
        begin/interrupt/move/lift/cancel: fingerDx fingerVelocityX pageX proposedX
        tap/animate/settle: zero pageVelocityX pageX targetX
        drag/glide: display_us target_us gap_us modelX presentationX leftTicket rightTicket waitingMask
        Tickets: local request number, 0 untracked, -1 divider. Mask: 1 left, 2 right.
        request: ticket visibleAtRequest
        image: ticket result source bytesReady_us decodeStart_us decodeEnd_us (callback = UI completion)
        curve: duration_us initialBezierControlY
        layout: duration_us width pageX
        """
        let detail = "Интервалы дольше 33 мс под пальцем — \(dragGaps), после отпускания — \(glideGaps), на границе жестов и фаз — \(mixedGaps)."
        return (Data((intro+"\n"+body).utf8),summary+"\n"+detail)
    }
}

#if SWIPE_TESTS
@main enum SwipeTests {
    static func main() {
        var b = SwipeBuffer(origin:5,limit:10)
        b.record(.gesture(.begin,0,0,0,0),at:5)
        b.record(.request(1,true),at:5.001)
        b.record(.frame(.drag,5.002,5.010,8,7,1,-1,1),at:5.004)
        b.record(.frame(.drag,5.044,5.052,25,19,1,-1,0),at:5.045)
        b.record(.gesture(.lift,-24,-800,25,390),at:5.047)
        b.record(.frame(.glide,5.1,5.108,390,90,1,-1,0),at:5.101)
        b.record(.image(1,.ready,SwipeImageTimes(source:.cache,bytes:5.011,decoding:5.012,decoded:5.021)),at:5.111)
        b.record(.gesture(.settle,0,0,390,390),at:5.3)
        b.record(.gesture(.begin,0,0,390,390),at:15)
        b.record(.frame(.drag,15,15.008,390,nil,-1,1,0),at:15.001)
        b.record(.request(2,false),at:15.1)
        let text = String(decoding:b.report(header:"test").data,as:UTF8.self)
        precondition(b.turn == 2 && b.dropped == 1 && b.rows.count == 10)
        precondition(text.contains("gapsOver33ms.drag=1 gapsOver33ms.glide=0 gapsOver33ms.boundary=1 maxGapUs=56000 samplesWaiting=1 maxDecodeUs=9000"))
        precondition(text.contains("lift\t-2400\t-800\t2500\t39000"))
        precondition(text.contains("image\t1\tready\tcache\t11000\t12000\t21000"))
        precondition(text.contains("10001000\t2\tdrag\t10000000\t10008000\t0\t39000\tNA"))
        var reversal = SwipeBuffer(origin:1)
        reversal.record(.gesture(.tap,0,0,390,0),at:1)
        reversal.record(.frame(.glide,1.02,1.03,0,320,-1,2,2),at:1.021)
        reversal.record(.gesture(.interrupt,5,220,320,320),at:1.023)
        reversal.record(.frame(.drag,1.03,1.04,324,320,-1,2,0),at:1.031)
        reversal.record(.gesture(.cancel,8,0,324,390),at:1.032)
        reversal.record(.image(2,.failed,SwipeImageTimes(source:.network)),at:1.035)
        let back = String(decoding:reversal.report(header:"test").data,as:UTF8.self)
        precondition(reversal.turn == 2 && back.contains("maxGapUs=10000") && back.contains("imageErrors=1"))
        precondition(back.contains("image\t2\tfailed\tnetwork\t-1\t-1\t-1"))
        var mixed = SwipeBuffer(origin:1)
        mixed.record(.gesture(.tap,0,0,0,40),at:1)
        mixed.record(.frame(.glide,1,1.008,0,0,1,2,0),at:1)
        mixed.record(.frame(.glide,1.045,1.053,0,0,1,2,0),at:1.045)
        mixed.record(.gesture(.interrupt,1,0,0,40),at:1.05)
        mixed.record(.frame(.drag,1.09,1.098,0,0,1,2,0),at:1.09)
        let split = String(decoding:mixed.report(header:"test").data,as:UTF8.self)
        precondition(split.contains("gapsOver33ms.drag=0 gapsOver33ms.glide=1 gapsOver33ms.boundary=1"))
        let clock = SwipeImageClock(id:2)
        clock.source(.ram)
        clock.bytesReady()
        clock.decodeStarted()
        clock.decodeFinished()
        let t = clock.snapshot()
        precondition(t.source == .ram && t.bytes! <= t.decoding! && t.decoding! <= t.decoded!)
        print("Swipe trace phases, idle gaps, image timings, coordinates and size cap passed")
    }
}
#else
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

@MainActor final class SwipeSession {
    let header:String
    var buffer = SwipeBuffer(origin:CACurrentMediaTime())
    private var ticket = 0
    init(mode:Int,screen:UIScreen) {
        let process = ProcessInfo.processInfo
        let defaults = UserDefaults.standard
        let version = "\(EventLog.version) · iOS \(UIDevice.current.systemVersion)"
        let device = "mode=\(mode == 2 ? "RTL" : "LTR") maxHz=\(screen.maximumFramesPerSecond) scale=\(screen.scale) lowPower=\(process.isLowPowerModeEnabled) thermal=\(process.thermalState.rawValue)"
        let options = "reduceMotion=\(UIAccessibility.isReduceMotionEnabled) OCR=\(defaults.bool(forKey:"hideCredits")) prefetch=\(!defaults.bool(forKey:"reader.noPrefetch"))"
        header = [version,device,options].joined(separator:"\n")
    }
    func add(_ event:SwipeBuffer.Event) { buffer.record(event,at:CACurrentMediaTime()) }
    func request(visible:Bool) -> SwipeImageClock {
        ticket += 1
        add(.request(ticket,visible))
        return SwipeImageClock(id:ticket)
    }
}

@MainActor final class SwipeTrace:ObservableObject {
    static let shared = SwipeTrace()
    enum State { case off, armed, recording, formatting, ready }
    @Published private(set) var state:State = .off
    private(set) var data = Data()
    private(set) var summary = ""
    private var active:SwipeSession?
    private var timer:Task<Void,Never>?
    private var generation = 0
    private var allowed:Bool { !Privacy.isOn && !UserDefaults.standard.bool(forKey:"log.disabled") }
    func clear() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        active = nil
        data = Data()
        summary = ""
        state = .off
    }
    func arm() {
        guard allowed,state == .off else { return }
        state = .armed
    }
    func begin(mode:Int,screen:UIScreen) -> SwipeSession? {
        guard state == .armed,mode == 1 || mode == 2,allowed else { return nil }
        let session = SwipeSession(mode:mode,screen:screen)
        active = session
        state = .recording
        timer = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(60)) } catch { return }
            self?.finish()
        }
        return session
    }
    func finish() {
        guard let session = active else { return }
        guard allowed else { clear(); return }
        timer?.cancel()
        timer = nil
        active = nil
        state = .formatting
        let ticket = generation
        let snapshot = session.buffer, header = session.header
        Task { [weak self] in
            let report = await Task.detached(priority:.utility) { snapshot.report(header:header) }.value
            guard let self,ticket == self.generation else { return }
            guard self.allowed else { self.clear(); return }
            self.data = report.data
            self.summary = report.summary
            self.state = .ready
        }
    }
}

private struct SwipeReport:Transferable {
    let data:Data
    static var transferRepresentation:some TransferRepresentation {
        DataRepresentation(exportedContentType:.plainText) { (report:SwipeReport) in report.data }
            .suggestedFileName("RanobeLib-Swipe.txt")
    }
}

struct SwipeTraceSection:View {
    @ObservedObject private var trace = SwipeTrace.shared
    @AppStorage("privateReading") private var privacy = false
    @AppStorage("log.disabled") private var disabled = false
    let canStart:Bool
    var body:some View {
        if canStart || trace.state != .off {
            Section {
                if privacy || disabled {
                    Text("Для записи выключите приватный режим и включите «Вести журнал».").foregroundStyle(.secondary)
                } else {
                    switch trace.state {
                    case .off:
                        AccentButton("Записать листание",systemImage:"waveform") { trace.arm() }
                    case .armed:
                        Text("Ожидаю открытия читалки в горизонтальном режиме.")
                        Button("Отменить запись",role:.cancel) { trace.clear() }
                    case .recording:
                        AccentButton("Завершить запись",systemImage:"stop.circle") { trace.finish() }
                    case .formatting:
                        ProgressView("Готовим отчёт…")
                    case .ready:
                        Text(trace.summary).font(.footnote).foregroundStyle(.secondary)
                        ShareLink(item:SwipeReport(data:trace.data),preview:SharePreview("RanobeLib-Swipe.txt",image:Image(systemName:"waveform"))) {
                            AccentRow("Поделиться замером",systemImage:"square.and.arrow.up")
                        }
                        Button("Удалить замер",role:.destructive) { trace.clear() }
                    }
                }
            } header: { Text("Горизонтальное листание") } footer: {
                if !privacy && !disabled {
                    if trace.state == .ready {
                        Text("Сохраните файл до перезапуска приложения. «Удалить замер» освободит место для новой записи.")
                    } else {
                        Text("Полистайте главу влево или вправо. Запись завершится через 60 секунд или при выходе из читалки. В журнале появится отдельный отчёт о свайпах и загрузке страниц. Картинки, адреса и названия в него не попадут.")
                    }
                }
            }
        }
    }
}
#endif
