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

    @Published var recipe: EditRecipe { didSet { scheduleRender() } }
    /// Spots the user tapped to erase clutter (normalized, bottom-left origin).
    @Published var erasePoints: [CGPoint] = [] { didSet { scheduleRender() } }
    @Published private(set) var preview: UIImage?
    @Published private(set) var isAnalyzing = true
    @Published private(set) var isRendering = false

    private var renderTask: Task<Void, Never>?

    init(image: UIImage, recipe: EditRecipe) {
        original = image
        self.recipe = recipe
        previewSource = CIImage(image: image.resized(maxSide: 1600)) ?? CIImage()
        preview = image
        let source = previewSource
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> PhotoAnalysis? in
                guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
                return PhotoAnalysis.analyze(cg)
            }.value
            self.analysis = result
            self.isAnalyzing = false
            self.scheduleRender()
        }
    }

    static func load(from item: PhotosPickerItem, recipe: EditRecipe) async -> EditSession? {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return nil }
        return EditSession(image: image.resized(maxSide: 4096), recipe: recipe)
    }

    func toggleErase(at point: CGPoint) {
        // Tapping the same object again brings it back.
        if let analysis, let label = analysis.instance(at: point),
           let index = erasePoints.firstIndex(where: { analysis.instance(at: $0) == label }) {
            erasePoints.remove(at: index)
        } else {
            erasePoints.append(point)
        }
    }

    func suggestBackground() async -> BackgroundSuggestion? {
        guard let analysis else { return nil }
        return await BackgroundAdvisor.suggest(for: previewSource, analysis: analysis, current: recipe)
    }

    func apply(_ suggestion: BackgroundSuggestion) {
        var updated = recipe
        updated.setGroup(.background, enabled: true)
        for (feature, setting) in suggestion.changes { updated[feature] = setting }
        recipe = updated
    }

    private func scheduleRender() {
        guard let analysis else { return }
        renderTask?.cancel()
        let recipe = recipe, points = erasePoints, source = previewSource
        isRendering = true
        renderTask = Task {
            // Wait briefly so dragging a slider doesn't start dozens of renders.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .userInitiated) {
                PhotoEditor.makeUIImage(PhotoEditor.render(source, analysis: analysis, recipe: recipe, erasePoints: points))
            }.value
            guard !Task.isCancelled else { return }
            self.preview = image
            self.isRendering = false
        }
    }

    /// Renders the edits at full resolution.
    func renderFullSize() async -> UIImage? {
        let recipe = recipe, points = erasePoints
        guard let source = CIImage(image: original) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
            let analysis = PhotoAnalysis.analyze(cg)
            return PhotoEditor.makeUIImage(PhotoEditor.render(source, analysis: analysis, recipe: recipe, erasePoints: points))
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
