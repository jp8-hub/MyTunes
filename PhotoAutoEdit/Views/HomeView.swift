import PhotosUI
import SwiftUI

/// After setup: pick any photo and it is edited with the saved style straight away.
struct HomeView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var pickerItem: PhotosPickerItem?
    @State private var batchItems: [PhotosPickerItem] = []
    @State private var batch: BatchJob?
    @State private var session: EditSession?
    @State private var isLoading = false
    /// A photo that was open when the app stopped (crash or force-quit), offered again.
    @State private var recovered: (image: UIImage, state: Autosave.State)?
    @State private var askToRecover = false

    /// Several photos to edit at once.
    struct BatchJob: Hashable {
        let id = UUID()
        let items: [PhotosPickerItem]
    }

    var body: some View {
        NavigationStack {
            Form {
                if let profile = store.profile {
                    Section {
                        MyTuneCard(profile: profile, title: store.styleTitle)
                    } header: {
                        HStack(spacing: 16) {
                            Image("Monogram")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 44)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                if let greeting = store.greeting {
                                    Text(greeting)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.blush)
                                }
                                Text("MyTune")
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundStyle(Theme.ink)
                                    .accessibilityAddTraits(.isHeader)
                                Text(Theme.tagline)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.muted)
                            }
                        }
                        .textCase(nil)
                        .padding(.leading, -20)
                        .padding(.top, 8)
                        .padding(.bottom, 14)
                    }
                }

                Section {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label(isLoading ? "Loading…" : "Edit a photo", systemImage: "wand.and.stars")
                            .font(.headline)
                    }
                    .disabled(isLoading)
                    PhotosPicker(selection: $batchItems, maxSelectionCount: 30, matching: .images) {
                        Label("Edit several photos at once", systemImage: "square.stack.3d.up")
                    }
                } footer: {
                    Text("MyTune is applied automatically. You can still change anything on every photo.")
                }

                Section("Apply automatically") {
                    ForEach(EditGroup.allCases) { group in
                        Toggle(isOn: store.binding(for: group)) {
                            Label(group.title, systemImage: group.systemImage)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        StyleView()
                    } label: {
                        Label(store.styleTitle, systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("See and change the exact values MyTune learned, or redo the 3-photo setup.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .navigationTitle("MyTune")
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $session) { session in
                PhotoResultView(session: session)
            }
            .navigationDestination(item: $batch) { job in
                BatchView(items: job.items, recipe: store.recipeForNewPhoto())
            }
        }
        .task {
            // The app stopped while a photo was open: offer to carry on with it.
            guard session == nil, recovered == nil, let found = Autosave.load() else { return }
            recovered = found
            askToRecover = true
        }
        .alert("Continue your last photo?", isPresented: $askToRecover) {
            Button("Continue") {
                guard let found = recovered else { return }
                let restored = EditSession(image: found.image, recipe: found.state.recipe,
                                           isAutoEdit: found.state.isAutoEdit, restoring: found.state)
                restored.habits = store.habits
                restored.startAutosave()
                session = restored
                recovered = nil
            }
            Button("Discard", role: .destructive) { Autosave.clear(); recovered = nil }
        } message: {
            Text("The app closed while you were editing. Your photo and all your changes are still here.")
        }
        .onChange(of: session) { old, new in
            // Back from the editor on purpose: nothing to bring back later.
            if new == nil { old?.stopAutosave() }
        }
        .onChange(of: batchItems) { _, items in
            guard !items.isEmpty else { return }
            batch = BatchJob(items: items)
            batchItems = []
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            isLoading = true
            let recipe = store.recipeForNewPhoto()
            Task {
                session = await EditSession.load(from: item, recipe: recipe, isAutoEdit: true)
                session?.habits = store.habits
                session?.startAutosave()
                isLoading = false
                pickerItem = nil
            }
        }
    }
}

/// The edited photo, with manual touch-ups and saving.
struct PhotoResultView: View {
    @EnvironmentObject private var store: ProfileStore
    @ObservedObject var session: EditSession
    @State private var isSaving = false
    @State private var isSharing = false
    @State private var savedMessage: String?
    @State private var shareFile: URL?
    @State private var askToRemember = false

    var body: some View {
        EditorView(session: session)
            .navigationTitle("Your photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { share() } label: {
                        if isSharing { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
                    }
                    .disabled(isSharing || isSaving || session.isAnalyzing)
                    .accessibilityLabel("Share")
                }
                ToolbarItem(placement: .confirmationAction) {
                    // A clear, filled button: it must never look disabled when it isn't.
                    Button { save() } label: {
                        Text(isSaving ? "Saving…" : "Save").font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.blush)
                    .foregroundStyle(.white)
                    .buttonBorderShape(.capsule)
                    .disabled(isSaving || isSharing || session.isAnalyzing)
                }
            }
            .alert(savedMessage ?? "", isPresented: Binding(get: { savedMessage != nil },
                                                            set: { if !$0 { savedMessage = nil; offerToRemember() } })) {
                Button("OK", role: .cancel) {}
            }
            .sheet(isPresented: Binding(get: { shareFile != nil }, set: { if !$0 { shareFile = nil; offerToRemember() } })) {
                ShareSheet(items: shareFile.map { [$0] } ?? [])
            }
            .alert("Remember this for your next photos?", isPresented: $askToRemember) {
                Button("Just this photo", role: .cancel) { session.markLearned() }
                Button("Remember") {
                    if let profile = store.profile {
                        store.profile = session.learnedProfile(from: profile)
                        Task { store.addMyFace(await session.editedFacePrint()) }
                    }
                    session.markLearned()
                }
                .keyboardShortcut(.defaultAction)
            } message: {
                Text(changesText)
            }
    }

    /// "You changed: Waist −30 → −50, Brightness +20 → +40."
    private var changesText: String {
        func shown(_ value: Double) -> String {
            let v = Int((value * 100).rounded())
            return v > 0 ? "+\(v)" : "\(v)"
        }
        let parts = session.changesFromMyTune.prefix(5).map { "\($0.feature.title) \(shown($0.from)) → \(shown($0.to))" }
        let more = session.changesFromMyTune.count > 5 ? " and more" : ""
        return "You changed " + parts.joined(separator: ", ") + more + ". MyTune can use this from now on."
    }

    /// After saving or sharing: if the user changed MyTune's edits, ask whether to keep learning from them.
    private func offerToRemember() {
        if let record = session.takeHabitRecord() { store.record(record) }
        guard store.profile != nil, !session.changesFromMyTune.isEmpty else { return }
        // Let the alert or share sheet finish closing first.
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            askToRemember = true
        }
    }

    private func share() {
        isSharing = true
        Task {
            shareFile = await session.exportFile()
            if shareFile == nil { savedMessage = "Sorry, the photo couldn't be prepared for sharing." }
            isSharing = false
        }
    }

    private func save() {
        isSaving = true
        Task {
            // The real result: permission asked, the file written with its date, place and HDR,
            // and only "Saved" when Photos really has it.
            if let file = await session.exportFile() {
                let result = await PhotoExport.saveToPhotos([file])
                savedMessage = PhotoExport.message(for: result)
                if case .saved = result { Haptics.success() }
                try? FileManager.default.removeItem(at: file)
            } else {
                savedMessage = "Sorry, the photo couldn't be prepared. Please try again."
            }
            isSaving = false
        }
    }
}

extension EditSession: Hashable {
    nonisolated static func == (lhs: EditSession, rhs: EditSession) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The MyTune card: what the app learned from the test photos, in plain words.
struct MyTuneCard: View {
    let profile: EditRecipe
    var title = "MyTune"
    @State private var expanded = false

    var body: some View {
        let lines = MyTuneSummary.lines(for: profile)
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: "sparkles")
                .font(.headline)
                .foregroundStyle(Theme.blush)
            Text(MyTuneSummary.headline(for: profile))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(Array(lines.prefix(expanded ? lines.count : 4).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: line.group.systemImage)
                        .font(.caption)
                        .foregroundStyle(Theme.blush)
                        .frame(width: 18)
                    Text(line.text)
                }
                .font(.subheadline)
            }
            if lines.count > 4 {
                Button(expanded ? "Show less" : "Show all \(lines.count)") {
                    withAnimation { expanded.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 6)
    }
}
