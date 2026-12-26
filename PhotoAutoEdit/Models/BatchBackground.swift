import BackgroundTasks
import Foundation
import UIKit

/// Lets the editing of several photos go on when the user leaves the app (iOS 26 and later):
/// iOS shows the progress on the Lock Screen and in the Dynamic Island, and the batch is done
/// when the user comes back. iOS doesn't let a free developer team use the graphics chip in the
/// background, so there the photos are rendered on the processor (slower, the same picture);
/// a photo that was cut off by leaving the app is simply done again.
@MainActor
final class BatchBackground {
    /// Bumped each time the app goes to the background or comes back: a photo rendered across
    /// such a change is redone.
    private(set) var epoch = 0
    private(set) var isInBackground = false
    private var task: AnyObject?
    private var observers: [NSObjectProtocol] = []
    private var total = 0
    private var done = 0
    /// iOS ends a background task that doesn't move forward for a while (it ended ours after about
    /// 20 s, in the middle of one photo): the work inside each photo counts too, in small steps.
    private var heartbeat: Timer?
    private var within = 0
    private static let steps: Int64 = 100

    func begin(total: Int) {
        self.total = total
        let centre = NotificationCenter.default
        observers.append(centre.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.moved(toBackground: true) }
        })
        observers.append(centre.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.moved(toBackground: false) }
        })
        if #available(iOS 26.0, *) { submit(total: total) }
    }

    private func moved(toBackground: Bool) {
        // Only leaving can cut a render off (the graphics chip is taken away mid-photo); a photo
        // rendered on the processor in the background stays good when the user comes back, and
        // used to be thrown away and started over then.
        if toBackground { epoch += 1 }
        isInBackground = toBackground
        PhotoEditor.useCPU = toBackground
        Diag.log("Batch: app \(toBackground ? "in the background, rendering on the processor" : "back in front")")
    }

    func progress(done: Int) {
        self.done = done
        within = 0
        report()
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.updateTitle("Tuning your photos", subtitle: "\(done) of \(total) done")
        }
    }

    private func report() {
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(done) * Self.steps + Int64(within)
        }
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Moves on within the photo being worked on, never past it.
                if self.within < Int(Self.steps) - 5 { self.within += 1 }
                self.report()
            }
        }
    }

    func end(success: Bool) {
        heartbeat?.invalidate()
        heartbeat = nil
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(total) * Self.steps
            task.setTaskCompleted(success: success)
        }
        task = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        PhotoEditor.useCPU = false
    }

    /// Waits until the user is back in the app (for a photo that couldn't be finished in the background).
    func waitForForeground() async {
        while isInBackground { try? await Task.sleep(nanoseconds: 300_000_000) }
    }

    @available(iOS 26.0, *)
    private func submit(total: Int) {
        guard let bundle = Bundle.main.bundleIdentifier else { return }
        let identifier = "\(bundle).batch.\(UUID().uuidString.prefix(8))"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            task.progress.totalUnitCount = Int64(total) * Self.steps
            task.expirationHandler = {
                // iOS needs the time back: the rest is done when the user returns.
                Task { @MainActor in Diag.log("Batch: background time ended by iOS") }
            }
            Task { @MainActor in
                guard let self else { task.setTaskCompleted(success: false); return }
                self.task = task
                self.report()
                self.startHeartbeat()
                Diag.log("Batch: background task running")
            }
        }
        guard registered else { Diag.log("Batch: background task not registered"); return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Tuning your photos",
                                                       subtitle: "0 of \(total) done")
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) } catch {
            Diag.log("Batch: background task not allowed now (\((error as NSError).code))")
        }
    }
}
