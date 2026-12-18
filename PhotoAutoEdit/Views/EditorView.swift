import SwiftUI

/// Shows a photo with its edits and lets the user change every edit by hand.
/// The editor's tabs: the three edit areas plus cropping.
enum EditorTab: Hashable, Identifiable, CaseIterable {
    case face, body, background, crop
    var id: Self { self }
    var title: String { self == .crop ? "Crop" : group!.title }
    var group: EditGroup? {
        switch self {
        case .face: return .face
        case .body: return .body
        case .background: return .background
        case .crop: return nil
        }
    }
}

struct EditorView: View {
    @ObservedObject var session: EditSession
    @State private var tab: EditorTab = .face
    /// The crop when the current drag began, and which corner is dragged (nil = moving).
    @State private var cropDragStart: CropSettings?
    @State private var cropHandle: Int?
    @State private var showOriginal = false
    @State private var eraseMode = false
    /// The brush stroke being drawn right now (normalized, bottom-left origin).
    @State private var currentStroke: [CGPoint] = []
    @State private var suggestion: BackgroundSuggestion?
    /// Tools swiped away: only the photo, full size.
    @State private var toolsHidden = false
    /// Pinch zoom and pan of the photo (1 = whole photo fits).
    @State private var zoom: CGFloat = 1
    @State private var zoomAtStart: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panAtStart: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            photo
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipped()
                .overlay(alignment: .bottom) { if toolsHidden { showToolsButton } }

            if !toolsHidden {
                VStack(spacing: 0) {
                    toolsHandle
                    if session.peopleThumbnails.count > 1, tab == .face || tab == .body {
                        personPicker
                    }
                    Picker("Area", selection: $tab) {
                        ForEach(EditorTab.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .tint(Theme.blush)
                    .padding(.horizontal)
                    .padding(.bottom, 12)

                    ScrollView {
                        Group {
                            if let group = tab.group { controls(for: group) } else { cropControls }
                        }
                        .padding(.horizontal)
                    }
                    .frame(height: 300)
                }
                .background(Theme.paper)
                .transition(.move(edge: .bottom))
            }
        }
        .background(toolsHidden ? Color.black : Theme.paper)
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: toolsHidden)
        .onChange(of: tab) { _, newTab in
            if newTab == .crop { eraseMode = false; resetZoom() }
        }
        .onChange(of: eraseMode) { _, erasing in if erasing { resetZoom() } }
    }

    // MARK: Choosing the person

    /// Several people in the photo: tap a face to choose whose face and body get the edits.
    private var personPicker: some View {
        HStack(spacing: 10) {
            Text("Editing")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(session.peopleThumbnails.enumerated()), id: \.offset) { index, face in
                        let chosen = session.selectedPerson == index
                        Button {
                            withAnimation(.snappy) { session.selectPerson(index) }
                        } label: {
                            Image(uiImage: face)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(chosen ? Theme.blush : Color.clear, lineWidth: 3))
                                .padding(2)
                                .opacity(chosen ? 1 : 0.55)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Person \(index + 1)")
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 10)
    }

    // MARK: Hiding the tools, zoom

    /// A grab handle: tap it or swipe it down to see only the photo.
    private var toolsHandle: some View {
        VStack(spacing: 4) {
            Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 40, height: 5)
            Image(systemName: "chevron.compact.down").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture { toolsHidden = true }
        .gesture(DragGesture(minimumDistance: 10).onEnded { value in
            if value.translation.height > 30 { toolsHidden = true }
        })
        .accessibilityElement()
        .accessibilityLabel("Hide tools")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toolsHidden = true }
    }

    private var showToolsButton: some View {
        Button { toolsHidden = false } label: {
            Label("Tools", systemImage: "chevron.up")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
                .environment(\.colorScheme, .dark)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 12)
        .simultaneousGesture(DragGesture(minimumDistance: 10).onEnded { value in
            if value.translation.height < -20 { toolsHidden = false }
        })
    }

    private var canZoom: Bool { !eraseMode && !isCropping }

    private func resetZoom() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            zoom = 1; zoomAtStart = 1; pan = .zero; panAtStart = .zero
        }
    }

    /// Keeps the zoomed photo covering the view, so it can never be pushed out of sight.
    private func clampedPan(_ proposed: CGSize, zoom: CGFloat, fitted: CGRect, view: CGSize) -> CGSize {
        let maxX = max(0, (fitted.width * zoom - view.width) / 2)
        let maxY = max(0, (fitted.height * zoom - view.height) / 2)
        return CGSize(width: min(max(proposed.width, -maxX), maxX), height: min(max(proposed.height, -maxY), maxY))
    }

    private func zoomGesture(fitted: CGRect, view: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                zoom = min(max(zoomAtStart * value.magnification, 1), 6)
                pan = clampedPan(pan, zoom: zoom, fitted: fitted, view: view)
            }
            .onEnded { _ in
                zoomAtStart = zoom
                panAtStart = pan
                if zoom < 1.05 { resetZoom() }
            }
    }

    private func panGesture(fitted: CGRect, view: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard zoom > 1 else { return }
                pan = clampedPan(CGSize(width: panAtStart.width + value.translation.width,
                                        height: panAtStart.height + value.translation.height),
                                 zoom: zoom, fitted: fitted, view: view)
            }
            .onEnded { _ in panAtStart = pan }
    }

    /// Double-tap: zoom in to where the finger is, or back out.
    private func doubleTapZoom(fitted: CGRect, view: CGSize) -> some Gesture {
        SpatialTapGesture(count: 2).onEnded { value in
            if zoom > 1 { resetZoom(); return }
            let target: CGFloat = 2.5
            let centre = CGPoint(x: view.width / 2, y: view.height / 2)
            let proposed = CGSize(width: (centre.x - value.location.x) * target,
                                  height: (centre.y - value.location.y) * target)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                zoom = target
                pan = clampedPan(proposed, zoom: target, fitted: fitted, view: view)
            }
            zoomAtStart = target
            panAtStart = pan
        }
    }

    private var isCropping: Bool { tab == .crop }

    // MARK: Photo

    private var photo: some View {
        GeometryReader { geo in
            let full = showOriginal ? session.original : (session.preview ?? session.original)
            // While cropping, show the whole photo with the crop frame; otherwise show the cropped photo.
            let crop = isCropping ? CropSettings() : session.crop
            let image = full.cropped(to: crop)
            let fitted = fittedRect(for: image.size, in: geo.size)
            // Brush width: about a fingertip on screen, stored relative to the whole photo's longer side.
            let brushPoints: CGFloat = 32
            let shownLong = max(fitted.width, fitted.height, 1)
            let cropLong = max(crop.rect.width * full.size.width, crop.rect.height * full.size.height)
            let fullLong = max(full.size.width, full.size.height, 1)
            let brushWidth = brushPoints / shownLong * cropLong / fullLong
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(zoom)
                    .offset(pan)
                if isCropping {
                    cropOverlay(fitted: fitted)
                }
                if eraseMode, currentStroke.count > 0 {
                    Path { path in
                        let points = currentStroke.map { point -> CGPoint in
                            // Stored in whole-photo units; draw on the cropped photo.
                            let x = (point.x - crop.rect.minX) / crop.rect.width
                            let y = ((1 - point.y) - crop.rect.minY) / crop.rect.height
                            return CGPoint(x: fitted.minX + x * fitted.width, y: fitted.minY + y * fitted.height)
                        }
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
            .gesture(eraseMode ? brushGesture(fitted: fitted, crop: crop, width: brushWidth) : nil)
            .gesture(isCropping ? cropGesture(fitted: fitted, imageSize: full.size) : nil)
            .simultaneousGesture(canZoom && zoom == 1 ? compareGesture : nil)
            .simultaneousGesture(canZoom ? zoomGesture(fitted: fitted, view: geo.size) : nil)
            .simultaneousGesture(canZoom && zoom > 1 ? panGesture(fitted: fitted, view: geo.size) : nil)
            .simultaneousGesture(canZoom ? doubleTapZoom(fitted: fitted, view: geo.size) : nil)
        }
        .overlay(alignment: .bottomLeading) {
            if !eraseMode && !isCropping && !toolsHidden {
                Text(zoom > 1 ? "Double-tap to zoom out" : "Hold to compare · pinch to zoom")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) { undoButtons }
        .overlay(alignment: .top) { appliedNote }
    }

    // MARK: Undo, redo and the MyTune note

    private var undoButtons: some View {
        HStack(spacing: 10) {
            Button { session.undo() } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .disabled(!session.canUndo)
            .accessibilityLabel("Undo")
            Button { session.redo() } label: {
                Image(systemName: "arrow.uturn.forward")
            }
            .disabled(!session.canRedo)
            .accessibilityLabel("Redo")
        }
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
        .environment(\.colorScheme, .dark)
        .padding(8)
    }

    @ViewBuilder
    private var appliedNote: some View {
        if let note = session.appliedNote, !eraseMode, !isCropping, !toolsHidden {
            Button { withAnimation { session.dismissAppliedNote() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                    Text(note).multilineTextAlignment(.leading)
                    Image(systemName: "xmark").font(.caption2.bold()).opacity(0.7)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.blush.opacity(0.92), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 10)
            .padding(.horizontal, 12)
            .transition(.opacity)
            .accessibilityHint("Hides this note")
        }
    }

    // MARK: Crop

    private func cropOverlay(fitted: CGRect) -> some View {
        let r = session.crop.rect
        let box = CGRect(x: fitted.minX + r.minX * fitted.width, y: fitted.minY + r.minY * fitted.height,
                         width: r.width * fitted.width, height: r.height * fitted.height)
        return ZStack {
            // Darken what will be cut away.
            Path { path in
                // The four strips around the frame.
                path.addRect(CGRect(x: fitted.minX, y: fitted.minY, width: fitted.width, height: box.minY - fitted.minY))
                path.addRect(CGRect(x: fitted.minX, y: box.maxY, width: fitted.width, height: fitted.maxY - box.maxY))
                path.addRect(CGRect(x: fitted.minX, y: box.minY, width: box.minX - fitted.minX, height: box.height))
                path.addRect(CGRect(x: box.maxX, y: box.minY, width: fitted.maxX - box.maxX, height: box.height))
            }
            .fill(Color.black.opacity(0.6))
            // Rule-of-thirds grid and frame.
            Path { path in
                for i in 1...2 {
                    let x = box.minX + box.width * CGFloat(i) / 3, y = box.minY + box.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: box.minY)); path.addLine(to: CGPoint(x: x, y: box.maxY))
                    path.move(to: CGPoint(x: box.minX, y: y)); path.addLine(to: CGPoint(x: box.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.5)
            Rectangle().path(in: box).stroke(Color.white, lineWidth: 1.5)
            ForEach(0..<4, id: \.self) { i in
                let corner = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                              CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)][i]
                Circle().fill(Color.white).frame(width: 16, height: 16).position(corner)
            }
        }
        .allowsHitTesting(false)
    }

    private func cropGesture(fitted: CGRect, imageSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard fitted.width > 0, fitted.height > 0 else { return }
                if cropDragStart == nil {
                    let start = session.crop.aspect == .original ? CropSettings(aspect: .free) : session.crop
                    cropDragStart = start
                    let r = start.rect
                    let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                                   CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
                        .map { CGPoint(x: fitted.minX + $0.x * fitted.width, y: fitted.minY + $0.y * fitted.height) }
                    let distances = corners.map { hypot($0.x - value.startLocation.x, $0.y - value.startLocation.y) }
                    if let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }), distances[nearest] < 44 {
                        cropHandle = nearest
                    } else {
                        cropHandle = nil
                    }
                }
                guard let start = cropDragStart else { return }
                let delta = CGSize(width: value.translation.width / fitted.width, height: value.translation.height / fitted.height)
                session.crop = CropSettings.dragged(start, handle: cropHandle, delta: delta, imageSize: imageSize)
            }
            .onEnded { _ in
                cropDragStart = nil
                cropHandle = nil
            }
    }

    private var cropControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Crop").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CropAspect.allCases) { aspect in
                        let selected = session.crop.aspect == aspect
                        Button(aspect.title) {
                            if aspect == .free {
                                session.crop = CropSettings(aspect: .free, rect: session.crop.rect)
                            } else {
                                session.crop = CropSettings.centred(aspect, imageSize: session.original.size)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(selected ? Theme.blush : .secondary)
                        .fontWeight(selected ? .semibold : .regular)
                    }
                }
            }
            Text(session.crop.aspect == .original
                 ? "Pick a shape, or drag a corner of the photo."
                 : "Drag inside the frame to move it, or a corner to resize it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if session.crop.isCropped {
                Button(role: .destructive) {
                    session.crop = CropSettings()
                } label: {
                    Label("Reset crop", systemImage: "arrow.counterclockwise")
                }
            }
        }
        .padding(.bottom, 24)
    }

    private var compareGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.15, maximumDistance: 30)
            .onChanged { _ in showOriginal = true }
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { _ in showOriginal = false }
    }

    private func brushGesture(fitted: CGRect, crop: CropSettings, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard fitted.width > 0, fitted.height > 0 else { return }
                // Position on the shown (maybe cropped) photo, then in whole-photo units, origin bottom left.
                let sx = min(max((value.location.x - fitted.minX) / fitted.width, 0), 1)
                let sy = min(max((value.location.y - fitted.minY) / fitted.height, 0), 1)
                let x = crop.rect.minX + sx * crop.rect.width
                let y = 1 - (crop.rect.minY + sy * crop.rect.height)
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

    // MARK: Suggestion from the user's habits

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
        } else if session.habitSuggestion != nil {
            // Only once MyTune has seen the same habit in 3 or more photos.
            Button {
                suggestion = session.habitSuggestion
            } label: {
                Label("Suggest from your habits", systemImage: "sparkles")
            }
        }
    }
}
