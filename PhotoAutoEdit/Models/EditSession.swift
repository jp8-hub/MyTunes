import CoreImage
import PhotosUI
import SwiftUI
import UIKit

/// One photo being edited: the original, what the AI found in it, the chosen
/// edits, and the live preview.
@MainActor
final class EditSession: ObservableObject, Identifiable {
    let id = UUID()
    let original: UIImage
    private let previewSource: CIImage
    private var analysis: PhotoAnalysis?
    /// The preview with people and brushed areas erased. Erasing is slow, so it is
    /// only redone when the erase choices change, not on every slider move.
    private var erasedSource: CIImage?

    @Published var recipe: EditRecipe {
        didSet {
            if recipe.isActive(.removePeople) != oldValue.isActive(.removePeople) { scheduleErase() } else { scheduleRender() }
        }
    }
    /// Areas the user painted over with the erase brush.
    @Published private(set) var strokes: [BrushStroke] = []
    @Published private(set) var preview: UIImage?
    @Published private(set) var isAnalyzing = true
    @Published private(set) var isRendering = false
    @Published private(set) var isErasing = false
    /// The edits this photo can use (for example no face edits when there is no face).
    @Published private(set) var available: Set<EditFeature> = []

    private var renderTask: Task<Void, Never>?
    private var eraseTask: Task<Void, Never>?

    init(image: UIImage, recipe: EditRecipe) {
        original = image
        self.recipe = recipe
        previewSource = CIImage(image: image.resized(maxSide: 1600)) ?? CIImage()
        preview = image
        let source = previewSource
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (PhotoAnalysis, Set<EditFeature>)? in
                guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
                let analysis = PhotoAnalysis.analyze(cg)
                return (analysis, analysis.availableFeatures())
            }.value
            self.analysis = result?.0
            self.available = result?.1 ?? []
            // Bring this photo to the learned look: a dark photo gets more brightness than a bright one.
            if let target = self.recipe.lookTarget, self.recipe.isGroupEnabled(.background) {
                let start = self.recipe
                let matched = await Task.detached(priority: .userInitiated) {
                    LookMatcher.match(source, recipe: start, target: target)
                }.value
                if self.recipe == start { self.recipe = matched }
            }
            self.isAnalyzing = false
            self.scheduleErase()
        }
    }

    /// How the photo looks with the current light-and-colour edits.
    func currentLook() -> BackgroundAdvisor.Stats {
        LookMatcher.look(of: previewSource, recipe: recipe)
    }

    static func load(from item: PhotosPickerItem, recipe: EditRecipe) async -> EditSession? {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return nil }
        return EditSession(image: image.resized(maxSide: 4096), recipe: recipe)
    }

    // MARK: Erase brush

    func addStroke(_ stroke: BrushStroke) {
        guard !stroke.points.isEmpty else { return }
        strokes.append(stroke)
        scheduleErase()
    }

    func undoStroke() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        scheduleErase()
    }

    func clearStrokes() {
        guard !strokes.isEmpty else { return }
        strokes.removeAll()
        scheduleErase()
    }

    // MARK: Suggestion

    func suggestBackground() async -> BackgroundSuggestion? {
        guard let analysis else { return nil }
        return await BackgroundAdvisor.suggest(for: previewSource, analysis: analysis, current: recipe)
    }

    func apply(_ suggestion: BackgroundSuggestion) {
        var updated = recipe
        updated.setGroup(.background, enabled: true)
        for (feature, setting) in suggestion.changes where available.contains(feature) { updated[feature] = setting }
        recipe = updated
    }

    // MARK: Rendering

    private func scheduleErase() {
        guard let analysis else { return }
        eraseTask?.cancel()
        let removePeople = recipe.isActive(.removePeople), strokes = strokes, source = previewSource
        guard removePeople || !strokes.isEmpty else {
            erasedSource = nil
            isErasing = false
            scheduleRender()
            return
        }
        isErasing = true
        eraseTask = Task {
            let erased = await Task.detached(priority: .userInitiated) {
                PhotoEditor.erase(source, analysis: analysis, removePeople: removePeople, strokes: strokes)
            }.value
            guard !Task.isCancelled else { return }
            self.erasedSource = erased
            self.isErasing = false
            self.scheduleRender()
        }
    }

    private func scheduleRender() {
        guard let analysis else { return }
        renderTask?.cancel()
        let recipe = recipe, source = erasedSource ?? previewSource
        isRendering = true
        renderTask = Task {
            // Wait briefly so dragging a slider doesn't start dozens of renders.
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .userInitiated) {
                PhotoEditor.makeUIImage(PhotoEditor.render(source, analysis: analysis, recipe: recipe))
            }.value
            guard !Task.isCancelled else { return }
            self.preview = image
            self.isRendering = false
        }
    }

    /// Renders the edits at full resolution.
    func renderFullSize() async -> UIImage? {
        let recipe = recipe, strokes = strokes
        guard let source = CIImage(image: original) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
            let analysis = PhotoAnalysis.analyze(cg)
            let base = CIImage(cgImage: cg)
            let erased = PhotoEditor.erase(base, analysis: analysis, removePeople: recipe.isActive(.removePeople), strokes: strokes)
            return PhotoEditor.makeUIImage(PhotoEditor.render(erased, analysis: analysis, recipe: recipe))
        }.value
    }
}

extension UIImage {
    /// Returns an upright copy no bigger than `maxSide` pixels on its longest side.
    func resized(maxSide: CGFloat) -> UIImage {
        let pixelSize = CGSize(width: size.width * scale, height: size.height * scale)
        let factor = min(1, maxSide / max(pixelSize.width, pixelSize.height))
        let target = CGSize(width: (pixelSize.width * factor).rounded(), height: (pixelSize.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
