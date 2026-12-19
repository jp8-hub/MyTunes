import AVFoundation
import CoreImage
import Foundation

/// The movie half of a Live Photo: every frame through `edit`, everything else kept exactly
/// (sound, the "still image time" marker and the content identifier that pairs it with its photo).
enum LiveMovie {
    enum Failure: Error { case unreadable, unwritable, cancelled }

    /// The upright size of the movie's frames.
    static func frameSize(of url: URL) async -> CGSize? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize), let t = try? await track.load(.preferredTransform) else { return nil }
        let r = CGRect(origin: .zero, size: natural).applying(t)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }

    /// Every frame of the movie, upright, as a picture (for measuring before editing).
    /// Frames are handed over one at a time and never kept.
    static func forEachFrame(_ input: URL, body: (CGImage, Int) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let natural = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw Failure.unreadable }
        let (toUpright, size) = upright(natural, transform)
        var index = 0
        while let sample = out.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            autoreleasepool {
                let frame = CIImage(cvPixelBuffer: buffer).transformed(by: toUpright)
                let placed = frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY))
                if let cg = PhotoEditor.context.createCGImage(placed, from: CGRect(origin: .zero, size: size)) { body(cg, index) }
            }
            index += 1
        }
    }

    /// From the movie's stored frames (Core Image, y up) to upright frames, and the upright size.
    static func upright(_ natural: CGSize, _ transform: CGAffineTransform) -> (CGAffineTransform, CGSize) {
        let box = CGRect(origin: .zero, size: natural).applying(transform)
        let toUpright = transform.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
        func flip(_ h: CGFloat) -> CGAffineTransform { CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h) }
        let size = CGSize(width: abs(box.width), height: abs(box.height))
        return (flip(natural.height).concatenating(toUpright).concatenating(flip(size.height)), size)
    }

    /// Writes the edited movie to `output`. `edit` gets each upright frame (bottom-left origin,
    /// frame pixels) and returns the edited one. `progress` goes from 0 to 1.
    static func process(_ input: URL, to output: URL,
                        edit: @escaping (CIImage, Int) -> CIImage,
                        progress: @escaping (Double) -> Void = { _ in },
                        cancelled: @escaping () -> Bool = { false }) async throws {
        let asset = AVURLAsset(url: input)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let duration = try await asset.load(.duration)
        let natural = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let fps = try await video.load(.nominalFrameRate)
        let metadata = try await asset.load(.metadata)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let timed = try await asset.loadTracks(withMediaType: .metadata)

        try? FileManager.default.removeItem(at: output)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        writer.metadata = metadata   // keeps the content identifier that pairs movie and photo

        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: natural.width, AVVideoHeightKey: natural.height])
        videoIn.transform = transform
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: natural.width, kCVPixelBufferHeightKey as String: natural.height])
        writer.add(videoIn)

        // Sound and the timed markers are copied as they are.
        var passes: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        if let audio {
            let o = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
            if reader.canAdd(o) {
                reader.add(o)
                let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: try await audio.load(.formatDescriptions).first)
                if writer.canAdd(i) { writer.add(i); passes.append((o, i)) }
            }
        }
        for track in timed {
            let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(o) else { continue }
            reader.add(o)
            let i = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: try await track.load(.formatDescriptions).first)
            if writer.canAdd(i) { writer.add(i); passes.append((o, i)) }
        }

        guard reader.startReading() else { throw Failure.unreadable }
        guard writer.startWriting() else { throw Failure.unwritable }
        writer.startSession(atSourceTime: .zero)

        // Upright frames for the editor, back to the movie's own orientation for writing.
        let (ciToUpright, _) = upright(natural, transform)
        let back = ciToUpright.inverted()

        let total = max(1, Double(fps) * duration.seconds)
        var index = 0
        while let sample = videoOut.copyNextSampleBuffer() {
            if cancelled() { reader.cancelReading(); writer.cancelWriting(); throw Failure.cancelled }
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            try autoreleasepool {
                let frame = CIImage(cvPixelBuffer: buffer).transformed(by: ciToUpright)
                let moved = frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY))
                let edited = edit(moved, index).cropped(to: moved.extent)
                    .transformed(by: CGAffineTransform(translationX: frame.extent.minX, y: frame.extent.minY))
                    .transformed(by: back)
                guard let pool = adaptor.pixelBufferPool else { throw Failure.unwritable }
                var out: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                guard let out else { throw Failure.unwritable }
                PhotoEditor.context.render(edited.cropped(to: CGRect(origin: .zero, size: natural)), to: out)
                while !videoIn.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
                adaptor.append(out, withPresentationTime: time)
            }
            index += 1
            progress(min(0.98, Double(index) / total))
        }
        videoIn.markAsFinished()
        for (o, i) in passes {
            while let s = o.copyNextSampleBuffer() {
                while !i.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
                i.append(s)
            }
            i.markAsFinished()
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.unwritable }
        progress(1)
    }
}
