import SwiftUI
import SafariServices

struct InAppSafari:UIViewControllerRepresentable {
    let url:URL
    @Environment(\.appOLED) private var oled
    @Environment(\.dismiss) private var dismiss
    @AppStorage("accent") private var accent = Accent.standard
    func makeCoordinator() -> Coordinator { Coordinator(done:dismiss) }
    func makeUIViewController(context:Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.barCollapsingEnabled = true
        let browser = SFSafariViewController(url:url,configuration:config)
        browser.preferredControlTintColor = UIColor(Accent.color(accent))
        browser.preferredBarTintColor = oled ? .black : nil
        browser.dismissButtonStyle = .close
        browser.delegate = context.coordinator
        return browser
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context) {
        controller.preferredBarTintColor = oled ? .black : nil
    }
    final class Coordinator:NSObject,SFSafariViewControllerDelegate {
        let done:DismissAction
        init(done:DismissAction) { self.done = done }
        func safariViewControllerDidFinish(_ controller:SFSafariViewController) {
            Task { @MainActor in self.done() }
        }
        func safariViewController(_ controller:SFSafariViewController,didCompleteInitialLoad didLoadSuccessfully:Bool) {
            if !didLoadSuccessfully {
                Task { @MainActor in EventLog.shared.write(.network,"Браузер не открыл страницу",failed:true) }
            }
        }
    }
}

struct WebLink:View {
    let title:String
    let destination:URL
    let symbol:String
    @State private var visible = false
    init(_ title:String,destination:URL,symbol:String = "safari") {
        self.title = title; self.destination = destination; self.symbol = symbol
    }
    var body:some View {
        Button { visible = true } label: {
            HStack {
                AccentRow(title,systemImage:symbol)
                Spacer(minLength:6)
                Image(systemName:"arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
        }.disabled(destination.scheme?.lowercased() != "https")
        .fullScreenCover(isPresented:$visible) { InAppSafari(url:destination).ignoresSafeArea() }
    }
}
