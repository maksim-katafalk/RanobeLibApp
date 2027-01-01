import Foundation

enum ConnectionNotice {
    static let offline = "Нет подключения к интернету"
    static let unreachable = "Не удаётся связаться с RanobeLib"
    static func network(_ error:Error,online:Bool?) -> String? {
        guard let e = error as? URLError else { return nil }
        if e.code == .notConnectedToInternet || online == false { return offline }
        if e.code == .dataNotAllowed { return "Мобильные данные недоступны. Подключитесь к Wi-Fi." }
        if e.code == .timedOut { return "RanobeLib не ответил вовремя" }
        return unreachable
    }
    static func http(_ status:Int) -> String? {
        switch status {
        case 401: return "Сессия истекла. Войдите в RanobeLib снова."
        case 403: return "RanobeLib ограничил доступ к этим данным."
        case 429: return "Слишком много запросов к RanobeLib. Повторите позже."
        case 500...599: return "RanobeLib временно недоступен (HTTP \(status))."
        default: return nil
        }
    }
}
// Shared by the profile and discover feed. Ignore late replies from a previous path.
struct NetworkCycle {
    private(set) var online:Bool?
    private(set) var revision = 0
    mutating func update(_ available:Bool,force:Bool = false) {
        if available != online || force { revision += 1 }
        online = available
    }
    func accepts(_ value:Int) -> Bool { value == revision && online == true }
}

#if CONNECTIVITY_TESTS
@main enum NetworkChecks {
    static func main() {
        precondition(ConnectionNotice.network(URLError(.notConnectedToInternet),online:true) == ConnectionNotice.offline)
        precondition(ConnectionNotice.network(URLError(.cannotConnectToHost),online:false) == ConnectionNotice.offline)
        precondition(ConnectionNotice.network(URLError(.cannotFindHost),online:true) == ConnectionNotice.unreachable)
        precondition(ConnectionNotice.network(URLError(.timedOut),online:true) != ConnectionNotice.offline)
        precondition(Set([401,403,429,503].compactMap(ConnectionNotice.http)).count == 4)
        precondition(ConnectionNotice.http(200) == nil)
        var cycle = NetworkCycle()
        cycle.update(false)
        precondition(cycle.online == false)
        cycle.update(true)
        let first = cycle.revision
        cycle.update(true)
        precondition(cycle.accepts(first))
        cycle.update(false)
        cycle.update(true)
        precondition(!cycle.accepts(first))
        let old = cycle.revision
        cycle.update(true,force:true)
        precondition(!cycle.accepts(old) && cycle.accepts(cycle.revision))
        print("Connectivity checks passed")
    }
}
#endif
