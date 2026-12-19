import AVFoundation
import CoreImage
import Photos
import UIKit

/// Live Photo check with a made-up Live Photo (a test photo moved like a hand-held camera, as a
/// movie paired to the photo). Nothing is read from or written to the photo library.
extension SelfTest {
    static func testLivePhoto() async {
        let names = ["selftest-portrait.jpg", "selftest-group.jpg"]
        for name in names {
            guard let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
                  let photo = UIImage(data: data)?.resized(maxSide: 1440), let cg = photo.cgImage else { continue }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livetest-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let id = UUID().uuidString
            let movie = folder.appendingPathComponent("in.mov"), still = folder.appendingPathComponent("in.jpg")
            let frames = 45
            func motion(_ k: Int) -> CGAffineTransform {
                let c = CGPoint(x: CGFloat(cg.width) / 2, y: CGFloat(cg.height) / 2), d = Double(k)
                let s = 1 + 0.015 * sin(0.3 * d), a = 0.01 * sin(0.21 * d)
                return CGAffineTransform(translationX: -c.x, y: -c.y).concatenating(CGAffineTransform(rotationAngle: a))
                    .concatenating(CGAffineTransform(scaleX: s, y: s))
                    .concatenating(CGAffineTransform(translationX: c.x + 14 * sin(0.5 * d), y: c.y + 9 * cos(0.37 * d)))
            }
            let source = CIImage(cgImage: cg)
            guard await writeMovie(source, frames: frames, motion: motion, id: id, to: movie),
                  let dest = CGImageDestinationCreateWithURL(still as CFURL, "public.jpeg" as CFString, 1, nil) else {
                record("live \(name) made-up Live Photo", false, "couldn't write the test movie"); continue
            }
            CGImageDestinationAddImage(dest, cg, nil); CGImageDestinationFinalize(dest)
            _ = LiveExport.stamp(id, into: still)

            let analysis = PhotoAnalysis.analyze(cg)
            var recipe = SelfTest.recipe(nil, 0)
            for (f, v) in [(EditFeature.noseWidth, -0.7), (.faceWidth, -0.5), (.smoothSkin, 0.6), (.eyeColour, 0.6),
                           (.blush, 0.5), (.lipColour, 0.5), (.exposure, 0.2)] as [(EditFeature, Double)] {
                recipe[f] = FeatureSetting(enabled: true, amount: v, option: recipe[f].option)
            }
            let out = folder.appendingPathComponent("out.mov")
            let before = footprintMB(), start = Date()
            var peak = before
            let sampler = Task.detached { while !Task.isCancelled { peak = max(peak, footprintMB()); try? await Task.sleep(nanoseconds: 20_000_000) } }
            var lastProgress = 0.0, steady = true
            do {
                try await LiveExport.renderMovie(movie, keyAnalysis: analysis, keyImage: source, recipe: recipe, to: out,
                                                 progress: { p in if p + 0.001 < lastProgress { steady = false }; lastProgress = p })
            } catch {
                sampler.cancel()
                record("live \(name) movie", false, "failed: \(error)"); continue
            }
            sampler.cancel()
            let seconds = -start.timeIntervalSinceNow
            // Every edited frame must match the same frame edited with the true face position (the
            // made-up motion), so codec differences cancel out: the edit follows the face.
            let live = LiveTune.liveRecipe(recipe).recipe
            var inputs: [Int: CGImage] = [:]
            try? await LiveMovie.forEachFrame(movie) { frame, k in if k % 5 == 2 { inputs[k] = frame } }
            let box = analysis.faces.map(\.bounds).reduce(CGRect.null) { $0.union($1) }
                .insetBy(dx: -20, dy: -20).intersection(source.extent)
            var worst = 0.0, editShows = 1e9, count = 0
            try? await LiveMovie.forEachFrame(out) { frame, k in
                count += 1
                guard let input = inputs[k] else { return }
                let m = motion(k)
                let plain = CIImage(cgImage: input)
                let size = plain.extent.size
                let truth = PhotoEditor.render(plain, analysis: analysis.transformed(by: m, size: size), recipe: live)
                let region = box.applying(m).insetBy(dx: 8, dy: 8).intersection(CGRect(origin: .zero, size: size))
                let got = CIImage(cgImage: frame)
                worst = max(worst, meanDiff(got, truth, in: region))
                editShows = min(editShows, meanDiff(truth, plain, in: region))
            }
            let paired = await LiveExport.contentIdentifier(of: out) == id && LiveExport.contentIdentifier(ofPhoto: still) == id
            let plays = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                var finished = false
                PHLivePhoto.request(withResourceFileURLs: [still, out], placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { photo, info in
                    guard !finished else { return }
                    if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true && photo != nil { return }
                    finished = true; done.resume(returning: photo != nil)
                }
            }
            let ok = count == frames && worst < max(3, editShows * 0.4) && paired && plays && steady && peak - before < 900 && seconds < 40
            record("live \(name) Live Photo", ok, String(format: "%d/%d frames, edit follows the face within %.1f (edit itself %.1f), paired %@, plays %@, %.1f s, extra memory %.0f MB",
                                                          count, frames, worst, editShows, paired ? "yes" : "NO", plays ? "yes" : "NO", seconds, peak - before))
        }
    }

    /// Mean colour difference (0-255) of two images in a rect.
    private static func meanDiff(_ a: CIImage, _ b: CIImage, in rect: CGRect) -> Double {
        guard !rect.isEmpty else { return 0 }
        let diff = a.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: b])
        let avg = diff.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        var px = [Float](repeating: 0, count: 4)
        PhotoEditor.context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return Double(px[0] + px[1] + px[2]) / 3 * 255
    }

    /// A short movie like a Live Photo's (30 fps, HEVC), with the pairing identifier.
    private static func writeMovie(_ image: CIImage, frames: Int, motion: (Int) -> CGAffineTransform, id: String, to url: URL) async -> Bool {
        let w = Int(image.extent.width) & ~1, h = Int(image.extent.height) & ~1
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataContentIdentifier; item.value = id as NSString; item.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [item]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes:
            [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        for k in 0..<frames {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { return false }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return false }
            // The same coordinates as the analysis (Core Image's).
            let m = motion(k)
            let frame = image.clampedToExtent().transformed(by: m).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            PhotoEditor.context.render(frame, to: buffer)
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(k), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}
