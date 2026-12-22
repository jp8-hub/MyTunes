import Photos
import UIKit
import UniformTypeIdentifiers

/// "MyTune" in the share sheet (Photos → Share): the user's tune on the shared photos, saved as new
/// photos with their date and place. Memory-safe: one photo at a time, at a working size.
final class ShareViewController: UIViewController {
    private let preview = UIImageView()
    private let titleLabel = UILabel()
    private let status = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let closeButton = UIButton(type: .system)
    private var work: Task<Void, Never>?

    private static let blush = UIColor(red: 0xB8 / 255, green: 0x54 / 255, blue: 0x6E / 255, alpha: 1)
    private static let paper = UIColor { $0.userInterfaceStyle == .dark ? .systemBackground : UIColor(red: 0xFA / 255, green: 0xF7 / 255, blue: 0xF6 / 255, alpha: 1) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Self.paper
        // "✦ MyTune" with a blush sparkle.
        let title = NSMutableAttributedString(attachment: NSTextAttachment(image: UIImage(systemName: "sparkles",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .bold))!.withTintColor(Self.blush, renderingMode: .alwaysOriginal)))
        title.append(NSAttributedString(string: "  MyTune"))
        titleLabel.attributedText = title
        titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
        titleLabel.textAlignment = .center
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center
        preview.contentMode = .scaleAspectFit
        preview.layer.cornerRadius = 20
        preview.layer.cornerCurve = .continuous
        preview.clipsToBounds = true
        spinner.color = Self.blush
        // While working: a quiet white Cancel; when done, it becomes a black Done.
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .secondarySystemBackground
        config.baseForegroundColor = .label
        config.title = "Cancel"
        closeButton.configuration = config
        closeButton.configurationUpdateHandler = { button in
            let finished = button.configuration?.title != "Cancel"
            button.configuration?.baseBackgroundColor = finished ? .label : .secondarySystemBackground
            button.configuration?.baseForegroundColor = finished ? .systemBackground : .label
        }
        closeButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, preview, spinner, status, closeButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            preview.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.5),
            preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 0),
            closeButton.heightAnchor.constraint(equalToConstant: 54)
        ])
        preview.isHidden = true
        start()
    }

    private func close() {
        work?.cancel()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func start() {
        SharedStore.trace("share: opened, items \((extensionContext?.inputItems.count) ?? 0)")
        guard let recipe = SharedStore.recipeForNewPhoto() else {
            SharedStore.trace("share: no tune yet")
            status.text = "Set up MyTune in the app first: edit your 3 test photos, then your tune works here too."
            closeButton.configuration?.title = "OK"
            return
        }
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !providers.isEmpty else {
            SharedStore.trace("share: no image in the shared items")
            status.text = "No photo to edit here."
            closeButton.configuration?.title = "OK"
            return
        }
        SharedStore.trace("share: tune ok, photos \(providers.count), memory \(SharedStore.memoryMB) MB")
        spinner.startAnimating()
        let total = min(providers.count, 30)
        work = Task { @MainActor in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTuneShare-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces
            var files: [URL] = []
            var lives: [(photo: URL, video: URL)] = []
            for (index, provider) in providers.prefix(total).enumerated() {
                if Task.isCancelled { return }
                status.text = total == 1 ? "Applying your tune…" : "Applying your tune… \(index + 1) of \(total)"
                // A Live Photo is tuned as a still photo here (its full tune, body too): the share
                // sheet gives an extension too little memory to remake the movie safely.
                guard let original = await Self.copy(provider, into: folder, name: "in-\(index)") else {
                    SharedStore.trace("share: photo \(index + 1) could not be read, types \(provider.registeredTypeIdentifiers.count)")
                    continue
                }
                SharedStore.trace("share: photo \(index + 1) read (\(original.pathExtension)), memory \(SharedStore.memoryMB) MB")
                let out = folder.appendingPathComponent("MyTune-\(index + 1).jpg")
                let thumb: UIImage? = await Task.detached(priority: .userInitiated) {
                    autoreleasepool { () -> UIImage? in
                        // 2048 px: sharp on any screen and safely within the share sheet's small memory.
                        guard let result = OneStep.edit(original, recipe: recipe, mine: mine, notMine: notMine,
                                                        editMainPerson: false, maxSide: Self.workingSide, analysisSide: 1024),
                              OneStep.writeJPEG(result.image, like: original, to: out) else { return nil }
                        return OneStep.load(out, maxSide: 900).map { UIImage(cgImage: $0) }
                    }
                }.value
                try? FileManager.default.removeItem(at: original)
                SharedStore.trace("share: photo \(index + 1) \(thumb != nil ? "tuned" : "FAILED"), memory \(SharedStore.memoryMB) MB")
                if let thumb {
                    files.append(out)
                    preview.image = thumb
                    preview.isHidden = false
                }
            }
            if Task.isCancelled { return }
            spinner.stopAnimating()
            guard !files.isEmpty || !lives.isEmpty else {
                status.text = "Sorry, these photos couldn't be opened."
                closeButton.configuration?.title = "OK"
                return
            }
            var result = files.isEmpty ? PhotoExport.SaveResult.saved(0) : await PhotoExport.saveToPhotos(files)
            for live in lives {
                guard case .saved(let n) = result else { break }
                let one = await LiveExport.save(photo: live.photo, video: live.video)
                result = one == .saved(1) ? .saved(n + 1) : one
            }
            status.text = PhotoExport.message(for: result)
            SharedStore.trace("share: saved \(result)")
            if case .saved = result {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                closeButton.configuration?.title = "Done"
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                if !Task.isCancelled { extensionContext?.completeRequest(returningItems: nil) }
            } else {
                closeButton.configuration?.title = "OK"
            }
        }
    }

    /// The share sheet gives an extension only about 120 MB: 2048 px (sharp on any screen), or 1600 px
    /// when the extension already uses a lot.
    private static var workingSide: CGFloat { SharedStore.memoryMB > 60 ? 1600 : 2048 }

    /// A shared Live Photo's photo and movie, as files of our own.
    private static func copyLive(_ provider: NSItemProvider, into folder: URL, name: String) async -> LiveFiles? {
        guard provider.canLoadObject(ofClass: PHLivePhoto.self) else { return nil }
        let live: PHLivePhoto? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: PHLivePhoto.self) { object, _ in continuation.resume(returning: object as? PHLivePhoto) }
        }
        guard let live else { return nil }
        let resources = PHAssetResource.assetResources(for: live)
        guard let photoRes = resources.first(where: { $0.type == .photo || $0.type == .fullSizePhoto }),
              let videoRes = resources.first(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }) else { return nil }
        let ext = (photoRes.originalFilename as NSString).pathExtension
        let photo = folder.appendingPathComponent(name + "." + (ext.isEmpty ? "heic" : ext)), video = folder.appendingPathComponent(name + ".mov")
        do {
            try await PHAssetResourceManager.default().writeData(for: photoRes, toFile: photo, options: nil)
            try await PHAssetResourceManager.default().writeData(for: videoRes, toFile: video, options: nil)
        } catch { return nil }
        return LiveFiles(photo: photo, video: video, identifier: await LiveExport.contentIdentifier(of: video))
    }

    private struct LiveFiles { var photo: URL; var video: URL; var identifier: String? }

    /// The shared photo as a file of our own (its date and place kept).
    private static func copy(_ provider: NSItemProvider, into folder: URL, name: String) async -> URL? {
        let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard let url else { continuation.resume(returning: nil); return }
                let target = folder.appendingPathComponent(name + "." + (url.pathExtension.isEmpty ? "jpg" : url.pathExtension))
                do {
                    try FileManager.default.copyItem(at: url, to: target)
                    continuation.resume(returning: target)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
