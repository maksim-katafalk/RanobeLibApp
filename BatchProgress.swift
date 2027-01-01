import Foundation

enum DownloadPolicy {
    static var wifiOnly:Bool { UserDefaults.standard.bool(forKey:"downloads.wifi") }
    static var parallel:Bool { !UserDefaults.standard.bool(forKey:"downloads.serial") }
    static var background:Bool { !UserDefaults.standard.bool(forKey:"downloads.foreground") }
    static var compress:Bool { UserDefaults.standard.bool(forKey:"downloads.compress") }
    static var autoDelete:Bool { UserDefaults.standard.bool(forKey:"downloads.deleteRead") }
    // Queue enough transfers for iOS to keep going while the process sleeps.
    static func canStage(chapters:Int,remaining:Int) -> Bool {
        if background { return chapters < 24 && (chapters < 5 || remaining < 512) }
        return chapters < (parallel ? 2 : 1)
    }
    static func allowed(wifi:Bool,inBackground:Bool) -> Bool {
        (!wifiOnly || wifi) && (background || !inBackground)
    }
}

struct BatchProgress {
    let count:Int
    var done = 0, failed = 0, percent = 0
    var active:Bool
    var complete:Bool { count > 0 && done == count && failed == 0 && !active }
    init(ids:Set<Int>,pending:Int,errors:Int,pages:[Int:(Int,Int,Int)]) {
        count = ids.count
        active = pending > 0
        let missing = ids.filter { (pages[$0]?.1 ?? 0) <= 0 }.count
        failed = errors + max(0,missing-pending-errors)
        var fraction = 0.0
        for id in ids {
            guard let (loaded,total,bad) = pages[id],total > 0 else { continue }
            if loaded == total { done += 1 }
            if bad > 0 { failed += 1 }
            if loaded+bad < total { active = true }
            fraction += Double(loaded)/Double(total)
        }
        percent = complete ? 100 : min(99,Int(fraction*100/Double(max(1,count))))
    }
}
#if BATCH_TESTS
@main enum BatchChecks {
    static func main() {
        let ids:Set<Int> = [2,3,7]
        let partial = BatchProgress(ids:ids,pending:1,errors:0,pages:[2:(10,10,0),3:(5,10,0)])
        precondition(partial.percent == 50 && !partial.complete && partial.active)
        let failed = BatchProgress(ids:ids,pending:0,errors:0,pages:[2:(10,10,0),7:(1,1,0),3:(9,10,1)])
        precondition(!failed.complete && !failed.active && failed.failed == 1)
        precondition(!BatchProgress(ids:ids,pending:0,errors:1,pages:[2:(1,1,0),7:(1,1,0)]).complete)
        let finished = BatchProgress(ids:ids,pending:0,errors:0,pages:[2:(10,10,0),7:(1,1,0),3:(10,10,0)])
        precondition(finished.complete && finished.percent == 100 && finished.done == 3)
        precondition(!BatchProgress(ids:[],pending:0,errors:0,pages:[:]).complete)
        UserDefaults.standard.set(true,forKey:"downloads.wifi")
        UserDefaults.standard.set(true,forKey:"downloads.foreground")
        precondition(DownloadPolicy.allowed(wifi:true,inBackground:false))
        precondition(!DownloadPolicy.allowed(wifi:false,inBackground:false))
        precondition(!DownloadPolicy.allowed(wifi:true,inBackground:true))
        UserDefaults.standard.removeObject(forKey:"downloads.wifi")
        UserDefaults.standard.removeObject(forKey:"downloads.foreground")
        precondition(DownloadPolicy.allowed(wifi:false,inBackground:true))
        for serial in [true,false] {
            UserDefaults.standard.set(serial,forKey:"downloads.serial")
            for n in 0..<5 { precondition(DownloadPolicy.canStage(chapters:n,remaining:n*160)) }
            precondition(!DownloadPolicy.canStage(chapters:5,remaining:512))
            precondition(!DownloadPolicy.canStage(chapters:24,remaining:120))
        }
        UserDefaults.standard.set(true,forKey:"downloads.foreground")
        precondition(DownloadPolicy.canStage(chapters:1,remaining:15))
        UserDefaults.standard.set(true,forKey:"downloads.serial")
        precondition(!DownloadPolicy.canStage(chapters:1,remaining:15))
        UserDefaults.standard.removeObject(forKey:"downloads.serial")
        UserDefaults.standard.removeObject(forKey:"downloads.foreground")
        print("Batch checks passed, including 5 chapters in both background modes")
    }
}
#endif
