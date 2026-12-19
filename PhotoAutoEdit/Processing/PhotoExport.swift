import CoreImage
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// What a picked photo file carries besides its pixels: date, place, camera details, and the HDR
/// gain map (the extra brightness information iPhone photos have), so the edited copy keeps them.
struct PhotoOrigin {
    /// The file's metadata (EXIF, GPS, TIFF, IPTC, Apple's), already set to "upright".
    var properties: [String: Any]
    /// The original was HEIC: the edited copy is HEIC too.
    var isHEIC: Bool
    /// The HDR gain map, turned upright like the photo, when the original has one.
    var gainMap: CIImage?

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
        let orientation = (properties[kCGImagePropertyOrientation as String] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        // The edited pixels are upright and have their own size.
        for key in [kCGImagePropertyOrientation, kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight,
                    kCGImagePropertyDepth, kCGImagePropertyHasAlpha, kCGImagePropertyColorModel, kCGImagePropertyProfileName] {
            properties.removeValue(forKey: key as String)
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension as String)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension as String)
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        self.properties = properties
        isHEIC = UTType(type)?.conforms(to: .heic) == true || UTType(type)?.conforms(to: .heif) == true
        gainMap = CIImage(data: data, options: [.auxiliaryHDRGainMap: true])?.oriented(orientation)
    }

    /// The date the photo was taken, if the file says.
    var dateTaken: String? {
        (properties[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifDateTimeOriginal as String] as? String
    }

    var hasLocation: Bool { properties[kCGImagePropertyGPSDictionary as String] != nil }
}

enum PhotoExport {
    /// Writes the edited photo next to its metadata: HEIC (with the HDR gain map) when the original
    /// was HEIC, otherwise JPEG. `crop` is the part of the original that was kept (0...1,
    /// top-left), so the gain map is cut the same way. Returns the file, or nil.
    static func write(_ image: CGImage, origin: PhotoOrigin?, crop: CGRect? = nil, to folder: URL, name: String) -> URL? {
        let isHEIC = origin?.isHEIC ?? false
        let url = folder.appendingPathComponent(name + (isHEIC ? ".heic" : ".jpg"))
        try? FileManager.default.removeItem(at: url)
        var ci = CIImage(cgImage: image)
        if let properties = origin?.properties { ci = ci.settingProperties(properties) }
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var options: [CIImageRepresentationOption: Any] = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
        if isHEIC, var gain = origin?.gainMap {
            if let crop, crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
                let e = gain.extent
                let rect = CGRect(x: e.minX + crop.minX * e.width, y: e.minY + (1 - crop.maxY) * e.height,
                                  width: crop.width * e.width, height: crop.height * e.height)
                gain = gain.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            }
            options[.hdrGainMapImage] = gain
        }
        do {
            if isHEIC {
                try PhotoEditor.context.writeHEIFRepresentation(of: ci, to: url, format: .RGBA8, colorSpace: space, options: options)
            } else {
                try PhotoEditor.context.writeJPEGRepresentation(of: ci, to: url, colorSpace: space, options: options)
            }
            return url
        } catch {
            Diag.error("export", error)
            // HEIC not possible here: JPEG with the same metadata.
            guard isHEIC else { return nil }
            let jpeg = folder.appendingPathComponent(name + ".jpg")
            do {
                try PhotoEditor.context.writeJPEGRepresentation(of: ci, to: jpeg, colorSpace: space, options: [:])
                return jpeg
            } catch { return nil }
        }
    }

    enum SaveResult: Equatable { case saved(Int), noPermission, failed }

    /// Adds the files to the photo library: asks for permission first and reports what really happened.
    static func saveToPhotos(_ files: [URL]) async -> SaveResult {
        guard !files.isEmpty else { return .failed }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .noPermission }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for file in files {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = file.lastPathComponent
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: options)
                }
            }
            return .saved(files.count)
        } catch {
            Diag.error("save to Photos", error)
            return .failed
        }
    }

    static func message(for result: SaveResult) -> String {
        switch result {
        case .saved(let n): return n == 1 ? "Saved to your Photos." : "Saved \(n) photos to your Photos."
        case .noPermission: return "MyTune isn't allowed to add photos. You can allow it in Settings › MyTune › Photos."
        case .failed: return "Sorry, the photo couldn't be saved. Please try again."
        }
    }
}
