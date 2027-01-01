import SwiftUI

@MainActor final class QuickRouter:ObservableObject {
    enum Destination:String { case downloads = "reader.downloads", search = "reader.search", library = "reader.library", history = "reader.history" }
    static let shared = QuickRouter()
    @Published var pending:Destination?
    @discardableResult func accept(_ item:UIApplicationShortcutItem) -> Bool {
        guard let value = Destination(rawValue:item.type) else { return false }
        pending = value
        return true
    }
}

final class ShortcutScene:NSObject,UIWindowSceneDelegate {
    func windowScene(_ windowScene:UIWindowScene,performActionFor shortcutItem:UIApplicationShortcutItem,
                     completionHandler:@escaping (Bool)->Void) {
        completionHandler(QuickRouter.shared.accept(shortcutItem))
    }
}

extension LifeCycle {
    func application(_ application:UIApplication,configurationForConnecting session:UISceneSession,
                     options:UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { QuickRouter.shared.accept(item) }
        let configuration = UISceneConfiguration(name:nil,sessionRole:session.role)
        configuration.delegateClass = ShortcutScene.self
        return configuration
    }
}
