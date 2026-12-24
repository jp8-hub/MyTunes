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
    @State private var showStyle = false
    @State private var showPhotosGuide = false
    @State private var demoBatch: [UIImage] = []
    @AppStorage("photosGuideCardHidden.v1") private var guideCardHidden = false
    /// The guide opens by itself once, the first time the start page shows a tune.
    @AppStorage("photosGuideShown.v1") private var guideShown = false
    /// The first photo was saved: only then the Photos-app guide comes (never over the "tune ready" moment).
    @AppStorage("savedOnce.v1") private var savedOnce = false

    /// Several photos to edit at once.
    struct BatchJob: Hashable {
        let id = UUID()
        let items: [PhotosPickerItem]
        var files: [URL] = []
    }

    @Environment(\.scenePhase) private var scenePhase

    /// Photos shared from the Photos app (Share > MyTune): one opens in the editor, several in a batch.
    private func openShared() {
        let files = SharedStore.takeInbox()
        guard !files.isEmpty, store.profile != nil else { return }
        if files.count == 1 {
            guard let data = try? Data(contentsOf: files[0]), let image = UIImage(data: data) else { return }
            let opened = EditSession(image: image.resized(maxSide: 4096), recipe: store.recipeForNewPhoto(), isAutoEdit: true)
            opened.origin = PhotoOrigin(data: data)
            opened.habits = store.habits
            opened.startAutosave()
            batch = nil
            session = opened
        } else {
            session = nil
            batch = BatchJob(items: [], files: files)
        }
    }

    /// Once, after the first photo was saved and the user is back home: how to use MyTune from the
    /// Photos app. Never right after setup, so it doesn't cover the "your tune is ready" moment.
    private func offerPhotosGuide() async {
        guard store.profile != nil, savedOnce, !guideShown, !SelfTest.isRequested,
              !ProcessInfo.processInfo.arguments.contains("-demo-editor") else { return }
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard session == nil, !askToRecover else { return }
        guideShown = true
        showPhotosGuide = true
    }

    /// "Recently edited": the last saved photos, newest first.
    @State private var recent: [RecentEdits.Entry] = []

    private func loadRecent() {
        #if DEBUG
        // Screenshots in the simulator: three bundled test photos as recently edited.
        if ProcessInfo.processInfo.arguments.contains("-demo-recent"), RecentEdits.list().isEmpty {
            for name in ["selftest-portrait", "selftest-beach", "selftest-sit-bench"] {
                guard let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
                      let image = UIImage(contentsOfFile: url.path) else { continue }
                let state = Autosave.State(recipe: .neutral, autoRecipe: nil, strokes: [], smoothStrokes: [], pushes: nil,
                                           crop: CropSettings(), focusCentres: nil, selectedPerson: nil, isAutoEdit: false)
                RecentEdits.add(id: UUID(), original: image, edited: image, state: state)
            }
            RecentEdits.flush()
        }
        #endif
        recent = RecentEdits.list()
    }

    /// Opens a recently edited photo again, with all its edits, to change it further.
    private func open(_ entry: RecentEdits.Entry) {
        guard let image = RecentEdits.original(entry.id) else { loadRecent(); return }
        Haptics.tick()
        let restored = EditSession(image: image, recipe: entry.state.recipe, isAutoEdit: entry.state.isAutoEdit, restoring: entry.state)
        restored.recentID = entry.id
        restored.habits = store.habits
        restored.startAutosave()
        session = restored
    }

    private var recentRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recently edited").font(.headline).foregroundStyle(Theme.ink)
                Spacer()
                Text("Tap to keep editing").font(.footnote).foregroundStyle(Theme.muted)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(recent) { entry in
                        Button { open(entry) } label: {
                            ZStack {
                                Theme.soft
                                if let thumb = RecentEdits.thumbnail(entry.id) {
                                    Image(uiImage: thumb).resizable().scaledToFill()
                                }
                            }
                            .frame(width: 92, height: 116)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edited photo, saved \(entry.savedAt.formatted(.relative(presentation: .named)))")
                        .accessibilityHint("Opens it with all its edits")
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if let profile = store.profile {
                        TuneCard(profile: profile, title: store.styleTitle, photoCount: store.tunePhotoCount,
                                 updated: store.tuneUpdated, openStyle: { showStyle = true })
                    }
                    actions
                    if !recent.isEmpty { recentRow }
                    if !guideCardHidden {
                        PhotosGuideCard(open: { showPhotosGuide = true },
                                        close: { withAnimation { guideCardHidden = true } })
                    }
                    styleRow
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 30)
            }
            .background(Theme.paper.ignoresSafeArea())
            .navigationDestination(isPresented: $showStyle) { StyleView() }
            .sheet(isPresented: $showPhotosGuide) { PhotosGuideView() }
            .navigationTitle("MyTune")
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $session) { session in
                PhotoResultView(session: session)
            }
            .navigationDestination(item: $batch) { job in
                BatchView(items: job.items, sharedFiles: job.files, recipe: store.recipeForNewPhoto(), demoPhotos: demoBatch)
            }
        }
        .onOpenURL { url in if url.scheme == "mytune" { openShared() } }
        .onChange(of: scenePhase) { _, phase in if phase == .active { openShared() } }
        .task {
            #if DEBUG && targetEnvironment(simulator)
            // `-demo-editor` (simulator only): open a bundled test photo, to look at the editor.
            if ProcessInfo.processInfo.arguments.contains("-demo-editor"),
               let url = Bundle.main.url(forResource: "selftest-portrait.jpg", withExtension: nil),
               let image = UIImage(contentsOfFile: url.path) {
                session = EditSession(image: image, recipe: store.recipeForNewPhoto(), isAutoEdit: true)
                // `-demo-live`: as if it were a Live Photo (for the LIVE badge).
                if ProcessInfo.processInfo.arguments.contains("-demo-live") { session?.live = LiveSource(photo: url, video: url, identifier: nil) }
                return
            }
            // `-demo-screen style|guide|batch`: open that screen, for screenshots.
            if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-demo-screen"), i + 1 < ProcessInfo.processInfo.arguments.count {
                switch ProcessInfo.processInfo.arguments[i + 1] {
                case "style": showStyle = true
                case "guide": showPhotosGuide = true
                case "batch":
                    demoBatch = ["selftest-group.jpg", "selftest-portrait.jpg", "selftest-beach.jpg", "selftest-side.jpg"]
                        .compactMap { Bundle.main.url(forResource: $0, withExtension: nil).flatMap { UIImage(contentsOfFile: $0.path) } }
                    batch = BatchJob(items: [])
                default: break
                }
                return
            }
            #endif
            openShared()
            await offerPhotosGuide()
            // The app stopped while a photo was open: offer to carry on with it.
            guard session == nil, recovered == nil, let found = Autosave.load() else { return }
            recovered = found
            askToRecover = true
        }
        .onChange(of: session == nil) { _, closed in
            if closed { Task { await offerPhotosGuide() } }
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
        .onAppear { loadRecent() }
        .onReceive(NotificationCenter.default.publisher(for: .recentEditsChanged)) { _ in loadRecent() }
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

extension HomeView {
    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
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
            Spacer(minLength: 8)
            // The logo, bare (no tile): opens the tune.
            Button { showStyle = true } label: {
                Image("Monogram")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 29)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("MyTune")
            .accessibilityHint("Opens your tune")
        }
        .padding(.top, 8)
    }

    private var actions: some View {
        VStack(spacing: 12) {
            PhotosPicker(selection: $pickerItem, matching: .images) {
                HStack(spacing: 10) {
                    if isLoading { ProgressView().tint(Theme.paper) } else { Image(systemName: "sparkles") }
                    Text(isLoading ? "Opening…" : "Edit a photo")
                }
                .font(.headline)
                .foregroundStyle(Theme.paper)
                .frame(maxWidth: .infinity, minHeight: 62)
                .background(Theme.ink, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            }
            .disabled(isLoading)
            .accessibilityHint("Pick a photo. Your tune is applied straight away.")

            PhotosPicker(selection: $batchItems, maxSelectionCount: 30, matching: .images) {
                HStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up")
                    Text("Edit several at once")
                    Text("up to 30")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.blush)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.soft, in: Capsule())
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.primary.opacity(0.06)))
            }
        }
    }

    private var styleRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { showStyle = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(Theme.blush)
                        .frame(width: 24)
                    Text(store.styleTitle)
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            Text("See and change the exact values MyTune learned, your name, or redo the 3-photo setup.")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 4)
            Text("Everything stays on your iPhone.")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 4)
        }
    }
}

/// The dark Tune card: what MyTune learned, and which areas it applies to every new photo.
struct TuneCard: View {
    @EnvironmentObject private var store: ProfileStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let profile: EditRecipe
    let title: String
    let photoCount: Int
    let updated: Date?
    let openStyle: () -> Void
    @State private var drift = false

    private static let card = Color(red: 0x1C / 255, green: 0x1B / 255, blue: 0x1D / 255)
    private static let wine = Color(red: 0x5A / 255, green: 0x1E / 255, blue: 0x30 / 255)
    private static let pale = Color(red: 0xF6 / 255, green: 0xE1 / 255, blue: 0xE4 / 255)

    /// The strongest learned edits, such as "Waist −35" or "Blush Rose 40".
    private var chips: [(String, String)] {
        EditFeature.allCases
            .filter { !$0.isSwitchOnly && abs(profile[$0].amount) >= 0.05 && profile[$0].enabled }
            .sorted { abs(profile[$0].amount) > abs(profile[$1].amount) }
            .prefix(6)
            .map { feature in
                let v = Int((profile[feature].amount * 100).rounded())
                let number = v > 0 && feature.endLabels != nil ? "+\(v)" : (v < 0 ? "\u{2212}\(-v)" : "\(v)")
                let shade = feature.shades.isEmpty ? "" : feature.shade(profile[feature].option).name + " "
                return (feature.title, shade + number)
            }
    }

    private var subtitle: String {
        var text = "Learned from \(photoCount) photos"
        if let updated {
            text += " · updated " + updated.formatted(.relative(presentation: .named))
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("YOUR LOOK, LEARNED")
                        .font(.caption2.weight(.semibold))
                        .tracking(1.2)
                        .foregroundStyle(.white.opacity(0.55))
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 8)
                Button(action: openStyle) {
                    Text("Edit")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(title)")
            }

            if chips.isEmpty {
                Text("You like your photos natural, so MyTune changes very little.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(chips, id: \.0) { chip in
                        HStack(spacing: 5) {
                            Text(chip.0).foregroundStyle(.white)
                            Text(chip.1).foregroundStyle(Self.pale).monospacedDigit()
                        }
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.09), in: Capsule())
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("APPLY TO EVERY PHOTO")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.55))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(EditGroup.allCases) { group in
                        let on = store.isAutoApplied(group)
                        Button {
                            withAnimation(.snappy) { store.binding(for: group).wrappedValue.toggle() }
                            Haptics.toggle()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: group.systemImage)
                                Text(group.title).lineLimit(1).minimumScaleFactor(0.8)
                                Spacer(minLength: 0)
                                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(on ? .white : .white.opacity(0.45))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 46)
                            .background(on ? Theme.blush : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(group.title)
                        .accessibilityValue(on ? "Applied to every photo" : "Off")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
        }
        .padding(20)
        .background {
            ZStack {
                Self.card
                // The glows themselves never move (moving them slid their straight edge through the
                // card, which looked like a dark square): only their centres drift, so the pink stays
                // as rich as it was and the movement is a soft breathing of the light.
                RadialGradient(colors: [Theme.blush.opacity(0.75), Theme.blush.opacity(0.32), .clear],
                               center: UnitPoint(x: drift ? 0.93 : 1.02, y: drift ? 0.06 : -0.02),
                               startRadius: 0, endRadius: 330)
                RadialGradient(colors: [Self.wine.opacity(0.9), Self.wine.opacity(0.35), .clear],
                               center: UnitPoint(x: drift ? 0.04 : -0.02, y: drift ? 0.95 : 1.02),
                               startRadius: 0, endRadius: 310)
            }
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        .shadow(color: .black.opacity(0.22), radius: 22, y: 10)
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 14).repeatForever(autoreverses: true)) { drift = true }
        }
    }
}

/// Lays chips out in rows, wrapping to the next line when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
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
    /// Saved to Photos, and nothing changed since: leaving loses nothing.
    @State private var savedUnchanged = false
    @State private var confirmLeave = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        EditorView(session: session)
            .navigationTitle("Your photo")
            .navigationBarTitleDisplayMode(.inline)
            // No swipe-back: a stray swipe must never throw the photo away. Back asks first.
            .navigationBarBackButtonHidden(true)
            .onChange(of: session.recipe) { _, _ in savedUnchanged = false }
            .onChange(of: session.strokes.count) { _, _ in savedUnchanged = false }
            .onChange(of: session.smoothStrokes.count) { _, _ in savedUnchanged = false }
            .alert("Discard your changes?", isPresented: $confirmLeave) {
                Button("Keep editing", role: .cancel) {}
                Button("Discard changes", role: .destructive) { dismiss() }
            } message: {
                Text("This photo isn't saved to Photos yet.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        // Only ask when something the user did would be lost (opened and looked: just go back).
                        if savedUnchanged || !session.canUndo { dismiss() } else { confirmLeave = true }
                    } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach(ShareFormat.allCases) { format in
                            Button { share(format) } label: { Label(format.title, systemImage: format.symbol) }
                        }
                    } label: {
                        if isSharing { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
                    }
                    .disabled(isSharing || isSaving || session.isAnalyzing)
                    .accessibilityLabel("Share")
                }
                ToolbarItem(placement: .confirmationAction) {
                    // A clear, filled button: it must never look disabled when it isn't.
                    Button { save() } label: {
                        Text(isSaving ? (liveProgress.map { "Live \(Int($0 * 100)) %" } ?? "Saving…") : "Save").font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.blush)
                    .foregroundStyle(.white)
                    .buttonBorderShape(.capsule)
                    .disabled(isSaving || isSharing || session.isAnalyzing)
                }
            }
            .alert("Save as a still photo?", isPresented: $askStill) {
                Button("Save Still Photo") { saveStill() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("\(session.liveBlockers.joined(separator: ", ")) can't move with the Live Photo yet, so this one is saved as a still photo. Face, make-up and light work in Live.")
            }
            .alert(savedMessage ?? "", isPresented: Binding(get: { savedMessage != nil },
                                                            set: { if !$0 { savedMessage = nil; offerToRemember() } })) {
                Button("OK", role: .cancel) {}
            }
            .sheet(isPresented: Binding(get: { shareFile != nil }, set: { if !$0 { shareFile = nil; offerToRemember() } })) {
                ShareSheet(items: shareFile.map { [$0] } ?? [])
            }
            .overlay(alignment: .bottom) {
                if let toast { Toast(text: toast).padding(.bottom, 36) }
            }
            .overlay(alignment: .bottom) {
                if askToRemember { rememberCard }
            }
            .animation(Theme.spring, value: askToRemember)
    }

    /// "Remember this for your next photos?" as a card at the bottom, not a system alert.
    private var rememberCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                IconTile(symbol: "sparkles", size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remember this for next time?").font(Theme.Font.rowTitle).foregroundStyle(Theme.ink)
                    Text(changesText).font(.footnote).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: Theme.Space.s) {
                Button("Just this photo") {
                    session.markLearned()
                    askToRemember = false
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("Remember") {
                    // A short thank-you that says what the tune now knows.
                    let learned = session.changesFromMyTune.prefix(3).map { Self.friendly($0.feature, up: $0.to > $0.from) }
                    if let profile = store.profile {
                        store.profile = session.learnedProfile(from: profile)
                        Task { store.addMyFace(await session.editedFacePrint()) }
                    }
                    session.markLearned()
                    Haptics.success()
                    askToRemember = false
                    showLearned(learned)
                }
                .buttonStyle(PrimaryButtonStyle(tint: Theme.blush))
            }
        }
        .card(radius: Theme.Radius.xl, padding: Theme.Space.xl)
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.s)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// In words, not numbers: "You made your waist slimmer and the photo brighter."
    private var changesText: String {
        let phrases = session.changesFromMyTune.prefix(4).map { Self.friendly($0.feature, up: $0.to > $0.from) }
        guard !phrases.isEmpty else { return "MyTune can learn from your changes." }
        let list = phrases.count > 1 ? phrases.dropLast().joined(separator: ", ") + " and " + phrases.last! : phrases[0]
        let more = session.changesFromMyTune.count > 4 ? ", and a few more things" : ""
        return "You " + list + more + ". Want MyTune to do that for you next time?"
    }

    /// One change, said the way a friend would: "made your waist slimmer", "warmed up the light".
    static func friendly(_ feature: EditFeature, up: Bool) -> String {
        switch feature {
        case .exposure: return up ? "made the photo brighter" : "made the photo darker"
        case .warmth: return up ? "warmed up the light" : "cooled down the light"
        case .contrast: return up ? "added punch" : "softened the contrast"
        case .saturation: return up ? "made colours richer" : "made colours softer"
        case .smoothSkin: return up ? "smoothed your skin more" : "kept more skin texture"
        case .whitenTeeth: return up ? "made your teeth whiter" : "kept your teeth more natural"
        case .brightenEyes: return up ? "brightened your eyes more" : "brightened your eyes less"
        case .blurBackground: return up ? "blurred the background more" : "kept the background sharper"
        default:
            // The body part, not the slider's name: "face size" → "face", "nose width" → "nose".
            let parts: [EditFeature: String] = [.faceSize: "face", .faceWidth: "face", .faceHeight: "face",
                                                .eyeSize: "eyes", .noseWidth: "nose", .noseLength: "nose",
                                                .legWidth: "legs", .neckWidth: "neck", .upperArms: "upper arms"]
            let name = parts[feature] ?? feature.title.lowercased()
            if feature == .lengthenLegs { return up ? "made your legs longer" : "kept your legs as they are" }
            if let ends = feature.endLabels {
                let word = up ? ends.plus : ends.minus
                let whose = feature.group == .background ? "the" : "your"
                return "made \(whose) \(name) \(word)"
            }
            return up ? "used more \(name)" : "used less \(name)"
        }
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

    private func share(_ format: ShareFormat = .photo) {
        isSharing = true
        Task {
            if format == .photo {
                shareFile = await session.exportFile()
            } else if let cg = await session.renderFullSizeImage() {
                let edited = UIImage(cgImage: cg).cropped(to: session.crop)
                let made: UIImage
                switch format {
                case .beforeAfter: made = SharePictures.beforeAfter(original: session.original.cropped(to: session.crop), edited: edited)
                case .post: made = SharePictures.framed(edited, aspect: 4.0 / 5.0)
                default: made = SharePictures.framed(edited, aspect: 9.0 / 16.0)
                }
                shareFile = SharePictures.file(made, name: "MyTune-\(format.rawValue)-\(Int(Date().timeIntervalSince1970))")
            }
            if shareFile == nil { savedMessage = "Sorry, the photo couldn't be prepared for sharing." }
            isSharing = false
        }
    }

    @State private var toast: String?

    /// "Saved" as a short toast with a haptic; then, if the edits changed MyTune's, the remember card.
    private func showToast(_ text: String) {
        Haptics.success()
        withAnimation(Theme.spring) { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation(Theme.spring) { toast = nil }
            try? await Task.sleep(nanoseconds: 250_000_000)
            offerToRemember()
        }
    }

    /// "Your tune learned: you made your waist slimmer." Shown once, after "Remember".
    private func showLearned(_ phrases: [String]) {
        let list = phrases.count > 1 ? phrases.dropLast().joined(separator: ", ") + " and " + phrases.last! : (phrases.first ?? "your changes")
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            withAnimation(Theme.spring) { toast = "Your tune learned: " + list }
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation(Theme.spring) { toast = nil }
        }
    }

    @State private var askStill = false
    @State private var liveProgress: Double?

    private func save() {
        // A Live Photo with edits that can't move with its movie yet: ask before saving it as a still.
        if session.live != nil, session.keepLive, !session.liveBlockers.isEmpty { askStill = true; return }
        if session.live != nil, session.keepLive { saveLive(); return }
        saveStill()
    }

    private func saveLive() {
        isSaving = true
        liveProgress = 0
        Task {
            if let made = await session.exportLive(progress: { liveProgress = $0 }) {
                let result = await LiveExport.save(photo: made.photo, video: made.video)
                if case .saved = result { showToast("Saved to Photos as a Live Photo"); savedUnchanged = true; UserDefaults.standard.set(true, forKey: "savedOnce.v1"); session.rememberAsRecent { NotificationCenter.default.post(name: .recentEditsChanged, object: nil) } }
                else { savedMessage = PhotoExport.message(for: result) }
                try? FileManager.default.removeItem(at: made.photo)
                try? FileManager.default.removeItem(at: made.video)
            } else {
                savedMessage = "Sorry, the Live Photo couldn't be made. You can save it as a still photo: tap LIVE to switch."
            }
            liveProgress = nil
            isSaving = false
        }
    }

    private func saveStill() {
        isSaving = true
        Task {
            // The real result: permission asked, the file written with its date, place and HDR,
            // and only "Saved" when Photos really has it.
            if let file = await session.exportFile() {
                let result = await PhotoExport.saveToPhotos([file])
                if case .saved = result { showToast("Saved to Photos"); savedUnchanged = true; UserDefaults.standard.set(true, forKey: "savedOnce.v1"); session.rememberAsRecent { NotificationCenter.default.post(name: .recentEditsChanged, object: nil) } }
                else { savedMessage = PhotoExport.message(for: result) }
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

extension Notification.Name {
    /// A photo was saved, so "Recently edited" has a new first photo.
    static let recentEditsChanged = Notification.Name("MyTune.recentEditsChanged")
}
