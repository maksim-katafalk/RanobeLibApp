import SwiftUI
import ImageIO

// Keep decompression and conversion to a display-ready bitmap off UIKit's
// thread. Serial decoding also bounds the peak memory of simultaneous fetches.
private actor PageRasterizer {
    static let shared = PageRasterizer()
    func decode(_ bytes:Data,width:CGFloat,clock:SwipeImageClock?) throws -> UIImage {
        clock?.decodeStarted()
        defer { clock?.decodeFinished() }
        try Task.checkCancellation()
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(bytes as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
                  let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Double,
                  let h = props[kCGImagePropertyPixelHeight] as? Double,w > 0,h > 0 else { throw Problem("Нет изображения") }
            let scale = min(1.0,Double(width)/w,sqrt(10000000/(w*h)))
            let opts:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceShouldCacheImmediately:true,
                kCGImageSourceThumbnailMaxPixelSize:max(1,Int(min(24000,max(w,h)*scale)))]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source,0,opts as CFDictionary) else { throw Problem("Формат страницы") }
            try Task.checkCancellation()
            let image = UIImage(cgImage:thumb)
            return image.preparingForDisplay() ?? image
        }
    }
}

enum Artwork {
    static let opening:NSCache<NSURL,UIImage> = {
        let cache = NSCache<NSURL,UIImage>()
        cache.countLimit = 3
        cache.totalCostLimit = 32*1024*1024
        return cache
    }()
    static let http:URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 24
        c.urlCache = nil
        c.httpCookieStorage = nil
        return URLSession(configuration:c)
    }()
    static func image(_ url:URL, width:CGFloat,coverOnline:Bool? = nil,wifiOnly:Bool = false,clock:SwipeImageClock? = nil) async throws -> UIImage {
        let bytes:Data
        if let coverOnline { bytes = try await CoverCache.shared.get(url,online:coverOnline) }
        else { bytes = try await PageBytes.shared.get(url,wifiOnly:wifiOnly,clock:clock) }
        clock?.bytesReady()
        try Task.checkCancellation()
        return try await PageRasterizer.shared.decode(bytes,width:width,clock:clock)
    }
}
struct BookCover: View {
    let url:URL?
    @EnvironmentObject private var api:Service
    private struct CoverKey:Hashable { let url:URL?; let revision:Int }
    @State private var displayed:URL?
    @State private var image:UIImage?
    var body:some View {
        Group {
            if let image { Image(uiImage:image).resizable().scaledToFill() }
            else { Color.gray.opacity(0.18).overlay(Image(systemName:"book").foregroundStyle(.tint)) }
        }.task(id:CoverKey(url:url,revision:api.network.revision)) {
            if displayed != url { displayed = url; image = nil }
            guard image == nil, let url else { return }
            let value = try? await Artwork.image(url,width:300,coverOnline:api.online == true)
            if !Task.isCancelled && displayed == url { image = value }
        }
    }
}

// A recycled cell only owns one image while healthy. Error controls are
// created on demand, and only visible, slow requests animate a spinner.
private final class LeafView:UIImageView {
    private var retry:UIButton?
    private var spinner:UIActivityIndicatorView?
    private var work:Task<Void,Never>?
    private var wait:Task<Void,Never>?
    private var revision = 0
    private(set) var source:URL?
    private var resolution:CGFloat = 0
    var onLoad:(()->Void)?
    private weak var trace:SwipeSession?
    private var imageClock:SwipeImageClock?
    private(set) var imageTicket = 0

    private func recordImage(_ result:SwipeImageResult) {
        guard let clock = imageClock else { return }
        trace?.add(.image(clock.id,result,clock.snapshot()))
        imageClock = nil
    }

    override init(frame:CGRect) {
        super.init(frame:frame)
        contentMode = .scaleAspectFit
        isUserInteractionEnabled = true
    }
    required init?(coder:NSCoder) { fatalError() }

    func recycle() {
        recordImage(.cancelled)
        trace = nil
        imageTicket = 0
        revision &+= 1
        work?.cancel()
        work = nil
        wait?.cancel()
        wait = nil
        spinner?.stopAnimating()
        retry?.isHidden = true
        source = nil
        image = nil
        onLoad = nil
    }
    func configure(_ url:URL,width:CGFloat,visible:Bool,trace:SwipeSession?) {
        self.trace = trace
        source = url
        resolution = width
        fetch(visible:visible)
    }
    @objc func retryFetch() { fetch(visible:true) }
    private func fetch(visible:Bool) {
        guard let source else { return }
        let width = resolution
        retry?.isHidden = true
        revision &+= 1
        let ticket = revision
        work?.cancel()
        recordImage(.cancelled)
        let clock = trace?.request(visible:visible)
        imageClock = clock
        imageTicket = clock?.id ?? 0
        if !Privacy.isOn,let cached = Artwork.opening.object(forKey:source as NSURL) {
            clock?.source(.prepared)
            finish(cached)
            return
        }
        work = Task(priority:visible ? .userInitiated : .utility) { [weak self] in
            do {
                let ready = try await Artwork.image(source,width:width,clock:clock)
                guard !Task.isCancelled,let self,self.revision == ticket else { return }
                self.finish(ready)
            } catch {
                guard !Task.isCancelled,let self,self.revision == ticket else { return }
                EventLog.shared.write(.reader,"Не удалось показать страницу",error:error)
                let message = (error as? URLError)?.code == .notConnectedToInternet ? "Нет сети" :
                    (source.isFileURL ? "Ошибка файла" : "Страница недоступна")
                self.failed(message)
            }
        }
        if visible { indicateIfSlow() }
    }
    private func finish(_ value:UIImage) {
        work = nil
        wait?.cancel()
        wait = nil
        spinner?.stopAnimating()
        UIView.performWithoutAnimation { image = value }
        recordImage(.ready)
        onLoad?()
    }
    private func failed(_ message:String) {
        recordImage(.failed)
        work = nil
        wait?.cancel()
        wait = nil
        spinner?.stopAnimating()
        let button = retry ?? UIButton(type:.system)
        if retry == nil {
            button.addTarget(self,action:#selector(retryFetch),for:.touchUpInside)
            addSubview(button)
            retry = button
        }
        button.setTitle(message + " · Повторить",for:.normal)
        button.isHidden = false
        if let scroll = superview { position(scroll.bounds) }
        onLoad?()
    }
    private func indicateIfSlow() {
        guard work != nil,wait == nil,spinner?.isAnimating != true else { return }
        wait = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
            guard let self else { return }
            self.wait = nil
            guard self.work != nil,let scroll = self.superview,self.frame.intersects(scroll.bounds) else { return }
            let indicator = self.spinner ?? UIActivityIndicatorView(style:.medium)
            if self.spinner == nil {
                self.spinner = indicator
                self.addSubview(indicator)
            }
            indicator.startAnimating()
            self.position(scroll.bounds)
        }
    }
    func position(_ visible:CGRect) {
        guard image == nil else { return }
        indicateIfSlow()
        guard spinner?.isAnimating == true || retry?.isHidden == false else { return }
        let box = frame.intersection(visible)
        let y = box.isNull ? bounds.midY : box.midY-frame.minY
        spinner?.center = CGPoint(x:bounds.midX,y:y)
        if let retry,!retry.isHidden { retry.frame = CGRect(x:0,y:y-24,width:bounds.width,height:48) }
    }
}

final class ChapterCard:UIView {
    private let title = UILabel()
    var proceed:(()->Void)?
    private var info:ChapterBreak?
    private var hint:String?
    func configure(_ info:ChapterBreak,hint:String?) {
        guard self.info != info || self.hint != hint else { return }
        self.info = info
        self.hint = hint
        let body = NSMutableAttributedString(string:"")
        func part(_ text:String,_ heading:Bool) {
            body.append(NSAttributedString(string:text,attributes:[
                .font:UIFont.preferredFont(forTextStyle:heading ? .headline : .body),
                .foregroundColor:heading ? UIColor.white : UIColor(white:0.72,alpha:1)
            ]))
        }
        part("Прочитано\n",true)
        part(info.old.lineTitle+"\n\n",false)
        part("Следующая глава\n",true)
        part(info.new.lineTitle,false)
        if info.new.translatorID != info.old.translatorID { part("\n"+info.new.displayTeam,false) }
        if let hint { part("\n\n"+hint,false) }
        title.attributedText = body
        accessibilityLabel = body.string
        setNeedsLayout()
    }
    override init(frame:CGRect) {
        super.init(frame:frame)
        backgroundColor = .black
        isOpaque = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "Перейти к главе"
        title.numberOfLines = 0
        title.adjustsFontForContentSizeCategory = true
        addSubview(title)
    }
    required init?(coder:NSCoder) { fatalError() }
    override func accessibilityActivate() -> Bool { proceed?(); return proceed != nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(540,max(1,bounds.width-64))
        let height = min(max(1,bounds.height-100),title.sizeThatFits(CGSize(width:width,height:CGFloat.greatestFiniteMagnitude)).height)
        title.frame = CGRect(x:(bounds.width-width)/2,y:(bounds.height-height)/2,width:width,height:height).integral
    }
}

// The identity of this scroll view is tied to the reading direction, never to the
// current chapter. Chapters and black cards are peers in the same coordinate space.
struct PageCanvas:UIViewRepresentable {
    let chapters:[ReaderChapter]
    let before:Edition?
    let after:Edition?
    let filter:Bool
    let hints:[Int:String]
    let mode:Int
    let start:Spot
    let jump:Int
    let background:UIColor
    let gap:CGFloat
    let tapEdges:Bool
    let allowDown:Bool
    let revision:Int
    let measure:Bool
    let changed:(Spot,Bool)->Void
    let traversed:(Spot)->Void
    let reachedEnd:(Edition)->Void
    let tap:()->Void
    let request:(Edition,Bool)->Void

    func makeUIView(context:Context) -> PageStrip { PageStrip(self) }
    func updateUIView(_ ui:PageStrip,context:Context) { ui.apply(self) }
    static func dismantleUIView(_ ui:PageStrip,coordinator:()) { ui.clear() }
    var signature:[ReaderChapter.Signature] { chapters.map{$0.signature(filter)} }
}

final class PageStrip:UIScrollView,UIScrollViewDelegate {
    private var model:PageCanvas
    private var lane:ReadingLane?
    private var dirty = true
    private var jumpTo:Spot?
    private var deferred:PageCanvas?
    private var active:[ReadingLane.Key:LeafView] = [:]
    private var reusable = [LeafView]()
    private var pendingSpot:Spot?
    private var pendingEnd:Edition?
    private var needsCardLayout = true
    private var cards:[ReadingLane.Key:ChapterCard] = [:]
    private var last:Spot?
    private var lastReady:Bool?
    private var lastEnd:Int?
    private var requested = Set<Int>()
    private var rendered:ClosedRange<Int>?
    private var layingOut = false
    private var animatingTap = false
    private var horizontalDrag:HorizontalTracking?
    private var panBaseline:CGFloat = 0
    private let stage = UIView()
    private var settling = false
    private var turnSerial = 0
    private var downIntent = false
    private var moving:Bool {
        vertical ? (isDragging || isDecelerating || animatingTap) : (horizontalDrag != nil || settling)
    }
    private var vertical:Bool { model.mode == 0 }
    private var closed = false
    // Time only active gestures, and only on request. Timestamp gaps measure
    // app-side display callbacks, not a claim about the panel's actual FPS.
    private var displayLink:CADisplayLink?
    private weak var trace:SwipeSession?
    private var gaps = ScrollGaps()
    private var waitingForPixels = false
    private func startSampling() {
        guard displayLink == nil,let screen = window?.windowScene?.screen else { return }
        let hz = Float(screen.maximumFramesPerSecond)
        guard !vertical || (model.measure && !Privacy.isOn) || hz > 60 else { return }
        gaps = ScrollGaps()
        let link = CADisplayLink(target:self,selector:#selector(sample(_:)))
        if hz > 60 {
            link.preferredFrameRateRange = CAFrameRateRange(minimum:60,maximum:hz,preferred:hz)
        }
        displayLink = link
        link.add(to:.main,forMode:.common)
    }
    @objc private func sample(_ link:CADisplayLink) {
        // At most one transform per refresh. Leave all page views in place
        // until the compositor has finished the turn.
        if let position = horizontalDrag?.frame(at:link.timestamp,interval:link.targetTimestamp-link.timestamp) {
            moveStage(to:position)
        }
        if let trace,let lane,!lane.cells.isEmpty {
            // Read only. Neither the sampled presentation layer nor the reported
            // gaps are ever fed back into the paging or prefetch algorithms.
            let modelX = stage.bounds.minX-stage.transform.tx
            let shown = stage.layer.presentation().map { $0.bounds.minX-$0.transform.m41 }
            let x = shown ?? modelX
            let left = lane.index(x),right = lane.index(x+bounds.width-0.5)
            var waiting = 0
            func ticket(_ index:Int,_ mask:Int) -> Int {
                let key = lane.cells[index].content.key
                guard case .page = key else { return -1 }
                let view = active[key]
                if view?.image == nil { waiting |= mask }
                return view?.imageTicket ?? 0
            }
            let a = ticket(left,1)
            let b = left == right ? a : ticket(right,2)
            trace.add(.frame(settling ? .glide : .drag,link.timestamp,link.targetTimestamp,modelX,shown,a,b,waiting))
        }
        guard model.measure else { return }
        if !vertical,let lane,!lane.cells.isEmpty {
            let x = displayedX
            let a = lane.index(x),b = lane.index(x+bounds.width-0.5)
            waitingForPixels = false
            for i in min(a,b)...max(a,b) {
                let key = lane.cells[i].content.key
                if case .page = key,active[key]?.image == nil { waitingForPixels = true }
            }
        }
        gaps.record(link.timestamp,waiting:waitingForPixels)
    }
    private func stopSampling() {
        guard let link = displayLink else { return }
        link.invalidate()
        displayLink = nil
        guard model.measure,gaps.samples >= 3,!Privacy.isOn else { return }
        let title:StaticString = vertical ? "Лента · пауз длиннее 33 мс и максимальный интервал" :
            "Горизонтально · пауз длиннее 33 мс и максимальный интервал"
        EventLog.shared.write(.reader,title,code:gaps.stalls,duration:gaps.longestMS)
        if gaps.waitMS > 0 { EventLog.shared.write(.reader,"Видимые страницы ожидали загрузки",duration:gaps.waitMS) }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if !vertical,!closed,trace == nil,let screen = window?.windowScene?.screen {
            trace = SwipeTrace.shared.begin(mode:model.mode,screen:screen)
        }
        if window == nil {
            if !vertical && moving { finishAtNearestPage() }
            stopSampling()
        }
    }


    init(_ input:PageCanvas) {
        model = input
        jumpTo = input.start
        super.init(frame:.zero)
        backgroundColor = input.background
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = vertical
        semanticContentAttribute = .forceLeftToRight
        if !vertical {
            // One recognizer owns the complete gesture. UIKit must not run a
            // competing paging snap or wait for a separate down-swipe to fail.
            panGestureRecognizer.isEnabled = false
            clipsToBounds = true
            stage.clipsToBounds = false
            stage.autoresizesSubviews = false
            addSubview(stage)
            scrollsToTop = false
            delaysContentTouches = false
            let pan = UIPanGestureRecognizer(target:self,action:#selector(turnPage(_:)))
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
        }
        delegate = self
        addGestureRecognizer(UITapGestureRecognizer(target:self,action:#selector(tapped(_:))))
    }
    required init?(coder:NSCoder) { fatalError() }

    func apply(_ input:PageCanvas,settled:Bool = false) {
        guard !closed else { return }
        let jump = input.jump != model.jump
        if !vertical,!jump,moving,!settled {
            deferred = input
            return
        }
        let retry = input.revision != model.revision && input.revision > 0
        let old = model.signature, fresh = input.signature
        let resize = model.gap != input.gap || model.before != input.before || model.after != input.after || old != fresh
        // Appending at the physical end cannot move a visible pixel. Prepending,
        // OCR removals and RTL insertions must wait until UIKit releases the drag.
        let appendOnly = input.mode != 2 && model.gap == input.gap && model.before == input.before &&
            fresh.count > old.count && fresh.starts(with:old) && model.after == input.chapters[old.count].edition
        if !jump && moving && !settled && resize && !appendOnly {
            deferred = input
            return
        }
        let updateCards = model.hints != input.hints
        deferred = nil
        model = input
        if backgroundColor != input.background { backgroundColor = input.background }
        if resize { dirty = true }
        if jump {
            if !vertical { cancelTurn() }
            jumpTo = input.start; last = nil; pendingSpot = nil; pendingEnd = nil
            lastEnd = nil; animatingTap = false; stopSampling()
        }
        if updateCards { needsCardLayout = true }
        if retry {
            requested.removeAll()
            for page in active.values where page.image == nil && page.source?.isFileURL == false {
                page.retryFetch()
            }
        }
        if resize || jump || retry || updateCards {
            if resize || jump { rendered = nil }
            setNeedsLayout()
        }
    }

    private func missing(_ info:ChapterBreak) -> Edition? {
        if model.before?.id == info.old.id { return info.old }
        if model.after?.id == info.new.id { return info.new }
        return nil
    }
    // UIImageViews and the chapter dividers stay in a viewport-sized container.
    // The scroll view itself never scrolls horizontally. Move one composited
    // layer while tracking the finger, without invalidating the scroll layout.
    private var screenRect:CGRect { vertical ? bounds : stage.bounds }
    private var track:UIView { vertical ? self : stage }
    private var displayedX:CGFloat {
        if settling,let presentation = stage.layer.presentation() {
            return presentation.bounds.minX - presentation.transform.m41
        }
        return stage.bounds.minX - stage.transform.tx
    }
    private func moveStage(to x:CGFloat) {
        let dx = stage.bounds.minX-x
        guard stage.transform.tx != dx else { return }
        stage.transform = CGAffineTransform(translationX:dx,y:0)
    }
    private func placeStage(_ x:CGFloat) {
        stage.transform = .identity
        stage.bounds = CGRect(origin:CGPoint(x:x,y:0),size:bounds.size)
        stage.center = CGPoint(x:bounds.midX,y:bounds.midY)
    }
    private func cancelTurn() {
        turnSerial &+= 1
        settling = false
        stage.layer.removeAnimation(forKey:"pageTurn")
        stage.transform = .identity
        horizontalDrag = nil
        downIntent = false
    }
    // A rapid series of interrupted turns can outrun the original ±2 buffer.
    // Prepare the next pair once, never on a pan's continuous change callbacks.
    private func prepareTurn(_ lane:ReadingLane,at x:CGFloat) {
        let center = lane.index(x+lane.viewport.width*0.5)
        let range = PageWindow.turn(around:center,count:lane.cells.count,keeping:rendered)
        guard range != rendered else { return }
        rendered = range
        for key in Array(active.keys) where !range.contains(lane.indices[key] ?? -1) {
            if let old = active.removeValue(forKey:key) { recycle(old) }
        }
        for j in range { render(lane.cells[j]) }
    }
    @objc private func turnPage(_ pan:UIPanGestureRecognizer) {
        guard !closed,!vertical,let lane,!lane.cells.isEmpty,bounds.width > 0 else { return }
        let shift = pan.translation(in:self)
        let speed = pan.velocity(in:self)
        switch pan.state {
        case .began:
            downIntent = abs(shift.y) > abs(shift.x) && abs(speed.y) > abs(speed.x)
            guard !downIntent else { return }
            // The model layer may already be a whole page ahead. Always pick
            // up at the position that the render server is actually showing.
            let origin = displayedX
            trace?.add(.gesture(settling ? .interrupt : .begin,shift.x,speed.x,origin,origin))
            panBaseline = settling ? shift.x : 0
            if settling {
                UIView.performWithoutAnimation {
                    cancelTurn()
                    placeStage(origin)
                }
            }
            let drag = HorizontalDrag(start:origin,width:bounds.width,count:lane.cells.count)
            horizontalDrag = HorizontalTracking(drag,time:CACurrentMediaTime())
            prepareTurn(lane,at:origin)
            startSampling()
            fallthrough
        case .changed:
            horizontalDrag?.update(translation:shift.x-panBaseline,velocity:-speed.x,at:CACurrentMediaTime())
            if let trace,let tracking = horizontalDrag {
                trace.add(.gesture(.move,shift.x,speed.x,displayedX,tracking.position))
            }
            if displayLink == nil,let tracking = horizontalDrag { moveStage(to:tracking.position) }
        case .ended,.cancelled,.failed:
            if downIntent {
                downIntent = false
                if pan.state == .ended,!moving,shift.y > max(50,abs(shift.x)*1.5) { backSwipe() }
                return
            }
            guard var tracking = horizontalDrag else { return }
            let now = CACurrentMediaTime()
            let ended = pan.state == .ended
            if ended { tracking.update(translation:shift.x-panBaseline,velocity:-speed.x,at:now) }
            let velocity = ended ? tracking.release(velocity:-speed.x,at:now) : 0
            let x = tracking.drag.destination(x:tracking.position,velocity:velocity,cancelled:!ended)
            trace?.add(.gesture(ended ? .lift : .cancel,shift.x,speed.x,tracking.position,x))
            // Use the last input for the decision, but start the animation
            // from the drawn position, with no jump to an unseen final sample.
            horizontalDrag = nil
            slide(to:x,velocity:velocity)
        default: break
        }
    }

    private func slide(to x:CGFloat,velocity:CGFloat) {
        let start = displayedX
        turnSerial &+= 1
        let ticket = turnSerial
        startSampling()
        guard abs(x-start) > 0.5,!UIAccessibility.isReduceMotionEnabled,window != nil else {
            cancelTurn()
            placeStage(x)
            settle()
            return
        }
        let motion = HorizontalGlide(from:start,to:x,velocity:velocity,width:bounds.width)
        trace?.add(.gesture(.animate,0,velocity,start,x))
        trace?.add(.curve(motion.duration,motion.controlY))
        let animation = CABasicAnimation(keyPath:"transform.translation.x")
        animation.fromValue = stage.bounds.minX-start
        animation.toValue = stage.bounds.minX-x
        animation.beginTime = stage.layer.convertTime(CACurrentMediaTime(),from:nil)
        animation.duration = motion.duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints:1.0/3.0,motion.controlY,2.0/3.0,1)
        if let hz = window?.windowScene?.screen.maximumFramesPerSecond,hz > 60 {
            animation.preferredFrameRateRange = CAFrameRateRange(minimum:60,maximum:Float(hz),preferred:Float(hz))
        }
        settling = true
        // Continue the very same transform. Changing bounds or recycling a
        // neighbour on this frame can make the finger-to-glide handoff hitch.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async {
                guard let self,!self.closed,self.turnSerial == ticket else { return }
                UIView.performWithoutAnimation { self.placeStage(x) }
                self.settling = false
                self.settle()
            }
        }
        moveStage(to:x)
        stage.layer.add(animation,forKey:"pageTurn")
        CATransaction.commit()
        if let lane,!lane.cells.isEmpty {
            if case let .boundary(info) = lane.cells[lane.index(x+bounds.width/2)].content {
                requestIfNeeded(info)
            }
        }
    }
    private func finishAtNearestPage() {
        let x = displayedX
        cancelTurn()
        if let lane,!lane.cells.isEmpty {
            let page = lane.index(x+lane.viewport.width*0.5)
            placeStage(lane.cells[page].frame.minX)
        }
        settle()
    }
    private func requestIfNeeded(_ info:ChapterBreak) {
        guard let target = missing(info),requested.insert(target.id).inserted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,!self.closed,self.missing(info)?.id == target.id else { return }
            self.model.request(target,false)
        }
    }
    override func accessibilityScroll(_ direction:UIAccessibilityScrollDirection) -> Bool {
        guard !vertical else { return super.accessibilityScroll(direction) }
        guard !moving,let lane,!lane.cells.isEmpty else { return false }
        let delta:Int
        switch direction {
        case .left: delta = model.mode == 2 ? -1 : 1
        case .right: delta = model.mode == 2 ? 1 : -1
        case .next: delta = 1
        case .previous: delta = -1
        default: return false
        }
        let next = lane.index(screenRect.midX)+delta
        guard lane.cells.indices.contains(next) else { return false }
        seek(lane.cells[next].frame.origin)
        return true
    }
    private func seek(_ target:CGPoint) {
        guard let lane else { return }
        let point = lane.clamp(target)
        guard point != screenRect.origin else { return }
        if !vertical {
            trace?.add(.gesture(.tap,0,0,displayedX,point.x))
            slide(to:point.x,velocity:0)
            return
        }
        animatingTap = !UIAccessibility.isReduceMotionEnabled
        if animatingTap { startSampling() }
        setContentOffset(point,animated:animatingTap)
    }
    @objc private func backSwipe() {
        guard model.allowDown,let lane,!lane.cells.isEmpty else { return }
        let i = lane.index(screenRect.midX)
        guard i > 0,case .page = lane.cells[i].content,
              case .boundary = lane.cells[i-1].content else { return }
        seek(lane.cells[i-1].frame.origin)
    }
    private func activate(_ info:ChapterBreak,back:Bool) {
        guard let lane,let i = lane.indices[.boundary(info.old.id,info.new.id)] else { return }
        let j = back ? i-1 : i+1
        guard lane.cells.indices.contains(j) else {
            if let target = missing(info) { model.request(target,true) }
            return
        }
        let frame = lane.cells[j].frame
        var point = frame.origin
        if vertical && back { point.y = max(point.y,frame.maxY-bounds.height) }
        seek(point)
    }
    @objc private func tapped(_ gesture:UITapGestureRecognizer) {
        guard vertical || !moving else { return }
        let pt = gesture.location(in:self)
        guard let lane,!lane.cells.isEmpty,!(hitTest(pt,with:nil) is UIControl),bounds.width > 0 else { return }
        let edge = ReaderEdges.step(Double((pt.x-bounds.minX)/bounds.width))
        let cell = lane.cells[lane.index(vertical ? pt.y : gesture.location(in:stage).x)]
        if case let .boundary(info) = cell.content {
            let reverse = model.tapEdges && edge != 0 ? (model.mode == 2 ? edge > 0 : edge < 0) : model.start.item == info.new.id
            activate(info,back:reverse)
            return
        }
        guard model.tapEdges,edge != 0 else { model.tap(); return }
        if vertical {
            seek(CGPoint(x:0,y:bounds.minY+CGFloat(edge)*bounds.height*0.86))
        } else {
            seek(CGPoint(x:((screenRect.minX/bounds.width).rounded()+CGFloat(edge))*bounds.width,y:0))
        }
    }
    func scrollViewWillBeginDragging(_ scrollView:UIScrollView) { animatingTap = false; startSampling() }
    func scrollViewDidEndDragging(_ scrollView:UIScrollView,willDecelerate decelerate:Bool) {
        if !decelerate { settle() }
    }
    func scrollViewDidEndDecelerating(_ scrollView:UIScrollView) { settle() }
    func scrollViewDidEndScrollingAnimation(_ scrollView:UIScrollView) { animatingTap = false; settle() }
    private func settle() {
        trace?.add(.gesture(.settle,0,0,displayedX,displayedX))
        stopSampling()
        if let deferred { apply(deferred,settled:true) }
        setNeedsLayout()
    }
    func clear() {
        if trace != nil { SwipeTrace.shared.finish() }
        stopSampling()
        closed = true
        if !vertical { cancelTurn() }
        delegate = nil
        deferred = nil
        for v in active.values { v.recycle(); v.removeFromSuperview() }
        for v in reusable { v.removeFromSuperview() }
        reusable.removeAll()
        active.removeAll()
        for v in cards.values { v.removeFromSuperview() }
        cards.removeAll()
    }

    private func buildLane() {
        let next = ReadingLane(model.chapters,before:model.before,after:model.after,filter:model.filter,
                               mode:model.mode,viewport:bounds.size,gap:model.gap)
        let point:CGPoint?
        if moving,jumpTo == nil,lane?.viewport == bounds.size,!visibleCellMoved(in:next) {
            // Leave momentum and any rubber banding entirely to UIScrollView.
            point = nil
        } else if let lane,jumpTo == nil {
            point = next.anchored(from:lane,offset:screenRect.origin,fallback:last ?? model.start)
        } else { point = next.position(jumpTo ?? model.start) }
        requested = requested.filter { $0 == model.before?.id || $0 == model.after?.id }
        lane = next
        needsCardLayout = true
        rendered = nil
        dirty = false
        jumpTo = nil
        UIView.performWithoutAnimation {
            if vertical {
                if contentSize != next.size { contentSize = next.size }
                if let point,contentOffset != point { contentOffset = point }
            } else {
                placeStage(point?.x ?? screenRect.minX)
            }
        }
    }
    private func visibleCellMoved(in next:ReadingLane) -> Bool {
        guard let lane,!lane.cells.isEmpty else { return true }
        let i = lane.index(vertical ? bounds.minY : screenRect.midX)
        let cell = lane.cells[i]
        guard let j = next.indices[cell.content.key] else { return true }
        return next.cells[j].frame != cell.frame
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard !closed,!layingOut,bounds.width > 0,bounds.height > 0 else { return }
        layingOut = true
        let layoutStart = trace == nil ? nil : CACurrentMediaTime()
        defer {
            layingOut = false
            if let trace,let layoutStart {
                trace.add(.layout(CACurrentMediaTime()-layoutStart,bounds.width,stage.bounds.minX-stage.transform.tx))
            }
        }
        if !vertical,moving {
            if bounds.size == lane?.viewport { return }
            finishAtNearestPage()
        }
        if dirty || bounds.size != lane?.viewport { buildLane() }
        guard let lane,!lane.cells.isEmpty else { return }
        if let point = jumpTo {
            jumpTo = nil
            if vertical { setContentOffset(lane.position(point),animated:false) }
            else { placeStage(lane.position(point).x) }
        }
        let viewport = screenRect
        let top = lane.index(vertical ? viewport.minY : viewport.midX)
        let lower = vertical ? top : lane.index(viewport.minX)
        let upper = lane.index(vertical ? viewport.maxY-0.5 : viewport.maxX-0.5)
        let i = lane.focus(top:top,upper:upper,viewport:viewport)
        // The small set of text cards lives for the lifetime of the loaded
        // chapters. Measure labels once, away from the instant of crossing.
        if needsCardLayout {
            needsCardLayout = false
            for key in Array(cards.keys) where lane.indices[key] == nil {
                cards.removeValue(forKey:key)?.removeFromSuperview()
            }
            for cell in lane.cells {
                if case .boundary = cell.content {
                    render(cell)
                    cards[cell.content.key]?.layoutIfNeeded()
                }
            }
        }
        let range = vertical
            ? PageWindow.range(first:lower,last:upper,count:lane.cells.count,keeping:rendered)
            : PageWindow.paged(first:lower,last:upper,count:lane.cells.count,moving:moving,keeping:rendered)
        // Do not allocate sets, walk the view hierarchy or rebuild frames on
        // every scroll tick. Reconcile only when the visible range changes.
        if rendered != range {
            rendered = range
            for key in Array(active.keys) where !range.contains(lane.indices[key] ?? -1) {
                if let old = active.removeValue(forKey:key) { recycle(old) }
            }
            render(lane.cells[i])
            for j in min(lower,upper)...max(lower,upper) where j != i { render(lane.cells[j]) }
            if vertical {
                for j in range where j < lower || j > upper { render(lane.cells[j]) }
            } else {
                // Start immediate neighbours before the far buffer, including RTL.
                for distance in 1...range.count {
                    for j in [i+distance,i-distance] where range.contains(j) && (j < min(lower,upper) || j > max(lower,upper)) {
                        render(lane.cells[j])
                    }
                }
            }
        }
        waitingForPixels = false
        for j in min(lower,upper)...max(lower,upper) {
            let item = lane.cells[j]
            if case let .boundary(info) = item.content {
                if item.frame.intersects(viewport) { requestIfNeeded(info) }
            } else if let view = active[item.content.key],view.image == nil {
                waitingForPixels = true
                view.position(viewport)
            }
        }
        if !vertical && (moving || abs(lane.cells[i].frame.midX-viewport.midX) > 1) { return }
        let cell = lane.cells[i]
        guard case let .page(e,p,final) = cell.content else {
            // Resting on the divider commits the last real page. It never
            // produces a new scroll target, even on a reverse swipe.
            if !moving,let saved = pendingSpot { publish(saved,ready:true) }
            return
        }
        let ready = active[cell.content.key]?.image != nil
        let fraction = vertical ? max(0,min(1,(bounds.minY-cell.frame.minY)/cell.frame.height)) : 0
        let spot = Spot(e.id,p.page,p.id,Double(fraction))
        let end = final && ready && (!vertical || bounds.maxY >= cell.frame.maxY-1)
        if end && lastEnd != e.id { pendingEnd = e; lastEnd = e.id }
        if !end { lastEnd = nil }
        if moving {
            // This includes both edges of the divider. Never rebind the SwiftUI
            // chapter, start OCR or trim the lane in the middle of momentum.
            if ready {
                if pendingSpot?.item != spot.item || pendingSpot?.leaf != spot.leaf {
                    model.traversed(spot)
                }
                pendingSpot = spot
            }
            return
        }
        publish(spot,ready:ready)
    }

    private func publish(_ spot:Spot,ready:Bool) {
        let changed = pendingSpot != nil || last?.item != spot.item || last?.leaf != spot.leaf || lastReady != ready ||
                      abs((last?.fraction ?? 0)-spot.fraction) > 0.0001
        let completed = pendingEnd
        pendingSpot = nil
        pendingEnd = nil
        guard changed || completed != nil else { return }
        last = spot
        lastReady = ready
        let ticket = model.jump
        DispatchQueue.main.async { [weak self] in
            guard let self,!self.closed,self.model.jump == ticket else { return }
            if let completed,completed.id != spot.item { self.model.reachedEnd(completed) }
            if changed { self.model.changed(spot,ready) }
            if let completed,completed.id == spot.item { self.model.reachedEnd(completed) }
        }
    }

    private func recycle(_ cell:LeafView) {
        cell.recycle()
        if reusable.count < 8 {
            cell.isHidden = true
            reusable.append(cell)
        } else { cell.removeFromSuperview() }
    }
    private func render(_ cell:ReadingLane.Cell) {
        let key = cell.content.key
        switch cell.content {
        case let .boundary(info):
            let target = missing(info)
            let card:ChapterCard
            if let current = cards[key] { card = current }
            else {
                card = ChapterCard(frame:cell.frame)
                card.proceed = { [weak self] in self?.activate(info,back:self?.model.start.item == info.new.id) }
                cards[key] = card
                track.addSubview(card)
            }
            if card.frame != cell.frame { card.frame = cell.frame }
            card.configure(info,hint:target.flatMap{model.hints[$0.id]})
        case let .page(_,leaf,_):
            let width = PageWindow.width(bounds.size,scale:traitCollection.displayScale,ratio:leaf.ratio,vertical:vertical)
            if let old = active[key],old.source == leaf.url {
                if old.frame != cell.frame {
                    old.frame = cell.frame
                    old.position(screenRect)
                }
                return
            }
            if let old = active.removeValue(forKey:key) { recycle(old) }
            let v = reusable.popLast() ?? LeafView(frame:cell.frame)
            v.frame = cell.frame
            v.isHidden = false
            if v.superview == nil { track.addSubview(v) }
            v.onLoad = { [weak self,weak v] in
                guard let self,let v,self.screenRect.intersects(v.frame) else { return }
                self.setNeedsLayout()
            }
            active[key] = v
            v.configure(leaf.url,width:width,visible:screenRect.intersects(cell.frame),trace:trace)
        }
    }
}
