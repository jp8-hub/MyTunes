import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Removes people and things with LaMa, an inpainting AI model (Apache-2.0) that runs on the
/// phone: no server, no cost per photo. The model works on 800 × 800 pictures, so each area
/// to remove is cut out with some surroundings, filled by the model, and blended back
/// into the full photo. Only the removed area changes.
enum NeuralInpainter {
    static let side = 800

    /// The model, loaded once. Nil when it is missing (then the older patch fill is used).
    nonisolated(unsafe) private static var cached: MLModel?
    nonisolated(unsafe) private static var triedLoading = false
    private static let lock = NSLock()
    /// Whether the last `fill` really used the model (for the self-test and logs).
    nonisolated(unsafe) static var lastFillUsedModel = false
    nonisolated(unsafe) static var computeUnitsName = "-"

    static var model: MLModel? {
        lock.lock(); defer { lock.unlock() }
        if triedLoading { return cached }
        triedLoading = true
        let config = MLModelConfiguration()
        #if targetEnvironment(simulator)
        config.computeUnits = .cpuOnly   // the simulator has no Neural Engine or Metal graph support
        #else
        config.computeUnits = ProcessInfo.processInfo.environment["LAMA_CPU"] != nil ? .cpuOnly : .all
        #endif
        if let url = Bundle.main.url(forResource: "LaMa", withExtension: "mlmodelc") {
            do { cached = try MLModel(contentsOf: url, configuration: config) } catch {
                Diag.error("LaMa load (\(config.computeUnits.rawValue))", error)
            }
            // Some phones can't run every layer on the Neural Engine: try the GPU, then the CPU.
            for units in [MLComputeUnits.cpuAndGPU, .cpuOnly] where cached == nil {
                config.computeUnits = units
                do { cached = try MLModel(contentsOf: url, configuration: config) } catch {
                    Diag.error("LaMa load (\(units.rawValue))", error)
                }
            }
            computeUnitsName = ["cpuOnly", "cpuAndGPU", "all", "cpuAndNeuralEngine"][min(3, max(0, config.computeUnits.rawValue))]
            Diag.log("LaMa model \(cached != nil ? "loaded" : "NOT loaded"), compute units \(computeUnitsName)")
        } else if Bundle.main.bundleIdentifier != nil, ProcessInfo.processInfo.environment["LAMA_MODEL"] == nil {
            Diag.log("LaMa.mlmodelc is missing from the app bundle")
        }
        if cached == nil, let path = ProcessInfo.processInfo.environment["LAMA_MODEL"],
                  let compiled = try? MLModel.compileModel(at: URL(fileURLWithPath: path)) {
            // Mac test harness: compile the downloaded package.
            cached = try? MLModel(contentsOf: compiled, configuration: config)
        }
        return cached
    }

    /// Only one fill at a time: each one needs a few hundred MB, and fast tapping must never start
    /// several side by side.
    private static let runLock = NSLock()

    /// Fills `hole` (white = remove). `protect` (white) is never changed. Returns nil if the model is missing.
    static func fill(_ image: CIImage, hole: CIImage, protect: CIImage?) -> CIImage? {
        runLock.lock(); defer { runLock.unlock() }
        return autoreleasepool { fillLocked(image, hole: hole, protect: protect) }
    }

    private static func fillLocked(_ image: CIImage, hole: CIImage, protect: CIImage?) -> CIImage? {
        lastFillUsedModel = false
        guard let model else { return nil }
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 16, height > 16 else { return image }

        // 1. The hole, grown so outlines, hair and shadows edges go too, minus the protected person.
        let maxSide = CGFloat(max(width, height))
        var holeImage = hole.cropped(to: extent)
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(3, maxSide * 0.007)])
        if let protect {
            let keep = protect.cropped(to: extent).applyingFilter("CIColorInvert")
            holeImage = holeImage.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: keep])
        }
        holeImage = holeImage.cropped(to: extent)
        guard var holeBitmap = GrayBitmap(holeImage, extent: extent) else { return image }
        // The model needs a clear yes/no mask, not soft edges.
        for i in holeBitmap.pixels.indices { holeBitmap.pixels[i] = holeBitmap.pixels[i] > 100 ? 255 : 0 }
        holeImage = CIImage(bitmapData: Data(holeBitmap.pixels), bytesPerRow: width,
                            size: CGSize(width: width, height: height), format: .L8, colorSpace: nil)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))

        // 2. Separate areas get their own cut-out, so small people far apart stay sharp.
        var result = image
        var filledAny = false
        let boxes = regions(of: holeBitmap)
        // Nothing left to remove (for example everything painted was the protected person): done.
        if boxes.isEmpty { lastFillUsedModel = true; return image }
        for box in boxes {
            // Top-left rows → bottom-left Core Image coordinates.
            let ciBox = CGRect(x: extent.minX + box.minX, y: extent.minY + CGFloat(height) - box.maxY,
                               width: box.width, height: box.height)
            if let filled = fillRegion(result, hole: holeImage, box: ciBox, model: model) { result = filled; filledAny = true }
        }
        // Nothing worked (the model failed): let the caller use the older fill instead.
        lastFillUsedModel = filledAny
        if !filledAny { Diag.log("LaMa filled nothing; using the patch fill") }
        return filledAny ? result.cropped(to: extent) : nil
    }

    /// Boxes (top-left rows) around groups of hole pixels, each with surroundings for context.
    static func regions(of hole: GrayBitmap) -> [CGRect] {
        let cell = max(8, max(hole.width, hole.height) / 96)
        let cols = (hole.width + cell - 1) / cell, rows = (hole.height + cell - 1) / cell
        var marked = [Bool](repeating: false, count: cols * rows)
        for y in 0..<hole.height {
            let row = y * hole.width, cy = y / cell
            for x in 0..<hole.width where hole.pixels[row + x] > 100 { marked[cy * cols + x / cell] = true }
        }
        // Connected groups of cells.
        var seen = [Bool](repeating: false, count: cols * rows)
        var boxes: [CGRect] = []
        for start in 0..<(cols * rows) where marked[start] && !seen[start] {
            var stack = [start]; seen[start] = true
            var minX = cols, minY = rows, maxX = 0, maxY = 0
            while let i = stack.popLast() {
                let x = i % cols, y = i / cols
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for dy in -1...1 { for dx in -1...1 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < cols, ny < rows else { continue }
                    let n = ny * cols + nx
                    if marked[n] && !seen[n] { seen[n] = true; stack.append(n) }
                } }
            }
            boxes.append(CGRect(x: minX * cell, y: minY * cell, width: (maxX - minX + 1) * cell, height: (maxY - minY + 1) * cell))
        }
        // Add context: a square about twice the hole's size, kept inside the photo.
        let full = CGRect(x: 0, y: 0, width: hole.width, height: hole.height)
        var crops = boxes.map { box -> CGRect in
            // Small things get plenty of surroundings; big ones less, so the model works closer to full detail.
            let holeSide = max(box.width, box.height)
            let context: CGFloat = holeSide > CGFloat(side) * 0.6 ? 1.45 : 2
            let side = min(holeSide * context + 48, max(full.width, full.height))
            var crop = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
            crop.origin.x = min(max(crop.minX, 0), max(0, full.width - side))
            crop.origin.y = min(max(crop.minY, 0), max(0, full.height - side))
            return crop.intersection(full).integral
        }
        // Merge crops that overlap a lot, so neighbours are filled together.
        var merged = true
        while merged {
            merged = false
            outer: for i in 0..<crops.count {
                for j in (i + 1)..<crops.count {
                    let overlap = crops[i].intersection(crops[j])
                    let smaller = min(crops[i].width * crops[i].height, crops[j].width * crops[j].height)
                    if !overlap.isNull, overlap.width * overlap.height > 0.3 * smaller {
                        crops[i] = crops[i].union(crops[j]); crops.remove(at: j); merged = true
                        break outer
                    }
                }
            }
        }
        return crops
    }

    private static func fillRegion(_ image: CIImage, hole: CIImage, box: CGRect, model: MLModel) -> CIImage? {
        let s = CGFloat(side)
        let toModel = CGAffineTransform(translationX: -box.minX, y: -box.minY)
            .concatenating(CGAffineTransform(scaleX: s / box.width, y: s / box.height))
        let modelRect = CGRect(x: 0, y: 0, width: s, height: s)
        let photoIn = image.clampedToExtent().transformed(by: toModel).cropped(to: modelRect)
        // The mask is made a little bigger again at model size, so no outline is left behind.
        let maskIn = hole.transformed(by: toModel).cropped(to: modelRect)
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 2])
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.3])
            .composited(over: CIImage(color: .black)).cropped(to: modelRect)

        guard let photoBuffer = pixelBuffer(photoIn, format: kCVPixelFormatType_32BGRA),
              let maskBuffer = pixelBuffer(maskIn, format: kCVPixelFormatType_OneComponent8) else {
            Diag.log("LaMa: no pixel buffers"); return nil
        }
        guard let input = try? MLDictionaryFeatureProvider(dictionary: [
                  "image": MLFeatureValue(pixelBuffer: photoBuffer),
                  "mask": MLFeatureValue(pixelBuffer: maskBuffer)
              ]),
              let output = predict(model, input) else { return nil }
        guard let outBuffer = output.featureValue(for: "output")?.imageBufferValue else {
            Diag.log("LaMa: no output image (\(output.featureNames.joined(separator: ",")))")
            return nil
        }

        var filled = CIImage(cvPixelBuffer: outBuffer)
            .transformed(by: toModel.inverted())
            .cropped(to: box)
        // The model works at 800 × 800: a bigger area comes back softer than the photo around it.
        // Sharpen it back so the fill doesn't look smudged.
        let enlarge = box.width / s
        if enlarge > 1.15 {
            filled = filled.clampedToExtent()
                .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: min(6, 1.2 * enlarge),
                                                              kCIInputIntensityKey: min(0.7, 0.3 * enlarge)])
            filled = filled.cropped(to: box)
        }
        // Only the hole takes the model's pixels, with a soft edge.
        let soft = hole.cropped(to: box)
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, box.width / s * 2)])
            .applyingGaussianBlur(sigma: max(1, Double(box.width / s) * 1.5))
            .cropped(to: box)
        let blended = filled.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image.cropped(to: box),
            kCIInputMaskImageKey: soft
        ])
        // Render now, so the next region works on plain pixels.
        guard let cg = PhotoEditor.context.createCGImage(blended.composited(over: image), from: image.extent,
                                                         format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
    }

    private static func predict(_ model: MLModel, _ input: MLFeatureProvider) -> MLFeatureProvider? {
        do { return try model.prediction(from: input) } catch {
            Diag.error("LaMa prediction", error)
            return nil
        }
    }

    private static func pixelBuffer(_ image: CIImage, format: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, side, side, format, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        let space = format == kCVPixelFormatType_OneComponent8 ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        PhotoEditor.context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: side, height: side), colorSpace: space)
        return buffer
    }
}
