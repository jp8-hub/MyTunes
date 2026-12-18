import SwiftUI

/// Shows a photo with its edits and lets the user change every edit by hand.
struct EditorView: View {
    @ObservedObject var session: EditSession
    @State private var group: EditGroup = .face
    @State private var showOriginal = false
    @State private var eraseMode = false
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
            .padding()

            ScrollView {
                controls(for: group).padding(.horizontal)
            }
            .frame(height: 300)
        }
    }

    // MARK: Photo

    private var photo: some View {
        GeometryReader { geo in
            let image = showOriginal ? session.original : (session.preview ?? session.original)
            let fitted = fittedRect(for: image.size, in: geo.size)
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                if session.isAnalyzing || session.isRendering {
                    ProgressView().tint(.white)
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding()
                }
                if eraseMode {
                    Text("Tap anything you want erased")
                        .font(.footnote.bold())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard eraseMode, fitted.contains(location) else { return }
                let x = (location.x - fitted.minX) / fitted.width
                let y = 1 - (location.y - fitted.minY) / fitted.height
                session.toggleErase(at: CGPoint(x: x, y: y))
            }
            .onLongPressGesture(minimumDuration: 0.15, maximumDistance: 30, pressing: { showOriginal = $0 }, perform: {})
        }
        .overlay(alignment: .bottomLeading) {
            Text("Hold to compare")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.7))
                .padding(8)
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

            if session.recipe.isGroupEnabled(group) {
                ForEach(group.features) { feature in
                    featureRow(feature)
                }
            }

            if group == .background {
                Divider()
                Button {
                    eraseMode.toggle()
                } label: {
                    Label(eraseMode ? "Done erasing" : "Erase clutter (tap objects)", systemImage: "eraser")
                }
                if !session.erasePoints.isEmpty {
                    Button("Undo all erasing", role: .destructive) { session.erasePoints = [] }
                }
                suggestionArea
            }
        }
        .padding(.bottom, 24)
    }

    private func featureRow(_ feature: EditFeature) -> some View {
        let setting = Binding(get: { session.recipe[feature] },
                              set: { session.recipe[feature] = $0 })
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(feature.title, isOn: setting.enabled)
            if setting.wrappedValue.enabled && !feature.isSwitchOnly {
                Slider(value: setting.amount, in: feature.range)
            }
        }
    }

    // MARK: AI suggestion (only when asked)

    @ViewBuilder
    private var suggestionArea: some View {
        if let suggestion {
            VStack(alignment: .leading, spacing: 10) {
                Label("Suggestion", systemImage: "sparkles").font(.subheadline.bold())
                Text(suggestion.text)
                HStack {
                    if !suggestion.changes.isEmpty {
                        Button("Apply") {
                            session.apply(suggestion)
                            self.suggestion = nil
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Dismiss") { self.suggestion = nil }
                }
            }
            .padding()
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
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
