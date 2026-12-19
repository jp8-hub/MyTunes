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

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        titleLabel.text = "MyTune"
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textAlignment = .center
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center
        preview.contentMode = .scaleAspectFit
        preview.layer.cornerRadius = 14
        preview.clipsToBounds = true
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor(red: 0.74, green: 0.35, blue: 0.45, alpha: 1)
        config.title = "Cancel"
        closeButton.configuration = config
        closeButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, preview, spinner, status, closeButton])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            preview.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.5),
            preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 0),
            closeButton.heightAnchor.constraint(equalToConstant: 50)
        ])
        preview.isHidden = true
        start()
    }

    private func close() {
        work?.cancel()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func start() {
        guard let recipe = SharedStore.recipeForNewPhoto() else {
            status.text = "Set up MyTune in the app first: edit your 3 test photos, then your tune works here too."
            closeButton.configuration?.title = "OK"
            return
        }
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !providers.isEmpty else {
            status.text = "No photo to edit here."
            closeButton.configuration?.title = "OK"
            return
        }
        spinner.startAnimating()
        let total = min(providers.count, 30)
        work = Task { @MainActor in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTuneShare-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces
            var files: [URL] = []
            for (index, provider) in providers.prefix(total).enumerated() {
                if Task.isCancelled { return }
                status.text = total == 1 ? "Applying your tune…" : "Applying your tune… \(index + 1) of \(total)"
                guard let original = await Self.copy(provider, into: folder, name: "in-\(index)") else { continue }
                let out = folder.appendingPathComponent("MyTune-\(index + 1).jpg")
                let thumb: UIImage? = await Task.detached(priority: .userInitiated) {
                    autoreleasepool { () -> UIImage? in
                        // 3024 px: full phone quality, within the share sheet's memory.
                        guard let result = OneStep.edit(original, recipe: recipe, mine: mine, notMine: notMine,
                                                        editMainPerson: false, maxSide: 3024),
                              OneStep.writeJPEG(result.image, like: original, to: out) else { return nil }
                        return OneStep.load(out, maxSide: 900).map { UIImage(cgImage: $0) }
                    }
                }.value
                try? FileManager.default.removeItem(at: original)
                if let thumb {
                    files.append(out)
                    preview.image = thumb
                    preview.isHidden = false
                }
            }
            if Task.isCancelled { return }
            spinner.stopAnimating()
            guard !files.isEmpty else {
                status.text = "Sorry, these photos couldn't be opened."
                closeButton.configuration?.title = "OK"
                return
            }
            let result = await PhotoExport.saveToPhotos(files)
            status.text = PhotoExport.message(for: result)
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
