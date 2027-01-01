import Foundation
#if !TRANSFER_TESTS
import UIKit
import BackgroundTasks
#endif

// The fallback uses data tasks because the system download directory failed.
// Data tasks need process time. Share one assertion across all direct pages,
// then leave a single network processing request for any unfinished work.
@MainActor final class DirectRuntime {
    static let shared = DirectRuntime()
    private var lease:UIBackgroundTaskIdentifier = .invalid
    private var generation = 0
    private var processing:BGProcessingTask?
    private var expired = false
    private var queued = false
    private var registered = false
    private var retry:Task<Void,Never>?
    private var backoff = 2
    private func resetRetry() {
        retry?.cancel()
        retry = nil
        backoff = 2
    }

    func register() {
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier:LifeCycle.directID,using:.main) { task in
            guard let job = task as? BGProcessingTask else { task.setTaskCompleted(success:false); return }
            Task { @MainActor in DirectRuntime.shared.receive(job) }
        }
    }

    private func receive(_ job:BGProcessingTask) {
        queued = false
        resetRetry()
        guard processing == nil,DownloadPolicy.background,!Privacy.isOn else {
            job.setTaskCompleted(success:false)
            return
        }
        processing = job
        expired = false
        endLease()
        job.expirationHandler = { [weak job] in
            Task { @MainActor in
                guard let job,Self.shared.processing === job else { return }
                Self.shared.expire()
            }
        }
        EventLog.shared.write(.download,"iOS возобновила прямую загрузку в фоне")
        #if !TRANSFER_TESTS
        Service.main.watchNetwork()
        #endif
        // On cold launch restoration and Wi-Fi discovery may still be pending.
        // Both notify Shelf. Terminate early if the device has no eligible path.
        Task { @MainActor [weak job] in
            for _ in 0..<50 {
                guard let job,processing === job else { return }
                if Shelf.shared.restored && Shelf.shared.pathKnown { break }
                try? await Task.sleep(for:.milliseconds(100))
            }
            guard let job,processing === job else { return }
            guard Shelf.shared.restored,Shelf.shared.pathKnown else { expire(); return }
            #if TRANSFER_TESTS
            Shelf.shared.schedule()
            #else
            DownloadQueue.shared.wake(Service.main)
            #endif
        }
    }

    private func endLease() {
        let old = lease
        lease = .invalid
        generation &+= 1
        if old != .invalid { UIApplication.shared.endBackgroundTask(old) }
    }
    private func finishJob(_ success:Bool) {
        guard let job = processing else { return }
        processing = nil
        job.expirationHandler = nil
        job.setTaskCompleted(success:success)
    }
    private func requestLater() {
        guard registered,!queued,retry == nil else { return }
        let request = BGProcessingTaskRequest(identifier:LifeCycle.directID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            queued = true
            resetRetry()
        } catch {
            let delay = backoff
            backoff = min(300,delay*2)
            retry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for:.seconds(delay)) } catch { return }
                guard let self,!Task.isCancelled else { return }
                self.retry = nil
                Shelf.shared.schedule()
            }
            EventLog.shared.write(.download,"Не удалось запланировать фоновое продолжение",error:error)
        }
    }
    private func expire() {
        expired = true
        resetRetry()
        Shelf.shared.pauseDirect()
        if DownloadPolicy.background && !Privacy.isOn { requestLater() }
        EventLog.shared.write(.download,"Время прямой загрузки в фоне истекло. Очередь сохранена")
        endLease()
        finishJob(false)
    }

    func permit(pending:Bool,connected:Bool,foreground:Bool) -> Bool {
        if foreground && expired { resetRetry(); expired = false }
        let enabled = pending && DownloadPolicy.background && !Privacy.isOn
        if !enabled {
            if !pending { expired = false }
            if queued {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:LifeCycle.directID)
                queued = false
            }
            resetRetry()
            if lease != .invalid { endLease() }
            finishJob(!pending)
            return foreground && pending && connected && !Privacy.isOn
        }
        if UIApplication.shared.applicationState == .active && processing != nil { finishJob(true) }
        if processing == nil { requestLater() }
        if !connected {
            if lease != .invalid { endLease() }
            if processing != nil && Shelf.shared.pathKnown {
                requestLater()
                finishJob(false)
            }
            return false
        }
        if processing != nil { return true }
        if lease == .invalid && !expired {
            generation &+= 1
            let token = generation
            lease = UIApplication.shared.beginBackgroundTask(withName:"Save direct chapter pages") { [weak self] in
                guard let self, self.generation == token else { return }
                self.expire()
            }
            if lease == .invalid { expired = true }
        }
        return foreground || lease != .invalid
    }
}
