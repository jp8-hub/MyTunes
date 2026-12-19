import SwiftUI

/// Shows a photo with its edits and lets the user change every edit by hand.
/// The editor's tabs: the three edit areas plus cropping.
enum EditorTab: Hashable, Identifiable, CaseIterable {
    case face, makeup, body, background, crop
    var id: Self { self }
    var title: String { group?.title ?? "Crop" }
    var group: EditGroup? {
        switch self {
        case .face: return .face
        case .makeup: return .makeup
        case .body: return .body
        case .background: return .background
        case .crop: return nil
        }
    }
}

enum BrushTool { case erase, smooth }

/// "Erasing…", "Smoothing…": a small capsule at the top right while something takes a moment.
/// It waits 150 ms before showing (instant edits don't flicker) and never blocks a touch.
struct WorkingBadge: View {
    let label: String?
    @State private var shown: String?
    @State private var pulse = false

    var body: some View {
        Group {
            if let shown {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text(shown).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .overlay(Capsule().stroke(Theme.blush.opacity(pulse ? 0.9 : 0.3), lineWidth: 1.5))
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
                .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true } }
                .onDisappear { pulse = false }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(shown)
            }
        }
        .animation(.easeOut(duration: 0.22), value: shown)
        .task(id: label) {
            guard let label else { shown = nil; return }
            if shown == nil { try? await Task.sleep(nanoseconds: 150_000_000) }
            if !Task.isCancelled { shown = label }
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
    /// The brush that is on (erase things, or smooth skin), or nil.
    @State private var brushTool: BrushTool?
    /// The brush rubs out what was painted instead of painting.
    @State private var eraserOn = false
    @State private var brushSize = 0.3
    @State private var smoothStrength = 0.7
    /// Painted with the erase brush but not erased yet: can still be rubbed out or undone stroke by stroke.
    @State private var pendingErase: [BrushStroke] = []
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
    /// The one tool shown under the strip (a feature's raw value, or "brush" / "erase"), per area.
    @State private var chosenTool: [EditorTab: String] = [:]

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
                    .padding(.bottom, 8)

                    if let group = tab.group {
                        compactControls(for: group)
                    } else {
                        ScrollView { cropControls.padding(.horizontal) }
                            .frame(height: 170)
                    }
                }
                .background(Theme.paper)
                .transition(.move(edge: .bottom))
            }
        }
        .background(toolsHidden ? Color.black : Theme.paper)
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: toolsHidden)
        .onChange(of: tab) { _, newTab in
            if newTab == .crop { resetZoom() }
            if brushTool == .erase && newTab != .background || brushTool == .smooth && newTab != .face { brushTool = nil }
        }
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
                            Haptics.toggle()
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

    private var canZoom: Bool { !isCropping }
    private var brushActive: Bool { brushTool != nil && !isCropping }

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

    /// From a point on screen to the same point on the photo as it lies unzoomed.
    private func unzoomed(_ point: CGPoint, view: CGSize) -> CGPoint {
        let c = CGPoint(x: view.width / 2, y: view.height / 2)
        return CGPoint(x: c.x + (point.x - c.x - pan.width) / zoom, y: c.y + (point.y - c.y - pan.height) / zoom)
    }

    private var isCropping: Bool { tab == .crop }

    // MARK: Photo

    /// Brush size on screen, in points (before zoom): small by default, adjustable.
    private var brushPoints: CGFloat { 8 + CGFloat(brushSize) * 52 }

    private var photo: some View {
        GeometryReader { geo in
            // The edited photo, always (also zoomed in); the original only while holding to compare.
            let full = showOriginal ? session.original : (session.preview ?? session.original)
            // While cropping, show the whole photo with the crop frame; otherwise show the cropped photo.
            let crop = isCropping ? CropSettings() : session.crop
            let image = full.cropped(to: crop)
            let fitted = fittedRect(for: image.size, in: geo.size)
            ZStack {
                ZStack {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                    if brushTool != nil && !isCropping {
                        brushOverlay(fitted: fitted, crop: crop)
                    }
                }
                .scaleEffect(zoom)
                .offset(pan)
                if isCropping {
                    cropOverlay(fitted: fitted)
                }
                WorkingBadge(label: session.busyLabel)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(12)
                    .allowsHitTesting(false)
                if let tool = brushTool, !isCropping {
                    Text(eraserOn ? "Rub out what you painted" : tool == .erase ? "Paint over what should go · two fingers zoom"
                         : "Paint where the skin should be smoother · two fingers zoom")
                        .font(.footnote.bold())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top)
                        .allowsHitTesting(false)
                }
                if !isCropping {
                    PhotoTouchView(
                        brushActive: brushActive,
                        onPaint: { phase, location in paint(phase, location, fitted: fitted, crop: crop, full: full.size, view: geo.size) },
                        onTransform: { phase, scale, start, now in
                            switch phase {
                            case .began: zoomAtStart = zoom; panAtStart = pan
                            case .changed:
                                let z = min(max(zoomAtStart * scale, 1), 8)
                                let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                                // Keep the spot between the fingers under the fingers.
                                let u = CGPoint(x: c.x + (start.x - c.x - panAtStart.width) / zoomAtStart,
                                                y: c.y + (start.y - c.y - panAtStart.height) / zoomAtStart)
                                zoom = z
                                pan = clampedPan(CGSize(width: now.x - c.x - (u.x - c.x) * z, height: now.y - c.y - (u.y - c.y) * z),
                                                 zoom: z, fitted: fitted, view: geo.size)
                            case .ended, .cancelled:
                                zoomAtStart = zoom; panAtStart = pan
                                if zoom < 1.05 { resetZoom() }
                            }
                        },
                        onPan: { phase, translation in
                            switch phase {
                            case .began: panAtStart = pan
                            case .changed:
                                guard zoom > 1 else { return }
                                pan = clampedPan(CGSize(width: panAtStart.width + translation.width, height: panAtStart.height + translation.height),
                                                 zoom: zoom, fitted: fitted, view: geo.size)
                            case .ended, .cancelled: panAtStart = pan
                            }
                        },
                        onCompare: { showOriginal = $0 },
                        onDoubleTap: { location in
                            if zoom > 1 { resetZoom(); return }
                            let target: CGFloat = 2.5
                            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                zoom = target
                                pan = clampedPan(CGSize(width: (c.x - location.x) * target, height: (c.y - location.y) * target),
                                                 zoom: target, fitted: fitted, view: geo.size)
                            }
                            zoomAtStart = target
                            panAtStart = pan
                        })
                }
            }
            .contentShape(Rectangle())
            .gesture(isCropping ? cropGesture(fitted: fitted, imageSize: full.size) : nil)
        }
        .overlay(alignment: .bottomLeading) {
            if brushTool == nil && !isCropping && !toolsHidden {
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

    // MARK: Brushes

    /// One finger on the photo while a brush is on: paint (or rub out) at the spot under the finger.
    private func paint(_ phase: PhotoTouchView.Phase, _ location: CGPoint, fitted: CGRect, crop: CropSettings,
                       full: CGSize, view: CGSize) {
        guard fitted.width > 0, fitted.height > 0, let tool = brushTool else { return }
        switch phase {
        case .began, .changed:
            let p = unzoomed(location, view: view)
            // Position on the shown (maybe cropped) photo, then in whole-photo units, origin bottom left.
            let sx = min(max((p.x - fitted.minX) / fitted.width, 0), 1)
            let sy = min(max((p.y - fitted.minY) / fitted.height, 0), 1)
            currentStroke.append(CGPoint(x: crop.rect.minX + sx * crop.rect.width, y: 1 - (crop.rect.minY + sy * crop.rect.height)))
        case .cancelled:
            currentStroke = []
        case .ended:
            guard !currentStroke.isEmpty else { return }
            // Brush width relative to the whole photo's longer side; zooming in paints finer.
            let shownLong = max(fitted.width, fitted.height, 1)
            let cropLong = max(crop.rect.width * full.width, crop.rect.height * full.height)
            let fullLong = max(full.width, full.height, 1)
            let width = brushPoints / zoom / shownLong * cropLong / fullLong
            let stroke = BrushStroke(points: currentStroke, width: width, isEraser: eraserOn,
                                     strength: tool == .smooth ? CGFloat(smoothStrength) : 1)
            switch tool {
            case .erase: pendingErase.append(stroke)
            case .smooth: session.addSmoothStroke(stroke)
            }
            currentStroke = []
        }
    }

    /// What the brush has painted so far, drawn on the photo (it zooms with the photo).
    private func brushOverlay(fitted: CGRect, crop: CropSettings) -> some View {
        // Erase strokes stay marked until erased; smoothing strokes show only while painting, so the
        // smoothed skin itself is what you see.
        let strokes = (brushTool == .erase ? pendingErase : [])
            + (currentStroke.isEmpty ? [] : [BrushStroke(points: currentStroke, width: brushPoints / zoom / max(fitted.width, fitted.height, 1)
                                                         * max(crop.rect.width * session.original.size.width, crop.rect.height * session.original.size.height)
                                                         / max(session.original.size.width, session.original.size.height, 1),
                                                         isEraser: eraserOn)])
        let colour = brushTool == .erase ? Theme.blush : Color.white
        return Canvas { context, _ in
            context.opacity = brushTool == .erase ? 0.55 : 0.32
            context.drawLayer { layer in
                let fullLong = max(session.original.size.width, session.original.size.height, 1)
                let shownLong = max(fitted.width, fitted.height)
                let cropLong = max(crop.rect.width * session.original.size.width, crop.rect.height * session.original.size.height)
                for stroke in strokes {
                    var path = Path()
                    let points = stroke.points.map { point -> CGPoint in
                        let x = (point.x - crop.rect.minX) / crop.rect.width
                        let y = ((1 - point.y) - crop.rect.minY) / crop.rect.height
                        return CGPoint(x: fitted.minX + x * fitted.width, y: fitted.minY + y * fitted.height)
                    }
                    path.addLines(points)
                    if points.count == 1, let p = points.first { path.addLine(to: CGPoint(x: p.x + 0.1, y: p.y)) }
                    let line = stroke.width * fullLong / max(cropLong, 1) * shownLong
                    layer.blendMode = stroke.isEraser ? .clear : .normal
                    layer.stroke(path, with: .color(colour), style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .allowsHitTesting(false)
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
        if let note = session.appliedNote, brushTool == nil, !isCropping, !toolsHidden {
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

    private func fittedRect(for imageSize: CGSize, in box: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(box.width / imageSize.width, box.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    // MARK: Controls

    // MARK: Compact tools: one strip of tools, one tool open below it, so the photo gets the room.

    private struct ToolChip: Identifiable { let id: String; let title: String; let changed: Bool }

    private func chips(for group: EditGroup) -> [ToolChip] {
        var list = group.features.filter { session.available.contains($0) }.map {
            ToolChip(id: $0.rawValue, title: $0.title, changed: session.recipe.amount($0) != 0 && session.recipe[$0].enabled)
        }
        if group == .face { list.append(ToolChip(id: "brush", title: "Smooth brush", changed: !session.smoothStrokes.isEmpty)) }
        if group == .background { list.append(ToolChip(id: "erase", title: "Erase brush", changed: !session.strokes.isEmpty)) }
        return list
    }

    private func compactControls(for group: EditGroup) -> some View {
        let list = chips(for: group)
        let current = chosenTool[tab].flatMap { id in list.first { $0.id == id } } ?? list.first
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle(isOn: Binding(get: { session.recipe.isTuneOn(group) },
                                     set: { on in var r = session.recipe; r.setTune(group, on: on); session.recipe = r; Haptics.toggle() })) {
                    Text("MyTune \(group.title.lowercased())").font(.subheadline.weight(.semibold))
                }
                .tint(Theme.blush)
            }
            .padding(.horizontal)

            if session.isAnalyzing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking at your photo…").foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .frame(height: 96, alignment: .top)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(list) { chip in
                                let selected = chip.id == current?.id
                                Button {
                                    withAnimation(.snappy) { chosenTool[tab] = chip.id }
                                    Haptics.tick()
                                    if chip.id == "brush" { brushTool = .smooth } else if chip.id == "erase" { brushTool = .erase }
                                    else if brushTool != nil { brushTool = nil; pendingErase = [] }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(chip.title)
                                        if chip.changed { Circle().fill(selected ? Color.white : Theme.blush).frame(width: 6, height: 6) }
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .foregroundStyle(selected ? Color.white : Theme.ink)
                                    .background(selected ? Theme.blush : Color(.secondarySystemBackground), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .id(chip.id)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal)
                    }
                    .onAppear { if let id = current?.id { proxy.scrollTo(id, anchor: .center) } }
                }

                Group {
                    if let current {
                        if current.id == "brush" {
                            smoothBrushControls
                        } else if current.id == "erase" {
                            VStack(alignment: .leading, spacing: 8) { eraseControls; suggestionArea }
                        } else if let feature = EditFeature(rawValue: current.id) {
                            featureRow(feature)
                        }
                    } else {
                        Text(unavailableNote(for: group)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
                .frame(minHeight: 96, alignment: .top)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private func controls(for group: EditGroup) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { session.recipe.isTuneOn(group) },
                                 set: { on in var r = session.recipe; r.setTune(group, on: on); session.recipe = r })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MyTune \(group.title.lowercased())").font(.headline)
                    Text(session.recipe.isTuneOn(group) ? "Your usual edits are on" : "Off: only what you change here is applied")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if session.isAnalyzing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking at your photo…").foregroundStyle(.secondary)
                }
            } else {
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

            if group == .face && !session.isAnalyzing {
                Divider()
                smoothBrushControls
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
            Toggle(isOn: Binding(get: { brushTool == .erase }, set: { on in
                brushTool = on ? .erase : nil
                eraserOn = false
                if !on { pendingErase = [] }
            })) {
                Label("Erase brush", systemImage: "eraser")
            }
            if brushTool == .erase {
                brushSettings(undo: { if !pendingErase.isEmpty { pendingErase.removeLast() } },
                              clear: { pendingErase = [] }, canUndo: !pendingErase.isEmpty)
                Button {
                    session.addStrokes(pendingErase)
                    pendingErase = []
                    eraserOn = false
                } label: {
                    Label("Erase painted area", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.blush)
                .disabled(!pendingErase.contains(where: { !$0.isEraser }))
            }
            if !session.strokes.isEmpty {
                HStack {
                    Button { session.undoStroke() } label: { Label("Bring back last erase", systemImage: "arrow.uturn.backward") }
                    Spacer()
                    Button(role: .destructive) { session.clearStrokes() } label: { Label("Bring all back", systemImage: "xmark.circle") }
                }
                .font(.footnote)
                .buttonStyle(.bordered)
            }
        }
    }

    /// The smoothing brush, for skin areas the user picks.
    private var smoothBrushControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { brushTool == .smooth }, set: { on in
                brushTool = on ? .smooth : nil
                eraserOn = false
            })) {
                Label("Smooth brush", systemImage: "paintbrush.pointed")
            }
            if brushTool == .smooth {
                brushSettings(undo: { session.undoSmoothStroke() }, clear: { session.clearSmoothStrokes() },
                              canUndo: !session.smoothStrokes.isEmpty)
                HStack {
                    Text("Strength").font(.footnote)
                    Slider(value: $smoothStrength, in: 0.2...1).tint(Theme.blush)
                }
            }
        }
    }

    /// Brush or rub out, brush size, and undo for each stroke.
    private func brushSettings(undo: @escaping () -> Void, clear: @escaping () -> Void, canUndo: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $eraserOn) {
                Label("Paint", systemImage: "paintbrush").tag(false)
                Label("Rub out", systemImage: "eraser.line.dashed").tag(true)
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Size").font(.footnote)
                Slider(value: $brushSize, in: 0...1).tint(Theme.blush)
                Circle().fill(Theme.blush.opacity(0.6)).frame(width: brushPoints / 2.2, height: brushPoints / 2.2).frame(width: 30)
            }
            HStack {
                Button(action: undo) { Label("Undo stroke", systemImage: "arrow.uturn.backward") }.disabled(!canUndo)
                Spacer()
                Button(role: .destructive, action: clear) { Label("Clear", systemImage: "xmark.circle") }.disabled(!canUndo)
            }
            .font(.footnote)
            .buttonStyle(.bordered)
        }
    }

    private func featureRow(_ feature: EditFeature) -> some View {
        FeatureRow(feature: feature,
                   setting: Binding(get: { session.recipe[feature] },
                                    set: { value in
                                        // Moving a slider changes only that edit. It never brings back the rest of the tune.
                                        var r = session.recipe
                                        if !r.isGroupEnabled(feature.group) { r.setTune(feature.group, on: false) }
                                        r[feature] = value
                                        session.recipe = r
                                    }))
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
