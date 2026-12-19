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

    // MARK: Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center
        mainPersonButton.setTitle("It's me: edit the main person", for: .normal)
        mainPersonButton.isHidden = true
        mainPersonButton.addAction(UIAction { [weak self] _ in
            self?.editMainPerson = true
            self?.mainPersonButton.isHidden = true
            self?.render()
        }, for: .touchUpInside)

        let rows = UIStackView()
        rows.axis = .vertical
        rows.spacing = 6
        for group in EditGroup.allCases {
            let toggle = UISwitch()
            toggle.onTintColor = UIColor(red: 0xB8 / 255, green: 0x54 / 255, blue: 0x6E / 255, alpha: 1)
            toggle.addAction(UIAction { [weak self] _ in
                self?.groups[group] = toggle.isOn
                self?.render()
            }, for: .valueChanged)
            switches[group] = toggle
            let label = UILabel()
            label.text = group.title
            let row = UIStackView(arrangedSubviews: [UIImageView(image: UIImage(systemName: group.systemImage)), label, UIView(), toggle])
            row.spacing = 10
            row.alignment = .center
            rows.addArrangedSubview(row)
        }
        let panel = UIStackView(arrangedSubviews: [status, mainPersonButton, rows])
        panel.axis = .vertical
        panel.spacing = 10
        panel.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageView)
        view.addSubview(panel)
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -12),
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
        imageView.image = placeholderImage
        recipe = SharedStore.recipeForNewPhoto()
        for group in EditGroup.allCases { groups[group] = SharedStore.isAutoApplied(group) }
        // Opened again: the switches as they were last time.
        if let data = contentEditingInput.adjustmentData?.data,
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            for group in EditGroup.allCases { groups[group] = saved.groups[group.rawValue] ?? groups[group] }
            editMainPerson = saved.editMainPerson
        }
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
    }

    private var currentRecipe: EditRecipe? {
        guard var r = recipe else { return nil }
        for group in EditGroup.allCases where groups[group] == false { r.setTune(group, on: false); r.setGroup(group, enabled: false) }
        // A Live Photo: only what can follow the face through the movie (the photo stays live).
        if isLive { r = LiveTune.liveRecipe(r).recipe }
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
            guard let result else { status.text = "This photo couldn't be opened."; return }
            imageView.image = UIImage(cgImage: result.image)
            if isLive && groups[.body] != false && self.recipe?.isGroupEnabled(.body) == true {
                status.text = result.recognized ? "Live Photo: your face, make-up and light are tuned. Body edits work on still photos."
                    : "Live Photo: light and colour are tuned. Body edits work on still photos."
            } else if result.recognized {
                status.text = "Your tune, on you."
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
        guard let input, let url = input.fullSizeImageURL, let recipe = currentRecipe else { completionHandler(nil); return }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let saved = Saved(groups: Dictionary(uniqueKeysWithValues: groups.map { ($0.key.rawValue, $0.value) }), editMainPerson: editMainPerson)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: Self.format, formatVersion: "1",
                                                 data: (try? JSONEncoder().encode(saved)) ?? Data())
        let mine = SharedStore.myFaces, notMine = SharedStore.notMyFaces, main = editMainPerson
        if isLive {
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
