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

    /// Several photos to edit at once.
    struct BatchJob: Hashable {
        let id = UUID()
        let items: [PhotosPickerItem]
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
                BatchView(items: job.items, recipe: store.recipeForNewPhoto(), demoPhotos: demoBatch)
            }
        }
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
            // Once, right after setup: how to use MyTune from the Photos app.
            if store.profile != nil, !guideShown, !SelfTest.isRequested, !ProcessInfo.processInfo.arguments.contains("-demo-editor") {
                guideShown = true
                try? await Task.sleep(nanoseconds: 700_000_000)
                if session == nil && Autosave.load() == nil { showPhotosGuide = true }
            }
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
                // The glows are larger than the card, so while they drift their edges never show
                // inside it (a straight edge moving through the card looked like a dark square).
                RadialGradient(colors: [Theme.blush.opacity(0.55), Theme.blush.opacity(0.18), Theme.blush.opacity(0)], center: .topTrailing,
                               startRadius: 0, endRadius: 340)
                    .padding(-80)
                    .offset(x: drift ? -18 : 8, y: drift ? 14 : -6)
                RadialGradient(colors: [Self.wine.opacity(0.7), Self.wine.opacity(0.22), Self.wine.opacity(0)], center: .bottomLeading,
                               startRadius: 0, endRadius: 320)
                    .padding(-80)
                    .offset(x: drift ? 12 : -6, y: drift ? -10 : 6)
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
                        if savedUnchanged { dismiss() } else { confirmLeave = true }
                    } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .disabled(isSaving)
                }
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
                    if let profile = store.profile {
                        store.profile = session.learnedProfile(from: profile)
                        Task { store.addMyFace(await session.editedFacePrint()) }
                    }
                    session.markLearned()
                    Haptics.success()
                    askToRemember = false
                }
                .buttonStyle(PrimaryButtonStyle(tint: Theme.blush))
            }
        }
        .card(radius: Theme.Radius.xl, padding: Theme.Space.xl)
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.s)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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
                if case .saved = result { showToast("Saved to Photos as a Live Photo"); savedUnchanged = true }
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
                if case .saved = result { showToast("Saved to Photos"); savedUnchanged = true }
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
