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
    private let saveButton = UIButton(type: .system)
    private let holdHint = UILabel()
    /// The first photo before and after, for "hold to see the original".
    private var shownBefore: UIImage?
    private var shownAfter: UIImage?
    private var readyFiles: [URL] = []
    private var folder: URL?
    private var work: Task<Void, Never>?
    /// Several people and none surely the user: their faces to tap ("this is me").
    private let pickRow = UIStackView()
    private var pickOriginal: URL?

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

        var saveConfig = UIButton.Configuration.filled()
        saveConfig.cornerStyle = .capsule
        saveConfig.baseBackgroundColor = Self.blush
        saveConfig.baseForegroundColor = .white
        saveConfig.title = "Save to Photos"
        saveButton.configuration = saveConfig
        saveButton.isHidden = true
        saveButton.addAction(UIAction { [weak self] _ in self?.save() }, for: .touchUpInside)
        holdHint.text = "Hold the photo to see the original"
        holdHint.font = .preferredFont(forTextStyle: .footnote)
        holdHint.textColor = .secondaryLabel
        holdHint.textAlignment = .center
        holdHint.isHidden = true
        preview.isUserInteractionEnabled = true
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdChanged(_:)))
        hold.minimumPressDuration = 0.05
        preview.addGestureRecognizer(hold)

        pickRow.axis = .horizontal
        pickRow.spacing = 12
        pickRow.alignment = .center
        pickRow.distribution = .equalCentering
        pickRow.isHidden = true
        let stack = UIStackView(arrangedSubviews: [titleLabel, preview, holdHint, spinner, status, pickRow, saveButton, closeButton])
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
            closeButton.heightAnchor.constraint(equalToConstant: 54),
            saveButton.heightAnchor.constraint(equalToConstant: 54)
        ])
        preview.isHidden = true
        start()
    }

    private func close() {
        work?.cancel()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        extensionContext?.completeRequest(returningItems: nil)
    }

    @objc private func holdChanged(_ gesture: UILongPressGestureRecognizer) {
        guard let shownBefore, let shownAfter else { return }
        switch gesture.state {
        case .began: preview.image = shownBefore; holdHint.text = "Original"
        case .ended, .cancelled, .failed: preview.image = shownAfter; holdHint.text = "Hold the photo to see the original"
        default: break
        }
    }

    /// Saved only when the user taps Save, after seeing the tuned photo.
    private func save() {
        let files = readyFiles
        guard !files.isEmpty else { return }
        saveButton.isEnabled = false
        spinner.startAnimating()
        status.text = "Saving…"
        work = Task { @MainActor in
            let result = await PhotoExport.saveToPhotos(files)
            spinner.stopAnimating()
            SharedStore.trace("share: saved \(result)")
            if let folder { try? FileManager.default.removeItem(at: folder) }
            if case .saved = result {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                status.text = files.count == 1 ? "Saved as a new photo: it's the newest one in your library, next to the original."
                                               : "Saved \(files.count) new photos: they're the newest in your library."
                saveButton.isHidden = true
                closeButton.configuration?.title = "Done"
            } else {
                status.text = PhotoExport.message(for: result)
                saveButton.isEnabled = true
                closeButton.configuration?.title = "OK"
            }
        }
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
        if Self.handsToApp {
            handToApp(providers.prefix(total).map { $0 })
            return
        }
        work = Task { @MainActor in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTuneShare-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.folder = folder
            var change: [Double] = []
            var tunedPeople = 0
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
                let made: (before: UIImage, after: UIImage, change: Double, person: Bool, pick: [CGRect])? = await Task.detached(priority: .userInitiated) {
                    autoreleasepool { () -> (UIImage, UIImage, Double, Bool, [CGRect])? in
                        // 2048 px: sharp on any screen and safely within the share sheet's small memory.
                        guard let result = OneStep.edit(original, recipe: recipe, mine: mine, notMine: notMine,
                                                        editMainPerson: false, maxSide: Self.workingSide, analysisSide: 1024),
                              OneStep.writeJPEG(result.image, like: original, to: out),
                              let after = OneStep.load(out, maxSide: 900), let before = OneStep.load(original, maxSide: 900) else { return nil }
                        let person = result.recognized && Reshaper.plan(for: result.analysis, recipe: result.recipe).ops.count + (result.analysis.faces.isEmpty ? 0 : 1) > 0
                        return (UIImage(cgImage: before), UIImage(cgImage: after), Self.difference(before, after), person, result.faceBoxes)
                    }
                }.value
                let thumb = made?.after
                if let made {
                    change.append(made.change)
                    if made.person { tunedPeople += 1 }
                    if shownAfter == nil { shownBefore = made.before; shownAfter = made.after }
                }
                if total == 1, let made, !made.pick.isEmpty {
                    // Kept: tapping a face tunes this photo again for that person.
                    pickOriginal = original
                    showPicker(made.pick, before: made.before, recipe: recipe, out: out)
                } else {
                    try? FileManager.default.removeItem(at: original)
                }
                SharedStore.trace("share: photo \(index + 1) \(thumb != nil ? "tuned" : "FAILED"), memory \(SharedStore.memoryMB) MB")
                if thumb != nil {
                    files.append(out)
                    preview.image = shownAfter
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
            // First the tuned photo, to look at (hold for the original); saved only on "Save".
            readyFiles = files
            let biggest = change.max() ?? 0
            SharedStore.trace(String(format: "share: ready %d, change %.4f, people tuned %d", files.count, biggest, tunedPeople))
            holdHint.isHidden = false
            if !pickRow.isHidden {
                status.text = "Several people are in this photo. Tap yourself, and MyTune tunes your face and body. (Light and colour are tuned already.)"
            } else if biggest < 0.004 {
                status.text = "Your tune changes almost nothing on this photo (it already looks like your tune, or no face or body was found). You can still save it."
            } else {
                status.text = tunedPeople > 0 ? "Your tune is on: face, body and light. Hold the photo to compare."
                                              : "Light and colour are tuned. Hold the photo to compare."
            }
            saveButton.isHidden = false
            closeButton.configuration?.title = "Cancel"
        }
    }

    /// The faces in the photo as round buttons: tap yourself.
    private func showPicker(_ boxes: [CGRect], before: UIImage, recipe: EditRecipe, out: URL) {
        pickRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let cg = before.cgImage else { return }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        for (i, box) in boxes.prefix(6).enumerated() {
            let r = CGRect(x: box.minX * w, y: box.minY * h, width: box.width * w, height: box.height * h)
                .insetBy(dx: -box.width * w * 0.25, dy: -box.height * h * 0.25).intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
            guard let face = cg.cropping(to: r) else { continue }
            let button = UIButton(type: .custom)
            button.setImage(UIImage(cgImage: face), for: .normal)
            button.imageView?.contentMode = .scaleAspectFill
            button.layer.cornerRadius = 30
            button.clipsToBounds = true
            button.layer.borderWidth = 2
            button.layer.borderColor = UIColor.clear.cgColor
            button.accessibilityLabel = "Person \(i + 1): this is me"
            button.widthAnchor.constraint(equalToConstant: 60).isActive = true
            button.heightAnchor.constraint(equalToConstant: 60).isActive = true
            button.addAction(UIAction { [weak self] _ in self?.pick(i, recipe: recipe, out: out) }, for: .touchUpInside)
            pickRow.addArrangedSubview(button)
        }
        pickRow.isHidden = pickRow.arrangedSubviews.isEmpty
    }

    private func pick(_ face: Int, recipe: EditRecipe, out: URL) {
        guard let original = pickOriginal else { return }
        for (i, b) in pickRow.arrangedSubviews.enumerated() { b.layer.borderColor = (i == face ? Self.blush : .clear).cgColor }
        UISelectionFeedbackGenerator().selectionChanged()
        SharedStore.trace("share: picked person \(face + 1)")
        spinner.startAnimating()
        saveButton.isEnabled = false
        status.text = "Tuning this person…"
        let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces
        work = Task { @MainActor in
            let after: UIImage? = await Task.detached(priority: .userInitiated) {
                autoreleasepool { () -> UIImage? in
                    guard let result = OneStep.edit(original, recipe: recipe, mine: mine, notMine: notMine, editMainPerson: false,
                                                    pickFace: face, maxSide: Self.workingSide, analysisSide: 1024),
                          OneStep.writeJPEG(result.image, like: original, to: out),
                          let after = OneStep.load(out, maxSide: 900) else { return nil }
                    return UIImage(cgImage: after)
                }
            }.value
            spinner.stopAnimating()
            saveButton.isEnabled = true
            if let after {
                shownAfter = after
                preview.image = after
                status.text = "Your tune is on for this person: face, body and light. Hold the photo to compare."
            } else {
                status.text = "Sorry, that didn't work. You can still save the photo with light and colour tuned."
            }
        }
    }

    /// How different two small pictures are, 0…1 (average colour change).
    nonisolated private static func difference(_ a: CGImage, _ b: CGImage) -> Double {
        let side = 128
        func pixels(_ image: CGImage) -> [UInt8] {
            var data = [UInt8](repeating: 0, count: side * side * 4)
            let ctx = CGContext(data: &data, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.interpolationQuality = .medium
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return data
        }
        let pa = pixels(a), pb = pixels(b)
        var total = 0
        for i in stride(from: 0, to: pa.count, by: 4) { for c in 0..<3 { total += abs(Int(pa[i + c]) - Int(pb[i + c])) } }
        return Double(total) / Double(side * side * 3 * 255)
    }

    /// The share sheet gives an extension only about 120 MB: 2048 px (sharp on any screen), or 1600 px
    /// when the extension already uses a lot.
    /// The share sheet gives an extension about 120 MB: iOS ended MyTune here while it tuned a
    /// photo. So the photo goes to the app, which tunes it at full quality, and opens there.
    private static let handsToApp = true

    private func handToApp(_ providers: [NSItemProvider]) {
        status.text = providers.count == 1 ? "Opening your photo in MyTune…" : "Opening your \(providers.count) photos in MyTune…"
        work = Task { @MainActor in
            guard let inbox = SharedStore.inbox else { return }
            try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            var copied = 0
            for (index, provider) in providers.enumerated() {
                if Task.isCancelled { return }
                if await Self.copy(provider, into: inbox, name: String(format: "%013d-%02d", stamp, index)) != nil { copied += 1 }
            }
            SharedStore.trace("share: handed \(copied) of \(providers.count) to the app, memory \(SharedStore.memoryMB) MB")
            spinner.stopAnimating()
            guard copied > 0 else {
                status.text = "This photo couldn't be read."
                closeButton.configuration?.title = "OK"
                return
            }
            let opened = Self.openApp(from: self)
            SharedStore.trace("share: open app \(opened ? "asked" : "not possible")")
            if opened {
                try? await Task.sleep(nanoseconds: 400_000_000)
                extensionContext?.completeRequest(returningItems: nil)
            } else {
                status.text = "Your photo is waiting in MyTune: open the MyTune app to see it tuned."
                closeButton.configuration?.title = "Done"
            }
        }
    }

    /// Opens MyTune: an extension can't call the app's open method directly, so it is found along
    /// the responder chain.
    private static func openApp(from responder: UIResponder) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var next: UIResponder? = responder
        while let current = next {
            if current.isKind(of: NSClassFromString("UIApplication")!), current.responds(to: selector) {
                typealias Open = @convention(c) (NSObject, Selector, NSURL, NSDictionary, Any?) -> Void
                let open = unsafeBitCast(current.method(for: selector), to: Open.self)
                open(current, selector, SharedStore.inboxLink as NSURL, NSDictionary(), nil)
                return true
            }
            next = current.next
        }
        return false
    }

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
