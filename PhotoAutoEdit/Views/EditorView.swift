import SwiftUI

/// Shows a photo with its edits and lets the user change every edit by hand.
struct EditorView: View {
    @ObservedObject var session: EditSession
    @State private var group: EditGroup = .face
    @State private var showOriginal = false
    @State private var eraseMode = false
    /// The brush stroke being drawn right now (normalized, bottom-left origin).
    @State private var currentStroke: [CGPoint] = []
    @State private var suggestion: BackgroundSuggestion?
    @State private var isSuggesting = false

    var body: some View {
        VStack(spacing: 0) {
            photo
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            Picker("Area", selection: $group) {
                ForEach(EditGroup.allCases) { Label($0.title, systemImage: $0.systemImage).tag($0) }
            }
            .pickerStyle(.segmented)
            .tint(Theme.blush)
            .padding()

            ScrollView {
                controls(for: group).padding(.horizontal)
            }
            .frame(height: 300)
        }
        .background(Theme.paper)
    }

    // MARK: Photo

    private var photo: some View {
        GeometryReader { geo in
            let image = showOriginal ? session.original : (session.preview ?? session.original)
            let fitted = fittedRect(for: image.size, in: geo.size)
            // Brush width: about a fingertip on screen, stored relative to the photo's longer side.
            let brushPoints: CGFloat = 32
            let brushWidth = brushPoints / max(fitted.width, fitted.height, 1)
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                if eraseMode, currentStroke.count > 0 {
                    Path { path in
                        let points = currentStroke.map { CGPoint(x: fitted.minX + $0.x * fitted.width,
                                                                 y: fitted.minY + (1 - $0.y) * fitted.height) }
                        path.addLines(points)
                        if points.count == 1, let p = points.first { path.addLine(to: p) }
                    }
                    .stroke(Theme.blush.opacity(0.55), style: StrokeStyle(lineWidth: brushPoints, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
                }
                if session.isAnalyzing || session.isRendering || session.isErasing {
                    HStack(spacing: 6) {
                        ProgressView().tint(.white)
                        if session.isErasing { Text("Erasing…").font(.caption.bold()).foregroundStyle(.white) }
                    }
                    .padding(8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding()
                }
                if eraseMode {
                    Text("Paint over anything you want gone")
                        .font(.footnote.bold())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(eraseMode ? brushGesture(fitted: fitted, width: brushWidth) : nil)
            .simultaneousGesture(eraseMode ? nil : compareGesture)
        }
        .overlay(alignment: .bottomLeading) {
            if !eraseMode {
                Text("Hold to compare")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    private var compareGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.15, maximumDistance: 30)
            .onChanged { _ in showOriginal = true }
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { _ in showOriginal = false }
    }

    private func brushGesture(fitted: CGRect, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard fitted.width > 0, fitted.height > 0 else { return }
                let x = min(max((value.location.x - fitted.minX) / fitted.width, 0), 1)
                let y = min(max(1 - (value.location.y - fitted.minY) / fitted.height, 0), 1)
                currentStroke.append(CGPoint(x: x, y: y))
            }
            .onEnded { _ in
                session.addStroke(BrushStroke(points: currentStroke, width: width))
                currentStroke = []
            }
    }

    private func fittedRect(for imageSize: CGSize, in box: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(box.width / imageSize.width, box.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    // MARK: Controls

    @ViewBuilder
    private func controls(for group: EditGroup) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { session.recipe.isGroupEnabled(group) },
                                 set: { session.recipe.setGroup(group, enabled: $0) })) {
                Text("\(group.title) edits").font(.headline)
            }

            if session.isAnalyzing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking at your photo…").foregroundStyle(.secondary)
                }
            } else if session.recipe.isGroupEnabled(group) {
                let usable = group.features.filter { session.available.contains($0) }
                ForEach(usable) { feature in
                    featureRow(feature)
                }
                if usable.count < group.features.count {
                    Text(unavailableNote(for: group))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if group == .background {
                Divider()
                eraseControls
                suggestionArea
            }
        }
        .padding(.bottom, 24)
    }

    private func unavailableNote(for group: EditGroup) -> String {
        let missing = group.features.filter { !session.available.contains($0) }
        let reasons = Dictionary(grouping: missing, by: { PhotoAnalysis.missingReason(for: $0) })
        return reasons.sorted { $0.key < $1.key }.map { reason, features in
            features.map(\.title).joined(separator: ", ") + " (" + reason + ")"
        }.joined(separator: "; ") + "."
    }

    private var eraseControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $eraseMode) {
                Label("Erase brush", systemImage: "eraser")
            }
            if eraseMode || !session.strokes.isEmpty {
                HStack {
                    Button {
                        session.undoStroke()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(session.strokes.isEmpty)
                    Spacer()
                    Button(role: .destructive) {
                        session.clearStrokes()
                    } label: {
                        Label("Clear", systemImage: "xmark.circle")
                    }
                    .disabled(session.strokes.isEmpty)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func featureRow(_ feature: EditFeature) -> some View {
        FeatureRow(feature: feature,
                   setting: Binding(get: { session.recipe[feature] },
                                    set: { session.recipe[feature] = $0 }))
    }

    // MARK: AI suggestion (only when asked)

    @ViewBuilder
    private var suggestionArea: some View {
        if let suggestion {
            VStack(alignment: .leading, spacing: 10) {
                Label("Suggestion", systemImage: "sparkles").font(.subheadline.bold()).foregroundStyle(Theme.blush)
                Text(suggestion.text)
                HStack {
                    if !suggestion.changes.isEmpty {
                        Button("Apply") {
                            session.apply(suggestion)
                            self.suggestion = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.blush)
                    }
                    Button("Dismiss") { self.suggestion = nil }
                }
            }
            .padding()
            .background(Theme.soft.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        } else {
            Button {
                isSuggesting = true
                Task {
                    suggestion = await session.suggestBackground()
                    isSuggesting = false
                }
            } label: {
                Label(isSuggesting ? "Thinking…" : "Suggest a background idea", systemImage: "sparkles")
            }
            .disabled(isSuggesting || session.isAnalyzing)
        }
    }
}
