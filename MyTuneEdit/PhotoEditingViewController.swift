import Photos
import PhotosUI
import UIKit

/// "Edit with MyTune" in the Photos app: the user's learned tune in one step, on their face only,
/// with the four group switches. No AI erasing here (it needs more memory than Photos allows).
final class PhotoEditingViewController: UIViewController, PHContentEditingController {
    static let format = "app.photoautoedit.mytune"

    private var input: PHContentEditingInput?
    private var recipe: EditRecipe?
    private var groups: [EditGroup: Bool] = [:]
    private var editMainPerson = false
    private var renderTask: Task<Void, Never>?

    private let imageView = UIImageView()
    private let status = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let mainPersonButton = UIButton(type: .system)
    private var switches: [EditGroup: UISwitch] = [:]
    /// A Live Photo: off (the default) = the full tune, body included, saved as a still photo;
    /// on = it keeps moving, with face, make-up and light (body edits can't follow the movie).
    private var keepLive = false
    private let keepLiveSwitch = UISwitch()
    private let liveCard = UIView()

    // MARK: Layout

    private static let blush = UIColor(red: 0xB8 / 255, green: 0x54 / 255, blue: 0x6E / 255, alpha: 1)
    private static let soft = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x3B / 255, green: 0x24 / 255, blue: 0x2A / 255, alpha: 1)
                                                                       : UIColor(red: 0xF6 / 255, green: 0xE1 / 255, blue: 0xE4 / 255, alpha: 1) }
    private static let hairline = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x3A / 255, green: 0x35 / 255, blue: 0x37 / 255, alpha: 1)
                                                                           : UIColor(red: 0xEC / 255, green: 0xE7 / 255, blue: 0xE8 / 255, alpha: 1) }
    private static let paper = UIColor { $0.userInterfaceStyle == .dark ? .systemBackground : UIColor(red: 0xFA / 255, green: 0xF7 / 255, blue: 0xF6 / 255, alpha: 1) }
    private static let card = UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .white }

    /// A soft rounded square with a blush symbol (like the app's tool tiles).
    private static func tile(_ symbol: String) -> UIView {
        let box = UIView()
        box.backgroundColor = soft
        box.layer.cornerRadius = 9
        box.layer.cornerCurve = .continuous
        let icon = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)))
        icon.tintColor = blush
        icon.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(icon)
        box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([box.widthAnchor.constraint(equalToConstant: 32), box.heightAnchor.constraint(equalToConstant: 32),
                                     icon.centerXAnchor.constraint(equalTo: box.centerXAnchor), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
        return box
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        SharedStore.trace("edit: opened")
        view.backgroundColor = Self.paper
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center
        var mainConfig = UIButton.Configuration.filled()
        mainConfig.cornerStyle = .capsule
        mainConfig.baseBackgroundColor = .label
        mainConfig.baseForegroundColor = .systemBackground
        mainConfig.title = "It's me: edit the main person"
        mainPersonButton.configuration = mainConfig
        mainPersonButton.isHidden = true
        mainPersonButton.addAction(UIAction { [weak self] _ in
            self?.editMainPerson = true
            self?.mainPersonButton.isHidden = true
            self?.render()
        }, for: .touchUpInside)

        // The four switches in one white card, with a thin line between the rows.
        let rows = UIStackView()
        rows.axis = .vertical
        rows.spacing = 0
        for (index, group) in EditGroup.allCases.enumerated() {
            let toggle = UISwitch()
            toggle.onTintColor = Self.blush
            toggle.addAction(UIAction { [weak self] _ in
                UISelectionFeedbackGenerator().selectionChanged()
                self?.groups[group] = toggle.isOn
                self?.render()
            }, for: .valueChanged)
            switches[group] = toggle
            let label = UILabel()
            label.text = group.title
            label.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            label.adjustsFontForContentSizeCategory = true
            let row = UIStackView(arrangedSubviews: [Self.tile(group.systemImage), label, UIView(), toggle])
            row.spacing = 12
            row.alignment = .center
            row.isLayoutMarginsRelativeArrangement = true
            row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0)
            rows.addArrangedSubview(row)
            if index < EditGroup.allCases.count - 1 {
                let line = UIView()
                line.backgroundColor = Self.hairline
                line.translatesAutoresizingMaskIntoConstraints = false
                line.heightAnchor.constraint(equalToConstant: 1).isActive = true
                let holder = UIStackView(arrangedSubviews: [line])
                holder.isLayoutMarginsRelativeArrangement = true
                holder.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 44, bottom: 0, trailing: 0)
                rows.addArrangedSubview(holder)
            }
        }
        let card = UIView()
        card.backgroundColor = Self.card
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.layer.borderColor = Self.hairline.resolvedColor(with: traitCollection).cgColor
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.05
        card.layer.shadowRadius = 14
        card.layer.shadowOffset = CGSize(width: 0, height: 6)
        rows.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rows)
        NSLayoutConstraint.activate([rows.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
                                     rows.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
                                     rows.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
                                     rows.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4)])
        // Live Photos only: keep it moving, or the full tune as a still.
        keepLiveSwitch.onTintColor = Self.blush
        keepLiveSwitch.addAction(UIAction { [weak self] _ in
            UISelectionFeedbackGenerator().selectionChanged()
            self?.keepLive = self?.keepLiveSwitch.isOn ?? false
            self?.render()
        }, for: .valueChanged)
        let liveLabel = UILabel()
        liveLabel.text = "Keep Live"
        liveLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        liveLabel.adjustsFontForContentSizeCategory = true
        let liveRow = UIStackView(arrangedSubviews: [Self.tile("livephoto"), liveLabel, UIView(), keepLiveSwitch])
        liveRow.spacing = 12
        liveRow.alignment = .center
        liveRow.translatesAutoresizingMaskIntoConstraints = false
        liveCard.backgroundColor = Self.card
        liveCard.layer.cornerRadius = 20
        liveCard.layer.cornerCurve = .continuous
        liveCard.layer.borderWidth = 1
        liveCard.layer.borderColor = Self.hairline.resolvedColor(with: traitCollection).cgColor
        liveCard.addSubview(liveRow)
        NSLayoutConstraint.activate([liveRow.leadingAnchor.constraint(equalTo: liveCard.leadingAnchor, constant: 16),
                                     liveRow.trailingAnchor.constraint(equalTo: liveCard.trailingAnchor, constant: -16),
                                     liveRow.topAnchor.constraint(equalTo: liveCard.topAnchor, constant: 10),
                                     liveRow.bottomAnchor.constraint(equalTo: liveCard.bottomAnchor, constant: -10)])
        liveCard.isHidden = true
        let panel = UIStackView(arrangedSubviews: [status, mainPersonButton, card, liveCard])
        panel.axis = .vertical
        panel.spacing = 12
        panel.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = Self.blush
        imageView.layer.cornerRadius = 16
        imageView.layer.cornerCurve = .continuous
        imageView.clipsToBounds = true
        view.addSubview(imageView)
        view.addSubview(panel)
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            imageView.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -16),
            panel.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            spinner.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: imageView.centerYAnchor)
        ])
    }

    // MARK: PHContentEditingController

    func canHandle(_ adjustmentData: PHAdjustmentData) -> Bool {
        adjustmentData.formatIdentifier == Self.format && adjustmentData.formatVersion == "1"
    }

    func startContentEditing(with contentEditingInput: PHContentEditingInput, placeholderImage: UIImage) {
        input = contentEditingInput
        SharedStore.trace("edit: start, live \(contentEditingInput.mediaSubtypes.contains(.photoLive)), has file \(contentEditingInput.fullSizeImageURL != nil), tune \(SharedStore.recipeForNewPhoto() != nil), allowed \(SharedStore.mayUseExtension())")
        imageView.image = placeholderImage
        recipe = SharedStore.recipeForNewPhoto()
        for group in EditGroup.allCases { groups[group] = SharedStore.isAutoApplied(group) }
        // Opened again: the switches as they were last time.
        if let data = contentEditingInput.adjustmentData?.data,
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            for group in EditGroup.allCases { groups[group] = saved.groups[group.rawValue] ?? groups[group] }
            editMainPerson = saved.editMainPerson
            keepLive = saved.keepLive ?? false
        }
        keepLiveSwitch.isOn = keepLive
        liveCard.isHidden = !isLive
        for (group, toggle) in switches { toggle.isOn = groups[group] ?? true }
        guard recipe != nil else {
            status.text = "Open MyTune first and edit your 3 test photos: then your tune is ready here too."
            switches.values.forEach { $0.isEnabled = false }
            return
        }
        guard SharedStore.mayUseExtension() else {
            status.text = "You've used your free MyTune edits for this month. Open MyTune to get unlimited edits."
            switches.values.forEach { $0.isEnabled = false }
            return
        }
        render()
    }

    private struct Saved: Codable {
        var groups: [String: Bool]
        var editMainPerson: Bool
        var keepLive: Bool?
    }

    private var currentRecipe: EditRecipe? {
        guard var r = recipe else { return nil }
        for group in EditGroup.allCases where groups[group] == false { r.setTune(group, on: false); r.setGroup(group, enabled: false) }
        // A Live Photo: only what can follow the face through the movie (the photo stays live).
        if isLive && keepLive { r = LiveTune.liveRecipe(r).recipe }
        return r
    }

    private var isLive: Bool { input?.mediaSubtypes.contains(.photoLive) == true }

    private func render() {
        guard let url = input?.fullSizeImageURL, let recipe = currentRecipe else { return }
        renderTask?.cancel()
        spinner.startAnimating()
        let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces, main = editMainPerson
        renderTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                OneStep.edit(url, recipe: recipe, mine: mine, notMine: notMine, editMainPerson: main, maxSide: 1400)
            }.value
            guard !Task.isCancelled else { return }
            spinner.stopAnimating()
            SharedStore.trace("edit: preview \(result != nil ? "ok" : "FAILED"), recognized \(result?.recognized == true)")
            guard let result else { status.text = "This photo couldn't be opened."; return }
            SharedStore.trace("edit: people \(result.analysis.people.count), faces \(result.analysis.faces.count), body on \(result.recipe.isTuneOn(.body)), strongest shape move \(Int(Reshaper.plan(for: result.analysis, recipe: result.recipe).strongestMove)) px, keep live \(self.keepLive)")
            imageView.image = UIImage(cgImage: result.image)
            if isLive && keepLive && groups[.body] != false {
                status.text = result.recognized ? "Stays live: your face, make-up and light are tuned. Turn off Keep Live for body edits too."
                    : "Stays live: light and colour are tuned."
            } else if result.recognized {
                status.text = isLive ? "Your tune, on you. Saved as a still photo (turn on Keep Live to keep it moving)." : "Your tune, on you."
            } else if !result.hasPeople {
                status.text = "Your tune: light and colour."
            } else if main {
                status.text = "Your tune, on the main person."
            } else {
                status.text = "MyTune didn't recognize you here, so only light and colour are tuned."
                mainPersonButton.isHidden = false
            }
        }
    }

    func finishContentEditing(completionHandler: @escaping (PHContentEditingOutput?) -> Void) {
        SharedStore.trace("edit: Done tapped")
        let completionHandler: (PHContentEditingOutput?) -> Void = { output in
            SharedStore.trace("edit: saved \(output != nil ? "ok" : "FAILED")")
            completionHandler(output)
        }
        guard let input, let url = input.fullSizeImageURL, let recipe = currentRecipe else { completionHandler(nil); return }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let saved = Saved(groups: Dictionary(uniqueKeysWithValues: groups.map { ($0.key.rawValue, $0.value) }), editMainPerson: editMainPerson,
                          keepLive: keepLive)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: Self.format, formatVersion: "1",
                                                 data: (try? JSONEncoder().encode(saved)) ?? Data())
        let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces, main = editMainPerson
        SharedStore.trace("edit: saving \(isLive && keepLive ? "live" : "still"), body \(recipe.isTuneOn(.body)), recognized-mode main \(main)")
        if isLive && keepLive {
            // A Live Photo stays live: face, make-up and light on the photo and every movie frame.
            let liveRecipe = LiveTune.liveRecipe(recipe).recipe
            DispatchQueue.global(qos: .userInitiated).async {
                guard let still = autoreleasepool(invoking: { OneStep.edit(url, recipe: liveRecipe, mine: mine, notMine: notMine, editMainPerson: main) }) else {
                    completionHandler(nil); return
                }
                LiveExport.saveEdited(input, still: still, recipe: still.recipe, to: output) { ok in
                    if ok { SharedStore.countExtensionUse() }
                    completionHandler(ok ? output : nil)
                }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = autoreleasepool { () -> Bool in
                guard let result = OneStep.edit(url, recipe: recipe, mine: mine, notMine: notMine, editMainPerson: main) else { return false }
                return OneStep.writeJPEG(result.image, like: url, to: output.renderedContentURL)
            }
            if ok { SharedStore.countExtensionUse() }
            completionHandler(ok ? output : nil)
        }
    }

    var shouldShowCancelConfirmation: Bool { false }

    func cancelContentEditing() { renderTask?.cancel() }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}
