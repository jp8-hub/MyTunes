import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A Live Photo picked in MyTune: its photo and its movie, copied into a temporary folder.
/// Only the picked photo is read (no access to the rest of the library is needed).
struct LiveSource {
    var photo: URL
    var video: URL
    var identifier: String?

    static func load(from item: PhotosPickerItem) async -> LiveSource? {
        guard item.supportedContentTypes.contains(where: { $0.conforms(to: .livePhoto) }),
              let live = try? await item.loadTransferable(type: PHLivePhoto.self) else { return nil }
        let resources = PHAssetResource.assetResources(for: live)
        guard let photoRes = resources.first(where: { $0.type == .photo || $0.type == .fullSizePhoto }),
              let videoRes = resources.first(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photoURL = folder.appendingPathComponent(photoRes.originalFilename.isEmpty ? "photo.heic" : photoRes.originalFilename)
        let videoURL = folder.appendingPathComponent("movie.mov")
        do {
            try await PHAssetResourceManager.default().writeData(for: photoRes, toFile: photoURL, options: nil)
            try await PHAssetResourceManager.default().writeData(for: videoRes, toFile: videoURL, options: nil)
        } catch {
            Diag.error("Live Photo copy", error)
            return nil
        }
        let id = await LiveExport.contentIdentifier(of: videoURL)
        Diag.log("Live Photo picked: movie \(videoURL.lastPathComponent), paired \(id != nil)")
        return LiveSource(photo: photoURL, video: videoURL, identifier: id)
    }

    func remove() { try? FileManager.default.removeItem(at: photo.deletingLastPathComponent()) }
}
