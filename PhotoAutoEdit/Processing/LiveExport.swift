import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Photos

/// Making and saving an edited Live Photo: the tuned key photo plus the tuned movie, paired.
enum LiveExport {
    /// The movie with the tune on every frame. Two passes: first the face is followed through all
    /// frames (so the smoothing can look ahead and never lags), then every frame is edited.
    /// - Parameters:
    ///   - keyAnalysis: the analysis the still edit used (any size; it is scaled to the frames).
    ///   - keyImage: the unedited key photo (any size), to line the photo up with the movie.
    static func renderMovie(_ video: URL, keyAnalysis: PhotoAnalysis, keyImage: CIImage, recipe: EditRecipe,
                            to output: URL, progress: @escaping (Double) -> Void,
                            cancelled: @escaping () -> Bool = { false }) async throws {
        guard let size = await LiveMovie.frameSize(of: video) else { throw LiveMovie.Failure.unreadable }
        let live = LiveTune.liveRecipe(recipe).recipe
        // The key photo at the movie's size, centred like the tracker places it.
        let s = min(size.width / keyImage.extent.width, size.height / keyImage.extent.height)
        let scaled = keyImage.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let placed = scaled.transformed(by: CGAffineTransform(translationX: (size.width - scaled.extent.width) / 2 - scaled.extent.minX,
                                                              y: (size.height - scaled.extent.height) / 2 - scaled.extent.minY))
        let keyCG = PhotoEditor.context.createCGImage(placed.clampedToExtent(), from: CGRect(origin: .zero, size: size))
        let tracker = LiveFaceTracker(keyAnalysis: keyAnalysis, frameSize: size, keyImage: keyCG)
        let needsFaces = !tracker.key.faces.isEmpty
        if needsFaces {
            try await LiveMovie.forEachFrame(video) { frame, _ in
                tracker.measure(frame)
                progress(min(0.3, Double(tracker.measuredFrames) / 90 * 0.3))
            }
            tracker.finishMeasuring()
        }
        try await LiveMovie.process(video, to: output, edit: { frame, i in
            let analysis = needsFaces ? tracker.analysis(at: i) : tracker.key
            return PhotoEditor.render(frame, analysis: analysis, recipe: live)
        }, progress: { progress(0.3 + 0.7 * $0) }, cancelled: cancelled)
        Diag.log("Live movie: \(tracker.measuredFrames) frames, face lost in \(tracker.lostFrames)")
    }

    /// The identifier that pairs a Live Photo's movie with its photo.
    static func contentIdentifier(of video: URL) async -> String? {
        let asset = AVURLAsset(url: video)
        guard let items = try? await asset.load(.metadata) else { return nil }
        for item in items where item.identifier == .quickTimeMetadataContentIdentifier {
            if let value = try? await item.load(.stringValue) { return value }
        }
        return nil
    }

    static func contentIdentifier(ofPhoto url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let apple = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] else { return nil }
        return apple["17"] as? String
    }

    /// Makes sure the photo carries the movie's identifier (Photos pairs them by it).
    static func stamp(_ identifier: String, into url: URL) -> Bool {
        if contentIdentifier(ofPhoto: url) == identifier { return true }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(source) else { return false }
        var props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
        var apple = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
        apple["17"] = identifier
        props[kCGImagePropertyMakerAppleDictionary as String] = apple
        props[kCGImageDestinationLossyCompressionQuality as String] = 0.92
        let tmp = url.deletingLastPathComponent().appendingPathComponent("stamped-" + url.lastPathComponent)
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { return false }
        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return false }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.moveItem(at: tmp, to: url)
        return contentIdentifier(ofPhoto: url) == identifier
    }

    /// Adds photo and movie to the library as one Live Photo (asks for "add only" permission).
    static func save(photo: URL, video: URL) async -> PhotoExport.SaveResult {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .noPermission }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: photo, options: nil)
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .pairedVideo, fileURL: video, options: options)
            }
            return .saved(1)
        } catch {
            Diag.error("save Live Photo", error)
            return .failed
        }
    }

    /// For the Photos app's "Edit with MyTune": the Live Photo saved with the tune on the photo and
    /// on every movie frame (face followed frame by frame). `still` is the edited still, upright.
    static func saveEdited(_ input: PHContentEditingInput, still: OneStep.Result, recipe: EditRecipe,
                           to output: PHContentEditingOutput, completion: @escaping (Bool) -> Void) {
        guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else {
            SharedStore.trace("live: no editing context"); completion(false); return
        }
        let orientation = context.orientation
        let live = LiveTune.liveRecipe(recipe).recipe
        let stillImage = CIImage(cgImage: still.image)
        let keyImage = CIImage(cgImage: still.preview)
        var tracker: LiveFaceTracker?
        let lock = NSLock()
        context.frameProcessor = { frame, _ in
            let raw = frame.image
            let upright = raw.oriented(orientation)
            let placed = upright.transformed(by: CGAffineTransform(translationX: -upright.extent.minX, y: -upright.extent.minY))
            let edited: CIImage
            if frame.type == .photo {
                // The still edit, at this frame's size.
                let sx = placed.extent.width / stillImage.extent.width, sy = placed.extent.height / stillImage.extent.height
                edited = stillImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            } else {
                lock.lock(); defer { lock.unlock() }
                if tracker == nil {
                    // The key photo at the movie's size, centred, as the tracker expects.
                    let size = placed.extent.size
                    let s = min(size.width / keyImage.extent.width, size.height / keyImage.extent.height)
                    let k = keyImage.transformed(by: CGAffineTransform(scaleX: s, y: s))
                    let c = k.transformed(by: CGAffineTransform(translationX: (size.width - k.extent.width) / 2, y: (size.height - k.extent.height) / 2))
                    tracker = LiveFaceTracker(keyAnalysis: still.analysis, frameSize: size,
                                              keyImage: PhotoEditor.context.createCGImage(c.clampedToExtent(), from: CGRect(origin: .zero, size: size)))
                }
                guard let tracker, let cg = PhotoEditor.context.createCGImage(placed, from: placed.extent) else { return raw }
                let analysis = tracker.key.faces.isEmpty ? tracker.key : tracker.analysis(for: cg)
                edited = PhotoEditor.render(placed, analysis: analysis, recipe: live).cropped(to: placed.extent)
            }
            // Back to the frame's own orientation and place.
            let inverse: CGImagePropertyOrientation = orientation == .right ? .left : orientation == .left ? .right : orientation
            let back = edited.oriented(inverse)
            return back.transformed(by: CGAffineTransform(translationX: raw.extent.minX - back.extent.minX, y: raw.extent.minY - back.extent.minY))
        }
        context.saveLivePhoto(to: output, options: nil) { ok, error in
            if let error {
                Diag.error("save edited Live Photo", error)
                let ns = error as NSError
                SharedStore.trace("live: save failed, \(ns.domain) \(ns.code)")
            }
            completion(ok)
        }
    }
}
