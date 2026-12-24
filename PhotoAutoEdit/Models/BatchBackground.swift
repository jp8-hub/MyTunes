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
        epoch += 1
        isInBackground = toBackground
        PhotoEditor.useCPU = toBackground
        Diag.log("Batch: app \(toBackground ? "in the background, rendering on the processor" : "back in front")")
    }

    func progress(done: Int) {
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(done)
            task.updateTitle("Tuning your photos", subtitle: "\(done) of \(total) done")
        }
    }

    func end(success: Bool) {
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(total)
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
            task.progress.totalUnitCount = Int64(total)
            task.expirationHandler = {
                // iOS needs the time back: the rest is done when the user returns.
                Task { @MainActor in Diag.log("Batch: background time ended by iOS") }
            }
            Task { @MainActor in
                guard let self else { task.setTaskCompleted(success: false); return }
                self.task = task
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
