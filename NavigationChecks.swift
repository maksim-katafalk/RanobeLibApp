#if NAVIGATION_TESTS && targetEnvironment(simulator)
import SwiftUI

// A standalone simulator fixture. Only the production surface and bar modifiers
// are linked, so the check never opens an account or makes a network request.
enum Accent {
    static let standard = 0
    static func color(_ index:Int) -> Color { .primary }
}
@main struct NavigationChecks:App {
    var body:some Scene { WindowGroup { NavigationFixture() } }
}

private struct NavigationFixture:View {
    @State private var step = 0
    var body:some View {
        ZStack {
            if step == 0 {
                TabView {
                    NavigationStack {
                        ScrollView { Color.clear.frame(height:1500) }
                            .oledSurface(plain:true).navigationTitle("Библиотека")
                    }.tabItem { Label("Библиотека",systemImage:"books.vertical") }
                }
            } else {
                NavigationStack {
                    (step == 3 ? Color.black : Color.white).ignoresSafeArea()
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) { Button("Закрыть",systemImage:"xmark") {} }
                            ToolbarItem(placement:.principal) {
                                VStack(spacing:2) {
                                    Text("Том 10 · Глава 68").font(.subheadline.bold()).foregroundStyle(Color.primary)
                                    Text("Перевод").font(.caption2).foregroundStyle(Color.primary.opacity(0.82))
                                }
                            }
                            ToolbarItem(placement:.topBarTrailing) { Button("Закладка",systemImage:"bookmark") {} }
                        }
                        .modifier(ReaderNavigationBar(visible:step != 2))
                }.tint(.primary)
            }
        }
        .environment(\.appOLED,step <= 1)
        .preferredColorScheme(step == 3 ? .light : .dark)
        .task {
            var results = [String]()
            for i in 0...3 {
                step = i
                do { try await Task.sleep(for:.milliseconds(1300)) } catch { return }
                guard let window = UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first?.keyWindow else { return }
                results.append(snapshot(window,i))
            }
            try? results.joined(separator:"\n").write(to:URL.documentsDirectory.appendingPathComponent("result.txt"),atomically:true,encoding:.utf8)
        }
    }

    // Sample just below the status area. With no other content in this band,
    // a covered title or a transparent bar fails the foreground/background test.
    private func snapshot(_ window:UIWindow,_ i:Int) -> String {
        let w = Int(window.bounds.width), h = i == 0 ? 145 : 44
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size:CGSize(width:w,height:h),format:format).image { context in
            context.cgContext.translateBy(x:0,y:-window.safeAreaInsets.top)
            window.drawHierarchy(in:window.bounds,afterScreenUpdates:true)
        }
        var pixels = [UInt8](repeating:0,count:w*h)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data:raw.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                                    space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
            context.draw(image.cgImage!,in:CGRect(x:0,y:0,width:w,height:h))
        }
        let dark = pixels.filter { $0 < 65 }.count
        let light = pixels.filter { $0 > 190 }.count
        let centerInk = pixels.indices.filter { k in
            (w/4 ..< w*3/4).contains(k%w) && (i == 3 ? pixels[k] < 65 : pixels[k] > 190)
        }.count
        let ok:Bool
        switch i {
        case 0: ok = dark > w*h/2 && light > 300
        case 1: ok = dark > w*h/2 && centerInk > 50
        case 2: ok = light > w*h*95/100
        default: ok = light > w*h/2 && centerInk > 50
        }
        let test = ["OLED large title","white page dark bar","hidden bar","black page light bar"][i]
        return "\(ok ? "PASS" : "FAIL") \(test) dark=\(dark) light=\(light) centerInk=\(centerInk)"
    }
}
#endif
