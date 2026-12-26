import Photos
import PhotosUI
import SwiftUI
import Vision

/// Edits several photos at once with the user's MyTune.
/// 1. Looks at all photos and shows every person once (as a face bubble).
/// 2. The user is already picked (known from the photos they edited before); friends are optional.
/// 3. Only the picked people get face and body edits, in every photo they are in.
/// 4. A grid of the edited photos: hold one to see the original, tap it to fine-tune it.
struct BatchView: View {
    let items: [PhotosPickerItem]
    /// Photos shared from another app, as files.
    var sharedFiles: [URL] = []
    let recipe: EditRecipe
    /// Simulator screenshots only: photos given directly instead of picked.
    var demoPhotos: [UIImage] = []
    @EnvironmentObject private var store: ProfileStore
    @Environment(\.dismiss) private var dismiss

    /// One face found in one photo.
    struct FoundFace {
        var person: Int
        /// The person's middle (0...1, bottom-left), to focus the edits on them.
        var centre: CGPoint
        /// The face's middle (0...1, top-left), for the marker on the thumbnail.
        var faceCentre: CGPoint
        var faceSize: CGFloat
        var signature: FaceSignature
    }

    /// One photo of the batch.
    final class Photo: Identifiable {
        let id = UUID()
        var original: URL?
        var origin: PhotoOrigin?
        var edited: URL?
        var thumbnail: UIImage?
        var originalThumbnail: UIImage?
        var faces: [FoundFace] = []
        /// How many people the photo shows.
        var peopleCount = 0
        /// The user wasn't recognised among several people: the main person was edited as a guess.
        var guessed = false
        /// Saved to Photos (the user can leave single photos out).
        var keep = true
        /// The fine-tuned edits, once the user opened it in the editor.
        var session: EditSession?
        /// What "apply to all" rendered this photo with (before it was opened in the editor).
        var applied: (recipe: EditRecipe, shift: [EditFeature: Double])?
    }

    /// One person, seen in one or more photos.
    struct Person: Identifiable {
        let id: Int
        var face: UIImage
        var photoCount: Int
        /// This is the user (sure), or MyTune thinks so but asks.
        var isMe: Bool
        var isSure: Bool
    }

    enum Phase { case scanning, choosing, editing, done }

    @State private var phase: Phase = .scanning
    @State private var photos: [Photo] = []
    @State private var people: [Person] = []
    @State private var chosen: Set<Int> = []
    @State private var progress = 0
    @State private var isSaving = false
    @State private var message: String?
    @State private var shareFiles: [URL]?
    @State private var comparing: UUID?
    @State private var fineTuning: Photo?
    @State private var cancelled = false
    @State private var confirmLeave = false
    /// Bumped when a photo object changes, so the grid redraws.
    @State private var version = 0
    @State private var folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTune-batch-\(UUID().uuidString)")
    /// The batch's recipe: MyTune's, plus manual changes the user chose to apply to all photos.
    @State private var batchRecipe: EditRecipe?
    /// Manual changes made on one photo, offered for all the others.
    @State private var offer: ApplyOffer?
    /// Choosing which photos get the changes from one photo (nil: not choosing).
    @State private var applyTargets: Set<UUID>?
    @State private var applyingAll = false
    @State private var batchShift: [EditFeature: Double] = [:]

    struct ApplyOffer {
        var from: UUID
        var changes: [EditFeature: FeatureSetting]
        var groups: [String: Bool]
        var titles: [String]
        /// Light sliders that MyTune matches to each photo: what the user added or took away.
        var lightShift: [EditFeature: Double] = [:]
    }

    /// The person who is the user (an id in `people`), once known or confirmed.
    @State private var meID: Int?

    private var files: [URL] { photos.filter(\.keep).compactMap(\.edited) }
    private var myName: String {
        let name = store.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "You" : name
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch phase {
                case .scanning:
                    progressHeader("Looking at photo \(min(progress + 1, items.count)) of \(items.count)…", total: items.count)
                case .choosing:
                    choosePeople
                case .editing:
                    progressHeader("Editing photo \(min(progress + 1, photos.count)) of \(photos.count)…", total: photos.count)
                    grid
                case .done:
                    results
                }
            }
            .padding()
        }
        .overlay(alignment: .topTrailing) {
            WorkingBadge(label: phase == .scanning ? "Looking…" : phase == .editing || applyingAll ? "Applying…" : isSaving ? "Saving…" : nil)
                .padding(12)
                .allowsHitTesting(false)
        }
        .background(Theme.paper)
        .navigationTitle("Several photos")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    // Edited photos that aren't saved yet: ask before throwing them away.
                    if phase == .done && !files.isEmpty || phase == .editing || phase == .scanning { confirmLeave = true } else { dismiss() }
                } label: {
                    if phase == .scanning || phase == .editing { Text("Cancel") } else { Label("Back", systemImage: "chevron.backward") }
                }
            }
        }
        .confirmationDialog(phase == .done ? "Leave without saving?" : "Stop editing these photos?", isPresented: $confirmLeave,
                            titleVisibility: .visible) {
            Button(phase == .done ? "Discard edited photos" : "Stop", role: .destructive) {
                cancelled = true
                try? FileManager.default.removeItem(at: folder)
                dismiss()
            }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text(phase == .done ? "The edited photos are not in your Photos yet." : "Photos already edited are not kept.")
        }
        .task { await scan() }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { shareFiles != nil }, set: { if !$0 { shareFiles = nil } })) {
            ShareSheet(items: shareFiles ?? [])
        }
        .navigationDestination(item: Binding(get: { fineTuning.map(PhotoRef.init) }, set: { if $0 == nil { fineTuning?.session?.isQuiet = true; fineTuning = nil } })) { ref in
            if let session = ref.photo.session {
                BatchFineTuneView(session: session) { image in await finishFineTune(ref.photo, image: image) }
            }
        }
    }

    private struct PhotoRef: Hashable {
        let photo: Photo
        static func == (a: PhotoRef, b: PhotoRef) -> Bool { a.photo.id == b.photo.id }
        func hash(into hasher: inout Hasher) { hasher.combine(photo.id) }
    }

    private func progressHeader(_ text: String, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(text).font(Theme.Font.sectionTitle).foregroundStyle(Theme.ink)
                Spacer()
                Text("\(min(progress, total)) of \(total)").font(.footnote.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            ProgressView(value: Double(progress), total: Double(max(total, 1)))
                .tint(Theme.blush)
                .animation(Theme.spring, value: progress)
        }
    }

    // MARK: Choose people

    private var me: Person? { people.first(where: \.isMe) }

    private var choosePeople: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Who should MyTune edit?").font(Theme.Font.title).foregroundStyle(Theme.ink)
            if let me, !me.isSure {
                // Not sure: ask, never guess.
                HStack(spacing: 12) {
                    Image(uiImage: me.face).resizable().scaledToFill().frame(width: 44, height: 44).clipShape(Circle())
                    Text("Is this you?").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Yes") { confirmMe(me.id) }.buttonStyle(.borderedProminent).tint(Theme.ink).buttonBorderShape(.capsule)
                    Button("No") { rejectMe(me.id) }.buttonStyle(.bordered).tint(Theme.ink).buttonBorderShape(.capsule)
                }
                .card(radius: Theme.Radius.m, padding: Theme.Space.m)
            }
            Text(me?.isSure == true
                 ? "\(myName == "You" ? "You're" : myName + " is") already picked. Tap a friend to edit them too, in every photo they're in."
                 : "Tap the people to edit. They get edited in every photo they're in.")
                .font(.subheadline).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 14)], spacing: 16) {
                ForEach(people) { person in
                    let on = chosen.contains(person.id)
                    Button {
                        if on { chosen.remove(person.id) } else { chosen.insert(person.id) }
                    } label: {
                        VStack(spacing: 6) {
                            Image(uiImage: person.face).resizable().scaledToFill()
                                .frame(width: 76, height: 76).clipShape(Circle())
                                .overlay(Circle().stroke(on ? Theme.blush : Color.secondary.opacity(0.3), lineWidth: on ? 4 : 1))
                                .overlay(alignment: .bottomTrailing) {
                                    if on {
                                        Image(systemName: "checkmark.circle.fill").font(.title3)
                                            .foregroundStyle(.white, Theme.blush)
                                    }
                                }
                                .opacity(on ? 1 : 0.55)
                            Text(person.isMe ? (person.isSure ? myName : "\(myName)?") : "In \(person.photoCount) photo\(person.photoCount == 1 ? "" : "s")")
                                .font(.caption.weight(person.isMe ? .semibold : .regular))
                                .foregroundStyle(on || person.isMe ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if let me, me.isSure {
                foundStrip(me)
            }
            Button {
                Task { await editAll() }
            } label: {
                Label(chosen.isEmpty ? "Edit only light & colour" : "Edit \(photos.count) photos", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(Theme.blush).controlSize(.large)
        }
    }

    /// The photos MyTune found the user in, each with a ring on them. Tap one that isn't you.
    private func foundStrip(_ me: Person) -> some View {
        let found = photos.filter { $0.faces.contains { $0.person == me.id } }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Found \(myName == "You" ? "you" : myName) in \(found.count) of \(photos.count) photos")
                .font(.subheadline.weight(.semibold))
            Text("Tap a photo where that's not \(myName == "You" ? "you" : myName).").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(found) { photo in
                        let _ = version
                        thumbnail(photo.originalThumbnail, marker: photo.faces.first { $0.person == me.id }, size: 84)
                            .onTapGesture { notMe(in: photo, me: me.id) }
                    }
                }
            }
        }
    }

    /// A square photo thumbnail with a soft ring around the user's face.
    private func thumbnail(_ image: UIImage?, marker: FoundFace?, size: CGFloat, height: CGFloat? = nil) -> some View {
        Color.secondary.opacity(0.15)
            .frame(width: size, height: height ?? size)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .overlay {
                if let image, let marker {
                    GeometryReader { geo in
                        let p = Self.fillPosition(marker.faceCentre, image: image.size, box: geo.size)
                        let r = max(14, marker.faceSize * Self.fillScale(image.size, box: geo.size) * image.size.width * 0.75)
                        Circle().stroke(.white, lineWidth: 2).shadow(color: .black.opacity(0.4), radius: 2)
                            .frame(width: r * 2, height: r * 2)
                            .position(p)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }

    private static func fillScale(_ image: CGSize, box: CGSize) -> CGFloat {
        max(box.width / max(image.width, 1), box.height / max(image.height, 1))
    }

    /// Where a point (0...1, top-left) of an image lands when it fills `box` (centre-cropped).
    private static func fillPosition(_ point: CGPoint, image: CGSize, box: CGSize) -> CGPoint {
        let s = fillScale(image, box: box)
        let w = image.width * s, h = image.height * s
        return CGPoint(x: (box.width - w) / 2 + point.x * w, y: (box.height - h) / 2 + point.y * h)
    }

    private func confirmMe(_ id: Int) {
        guard let index = people.firstIndex(where: { $0.id == id }) else { return }
        people[index].isSure = true
        people[index].isMe = true
        chosen.insert(id)
        meID = id
        Haptics.recognized()
        // Learn from the confirmed faces (the clearest ones).
        for face in faces(of: id).sorted(by: { $0.faceSize > $1.faceSize }).prefix(3) { store.addMyFace(face.signature.archived()) }
    }

    private func rejectMe(_ id: Int) {
        guard let index = people.firstIndex(where: { $0.id == id }) else { return }
        for face in faces(of: id).prefix(3) { store.addNotMyFace(face.signature.archived()) }
        people[index].isMe = false
        people[index].isSure = false
        chosen.remove(id)
        meID = nil
    }

    /// One photo where the ring was on someone else: that face becomes its own person.
    private func notMe(in photo: Photo, me: Int) {
        guard let k = photo.faces.firstIndex(where: { $0.person == me }) else { return }
        store.addNotMyFace(photo.faces[k].signature.archived())
        let newID = (people.map(\.id).max() ?? 0) + 1
        photo.faces[k].person = newID
        let crop = photo.originalThumbnail.map { Self.cropAround(photo.faces[k], in: $0) } ?? UIImage()
        people.append(Person(id: newID, face: crop, photoCount: 1, isMe: false, isSure: false))
        if let i = people.firstIndex(where: { $0.id == me }) { people[i].photoCount -= 1 }
        version += 1
    }

    private func faces(of person: Int) -> [FoundFace] { photos.flatMap { $0.faces.filter { $0.person == person } } }

    private static func cropAround(_ face: FoundFace, in image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let side = max(face.faceSize * w * 1.6, 12)
        let rect = CGRect(x: face.faceCentre.x * w - side / 2, y: face.faceCentre.y * h - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        return cg.cropping(to: rect).map { UIImage(cgImage: $0) } ?? image
    }

    // MARK: Results

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
            ForEach(photos) { photo in
                let _ = version
                let shown = comparing == photo.id ? photo.originalThumbnail : photo.thumbnail
                let marker = meID.flatMap { id in chosen.contains(id) ? photo.faces.first { $0.person == id } : nil }
                GeometryReader { geo in
                    ZStack {
                        if let shown {
                            thumbnail(shown, marker: phase == .done && comparing != photo.id ? marker : nil, size: geo.size.width, height: geo.size.height)
                        } else if phase == .done {
                            Theme.soft.overlay { Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.blush) }
                        } else {
                            Theme.hairline.opacity(0.5).overlay { ProgressView().tint(Theme.blush) }
                        }
                    }
                }
                .frame(height: 140)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
                .overlay(alignment: .topLeading) {
                    if comparing == photo.id {
                        Text("Original").font(.caption2.bold()).padding(4)
                            .background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white).padding(4)
                    } else if phase == .done && photo.guessed {
                        // Several people and MyTune wasn't sure which one is the user: tap to choose.
                        Label("Guess", systemImage: "questionmark.circle.fill").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Theme.blush, in: Capsule()).foregroundStyle(.white).padding(4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if phase == .done && photo.edited != nil {
                        Button {
                            photo.keep.toggle(); version += 1
                            Haptics.toggle()
                        } label: {
                            Image(systemName: photo.keep ? "checkmark.circle.fill" : "circle")
                                .font(.title3).foregroundStyle(photo.keep ? Theme.blush : .white)
                                .shadow(color: .black.opacity(0.35), radius: 3)
                                .padding(6)
                        }
                        .accessibilityLabel(photo.keep ? "Will be saved" : "Left out")
                    }
                }
                .contentShape(Rectangle())
                // Hold to see the original, like everywhere else in MyTune; tap to fine-tune.
                .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 30) {
                } onPressingChanged: { pressing in
                    guard phase == .done else { return }
                    comparing = pressing ? photo.id : (comparing == photo.id ? nil : comparing)
                }
                .overlay {
                    if let targets = applyTargets, let offer, photo.id != offer.from {
                        RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous)
                            .strokeBorder(targets.contains(photo.id) ? Theme.blush : .clear, lineWidth: 3)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: targets.contains(photo.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(targets.contains(photo.id) ? Theme.blush : .white)
                                    .shadow(color: .black.opacity(0.35), radius: 3).padding(6)
                            }
                    }
                }
                .onTapGesture {
                    if var targets = applyTargets, let offer {
                        guard photo.id != offer.from else { return }
                        if targets.contains(photo.id) { targets.remove(photo.id) } else { targets.insert(photo.id) }
                        applyTargets = targets
                        Haptics.toggle()
                        return
                    }
                    guard phase == .done, photo.original != nil, comparing == nil else { return }
                    openFineTune(photo)
                }
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: Theme.Space.m) {
                IconTile(symbol: "checkmark", size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(photos.compactMap(\.edited).count) photo\(photos.compactMap(\.edited).count == 1 ? "" : "s") tuned").font(Theme.Font.title).foregroundStyle(Theme.ink)
                    Text("Edited with your MyTune").font(.footnote).foregroundStyle(Theme.muted)
                }
            }
            Text(meID != nil ? "The ring shows where MyTune found \(myName == "You" ? "you" : myName). Hold a photo to see the original. Tap it to fine-tune."
                             : "Hold a photo to see the original. Tap it to fine-tune.")
                .font(.footnote).foregroundStyle(.secondary)
            if let offer, photos.count > 1 {
                applyCard(offer)
            }
            grid
            if photos.contains(where: { $0.edited == nil }) {
                Text("Some photos couldn't be opened and were skipped.").font(.footnote).foregroundStyle(.secondary)
            }
            if !files.isEmpty {
                Button { saveAll() } label: {
                    Label(isSaving ? "Saving…" : (files.count == photos.compactMap(\.edited).count ? "Save all to Photos" : "Save \(files.count) to Photos"),
                          systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle()).disabled(isSaving)
                .padding(.top, Theme.Space.s)
                Button { shareFiles = files } label: {
                    Label(files.count == photos.compactMap(\.edited).count ? "Share all" : "Share \(files.count)", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }

    /// "Apply to all": the changes made by hand on one photo, for every other photo of the batch.
    private func applyCard(_ offer: ApplyOffer) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: "square.stack.3d.down.right").foregroundStyle(Theme.blush)
                Text("Use these changes on all photos?").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
            }
            Text(offer.titles.prefix(4).joined(separator: ", ") + (offer.titles.count > 4 ? " and \(offer.titles.count - 4) more" : "") +
                 ". Face and body changes go only to " + (myName == "You" ? "you" : myName) + "; each photo is checked on its own, the background never bends.")
                .font(.footnote).foregroundStyle(Theme.muted)
            if let targets = applyTargets {
                Text("Tap the photos that should get these changes.").font(.footnote.weight(.medium)).foregroundStyle(Theme.ink)
                HStack {
                    Button { Task { await applyToAll(offer, only: targets) } } label: {
                        Label(applyingAll ? "Applying… \(progress) of \(targets.count)" : "Apply to \(targets.count) photo\(targets.count == 1 ? "" : "s")",
                              systemImage: "checkmark").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle()).disabled(applyingAll || targets.isEmpty)
                    Button("Cancel") { withAnimation { applyTargets = nil } }
                        .buttonStyle(SecondaryButtonStyle()).disabled(applyingAll)
                }
            } else {
                HStack {
                    Button { Task { await applyToAll(offer) } } label: {
                        Label(applyingAll ? "Applying… \(progress) of \(photos.count - 1)" : "Apply to all", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle()).disabled(applyingAll)
                    Button("Choose") {
                        withAnimation { applyTargets = Set(photos.filter { $0.id != offer.from && $0.edited != nil }.map(\.id)) }
                    }
                    .buttonStyle(SecondaryButtonStyle()).disabled(applyingAll)
                }
                Button("Not now") { withAnimation { self.offer = nil } }
                    .font(.footnote).foregroundStyle(Theme.muted).disabled(applyingAll)
            }
            Text("Your saved MyTune stays as it is.").font(.caption2).foregroundStyle(Theme.muted)
        }
        .padding(Theme.Space.m)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.blush.opacity(0.08)))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// What the user changed by hand in the editor (sliders, switches and whole groups), compared
    /// with the batch's recipe. Brushes and crops belong to that one photo and are not carried over.
    private static func manualChanges(_ edited: EditRecipe, from base: EditRecipe) -> ApplyOffer? {
        var changes: [EditFeature: FeatureSetting] = [:]
        for feature in EditFeature.allCases where feature != .removePeople {
            let a = base[feature], b = edited[feature]
            if a.enabled != b.enabled || abs(a.amount - b.amount) >= 0.03 { changes[feature] = b }
        }
        var groups: [String: Bool] = [:]
        for group in EditGroup.allCases where base.isGroupEnabled(group) != edited.isGroupEnabled(group) {
            groups[group.rawValue] = edited.isGroupEnabled(group)
        }
        guard !changes.isEmpty || !groups.isEmpty else { return nil }
        // The light sliders are matched to each photo's own light: the change is carried, not the number.
        var shift: [EditFeature: Double] = [:]
        if base.lookTarget != nil {
            for feature in LookTarget.features where changes[feature] != nil && base[feature].enabled && edited[feature].enabled {
                shift[feature] = edited[feature].amount - base[feature].amount
                changes[feature] = nil
            }
        }
        let titles = EditGroup.allCases.filter { groups[$0.rawValue] != nil }.map { "\($0.title) \(groups[$0.rawValue]! ? "on" : "off")" }
            + EditFeature.allCases.filter { changes[$0] != nil }.map(\.title)
        return ApplyOffer(from: UUID(), changes: changes, groups: groups, titles: titles, lightShift: shift)
    }

    private static func merged(_ base: EditRecipe, _ offer: ApplyOffer) -> EditRecipe {
        var recipe = base
        for (feature, setting) in offer.changes { recipe[feature] = setting }
        for (group, on) in offer.groups { recipe.groupEnabled[group] = on }
        return recipe
    }

    /// Re-edits every other photo with the changes, one at a time (memory stays low). Each photo
    /// gets its own analysis and safety checks: only the chosen person's face and body are changed,
    /// a shape that would bend the background is held back there, exactly as in the first pass.
    private func applyToAll(_ offer: ApplyOffer, only targets: Set<UUID>? = nil) async {
        applyingAll = true
        progress = 0
        let newRecipe = Self.merged(batchRecipe ?? recipe, offer)
        var totalShift = batchShift
        for (feature, shift) in offer.lightShift { totalShift[feature, default: 0] += shift }
        if targets == nil {
            // For the whole batch: later fine-tuning starts from this too.
            batchRecipe = newRecipe
            batchShift = totalShift
        }
        for (index, photo) in photos.enumerated() where photo.id != offer.from && (targets?.contains(photo.id) ?? true) {
            if cancelled { break }
            if let session = photo.session {
                // Fine-tuned before: the changes on top of that photo's own edits (its brushes stay).
                var own = session.recipe
                for (feature, setting) in offer.changes { own[feature] = setting }
                for (group, on) in offer.groups { own.groupEnabled[group] = on }
                for (feature, shift) in offer.lightShift {
                    own[feature] = FeatureSetting(enabled: true, amount: min(1, max(-1, own[feature].amount + shift)), option: own[feature].option)
                }
                session.isQuiet = true
                session.recipe = own
                let image = await session.renderQuietly()
                if let image {
                    let folder = folder, origin = photo.origin, crop = session.crop.isCropped ? session.crop.rect : nil
                    if let old = photo.edited { try? FileManager.default.removeItem(at: old) }
                    let url = await Task.detached(priority: .userInitiated) {
                        PhotoExport.write(image, origin: origin, crop: crop, to: folder, name: String(format: "MyTune-%02d-tuned", index + 1))
                    }.value
                    if let url { photo.edited = url; photo.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 360) }
                }
            } else if let original = photo.original, let image = UIImage(contentsOfFile: original.path) {
                let folder = folder, origin = photo.origin, focus = centres(for: photo), shift = totalShift
                let url = await Task.detached(priority: .userInitiated) { () -> URL? in
                    autoreleasepool {
                        guard let cg = image.cgImage else { return nil }
                        let result = AutoEditor.edit(cg, recipe: newRecipe, focusCentres: focus, lightShift: shift)
                        guard let out = PhotoEditor.context.createCGImage(result.image, from: result.image.extent, format: .RGBA8,
                                                                          colorSpace: CGColorSpace(name: CGColorSpace.displayP3)) else { return nil }
                        return PhotoExport.write(out, origin: origin, to: folder, name: String(format: "MyTune-%02d-all", index + 1))
                    }
                }.value
                if let url {
                    if let old = photo.edited, old != url { try? FileManager.default.removeItem(at: old) }
                    photo.applied = (newRecipe, totalShift)
                    photo.edited = url
                    photo.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 360)
                }
            }
            progress += 1
            version += 1
        }
        applyingAll = false
        withAnimation { self.offer = nil; applyTargets = nil }
        Haptics.done()
    }

    // MARK: Work

    /// Reads every photo once: keeps a copy (with its date, place and HDR), finds the faces,
    /// groups the same person together and picks out the user.
    private func scan() async {
        guard photos.isEmpty else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var all: [FaceMatch.Face] = []
        var extras: [(photo: Photo, centre: CGPoint, faceCentre: CGPoint, size: CGFloat, crop: UIImage?)] = []
        for index in 0..<max(items.count, demoPhotos.count, sharedFiles.count) {
            if cancelled { return }
            let photo = Photo()
            let loaded = index < items.count ? try? await items[index].loadTransferable(type: Data.self)
                : index < sharedFiles.count ? try? Data(contentsOf: sharedFiles[index])
                : demoPhotos[index].jpegData(compressionQuality: 0.9)
            if let data = loaded, let image = UIImage(data: data) {
                photo.origin = PhotoOrigin(data: data)
                let upright = image.resized(maxSide: 4096)
                let url = folder.appendingPathComponent(String(format: "original-%02d.jpg", index + 1))
                if let jpeg = upright.jpegData(compressionQuality: 0.95), (try? jpeg.write(to: url)) != nil { photo.original = url }
                photo.originalThumbnail = upright.resized(maxSide: 360)
                let preview = upright.resized(maxSide: 1600)
                let (found, peopleCount) = await Task.detached(priority: .userInitiated) { () -> ([(FaceSignature, CGPoint, CGPoint, CGFloat, UIImage?)], Int) in
                    guard let cg = preview.cgImage else { return ([], 0) }
                    let analysis = PhotoAnalysis.analyze(cg)
                    let count = max(analysis.people.count, analysis.personBitmap == nil ? 0 : 1)
                    return (analysis.faces.compactMap { face in
                        let person = analysis.personIndex(of: face)
                        let mask = person.map { analysis.people[$0].mask } ?? analysis.personBitmap
                        guard let signature = FacePrints.signature(of: face, in: cg, mask: mask) else { return nil }
                        let centre = person.flatMap { analysis.normalizedCentre(of: $0) }
                            ?? CGPoint(x: face.bounds.midX / analysis.size.width, y: face.bounds.midY / analysis.size.height)
                        let faceCentre = CGPoint(x: face.bounds.midX / analysis.size.width, y: 1 - face.bounds.midY / analysis.size.height)
                        return (signature, centre, faceCentre, face.bounds.width / analysis.size.width, Self.faceCrop(face.bounds, in: cg))
                    }, count)
                }.value
                photo.peopleCount = peopleCount
                for (signature, centre, faceCentre, size, crop) in found {
                    all.append(FaceMatch.Face(photo: index, signature: signature))
                    extras.append((photo, centre, faceCentre, size, crop))
                }
            }
            photos.append(photo)
            progress = index + 1
        }
        // Group the same people, then find the user among them.
        let groups = FaceMatch.cluster(all)
        let meVotes = FaceMatch.me(all, mine: store.myFaces, notMine: store.notMyFaces)
        let found = FaceMatch.meGroups(all, groups: groups, me: meVotes, photoCount: photos.count)
        // All groups that are the user become one person (the user can look different on different days).
        let meGroups = found.sure.isEmpty ? found.maybe : found.sure
        let meGroup = meGroups.min()
        func personID(_ group: Int) -> Int { meGroups.contains(group) ? meGroup! : group }
        var clusters: [Int: Person] = [:]
        var bestSize: [Int: CGFloat] = [:]
        for (k, face) in all.enumerated() {
            let id = personID(groups[k])
            let extra = extras[k]
            extra.photo.faces.append(FoundFace(person: id, centre: extra.centre, faceCentre: extra.faceCentre,
                                               faceSize: extra.size, signature: face.signature))
            if clusters[id] == nil {
                clusters[id] = Person(id: id, face: extra.crop ?? UIImage(), photoCount: 0, isMe: meGroups.contains(groups[k]),
                                      isSure: !found.sure.isEmpty && meGroups.contains(groups[k]))
            }
            if let crop = extra.crop, extra.size > (bestSize[id] ?? 0) { clusters[id]!.face = crop; bestSize[id] = extra.size }
        }
        for photo in photos {
            for id in Set(photo.faces.map(\.person)) { clusters[id]?.photoCount += 1 }
        }
        // The user first (with their name), then by how often someone appears.
        people = clusters.values.sorted { ($0.isMe ? 1 : 0, $0.photoCount, -$0.id) > ($1.isMe ? 1 : 0, $1.photoCount, -$1.id) }
        if let me = people.first(where: \.isMe), me.isSure {
            chosen = [me.id]
            meID = me.id
            Haptics.recognized()
            // Keep learning: the clearest new faces of the user.
            for face in faces(of: me.id).sorted(by: { $0.faceSize > $1.faceSize }).prefix(2) { store.addMyFace(face.signature.archived()) }
        }
        Diag.log("Batch: \(photos.count) photos, \(all.count) faces, \(people.count) people, me \(found.sure.isEmpty ? (found.maybe.isEmpty ? "not found" : "maybe") : "sure")")
        progress = 0
        if people.count <= 1 && (people.first?.isSure ?? true) {
            // Nobody to choose between: go straight on.
            if let only = people.first { chosen = [only.id] }
            await editAll()
        } else {
            phase = .choosing
        }
    }

    /// The chosen people's places in a photo. When none of them was recognised: a photo with just one
    /// person edits that person (it is the user, turned away or in shade); with several people the
    /// main one is edited as a marked guess the user can correct with a tap (nil = main person).
    private func centres(for photo: Photo) -> [CGPoint]? {
        let found = photo.faces.filter { chosen.contains($0.person) }.map(\.centre)
        photo.guessed = false
        if !found.isEmpty || chosen.isEmpty { return found }
        if photo.peopleCount > 1 { photo.guessed = true }
        return photo.peopleCount == 0 ? [] : nil
    }

    /// One photo after another, so memory stays low even for many photos. Goes on when the user
    /// leaves the app (iOS 26 and later); a photo cut off by leaving or coming back is done again.
    private func editAll() async {
        phase = .editing
        progress = 0
        let background = BatchBackground()
        background.begin(total: photos.count)
        var allDone = true
        for (index, photo) in photos.enumerated() {
            if cancelled { background.end(success: false); return }
            if let original = photo.original {
                let recipe = recipe, folder = folder, origin = photo.origin
                let focus = centres(for: photo)
                var url: URL?
                let started = Date()
                for attempt in 0..<4 {
                    let epoch = background.epoch
                    // Keeps going in the background; only a photo that failed three times waits for the app.
                    if attempt == 3 { await background.waitForForeground() }
                    url = await Task.detached(priority: .userInitiated) { () -> URL? in
                        autoreleasepool {
                            guard let image = UIImage(contentsOfFile: original.path), let cg = image.cgImage else { return nil }
                            let result = AutoEditor.edit(cg, recipe: recipe, focusCentres: focus)
                            guard let out = PhotoEditor.context.createCGImage(result.image, from: result.image.extent, format: .RGBA8,
                                                                              colorSpace: CGColorSpace(name: CGColorSpace.displayP3)),
                                  Self.looksLikePhoto(out, original: cg) else { return nil }
                            return PhotoExport.write(out, origin: origin, to: folder, name: String(format: "MyTune-%02d", index + 1))
                        }
                    }.value
                    if url != nil && epoch == background.epoch { break }
                    // Rendered while the app went away or came back (or the render failed): once more.
                    if let url { try? FileManager.default.removeItem(at: url) }
                    url = nil
                    Diag.log("Batch: photo \(index + 1) redone (attempt \(attempt + 2))")
                }
                Diag.log(String(format: "Batch: photo %d %@ in %.1f s%@", index + 1, url == nil ? "failed" : "done",
                                -started.timeIntervalSinceNow, background.isInBackground ? " (in the background)" : ""))
                if let url {
                    photo.edited = url
                    photo.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 360)
                } else {
                    allDone = false
                }
            }
            progress = index + 1
            background.progress(done: index + 1)
        }
        background.end(success: allDone)
        phase = .done
        Haptics.done()
    }

    /// A safety check for a render cut off by iOS: the result must still look like the photo
    /// (not black, empty or a different picture). Compares 16 × 16 averages.
    nonisolated private static func looksLikePhoto(_ edited: CGImage, original: CGImage) -> Bool {
        func tiny(_ image: CGImage) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
            guard let ctx = CGContext(data: &pixels, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return pixels
        }
        guard let a = tiny(edited), let b = tiny(original) else { return false }
        var sum = 0
        for i in 0..<(16 * 16) { for c in 0..<3 { sum += abs(Int(a[i * 4 + c]) - Int(b[i * 4 + c])) } }
        return Double(sum) / Double(16 * 16 * 3) < 40
    }

    private func openFineTune(_ photo: Photo) {
        if photo.session == nil, let original = photo.original, let image = UIImage(contentsOfFile: original.path) {
            // The batch's recipe as it is now: with every change "apply to all" carried over, so the
            // photo opens the way its tile shows it (it used to open with the first recipe).
            photo.session = EditSession(image: image, recipe: photo.applied?.recipe ?? recipe, focusCentres: centres(for: photo),
                                        lightShift: photo.applied?.shift ?? [:])
            photo.session?.origin = photo.origin
            photo.session?.habits = store.habits
        }
        photo.session?.isQuiet = false
        if photo.session != nil { fineTuning = photo }
    }

    /// After fine-tuning: the new version replaces the batch result.
    private func finishFineTune(_ photo: Photo, image: CGImage?) async {
        if let image, let index = photos.firstIndex(where: { $0.id == photo.id }) {
            let folder = folder, origin = photo.origin, crop = photo.session.flatMap { $0.crop.isCropped ? $0.crop.rect : nil }
            if let old = photo.edited { try? FileManager.default.removeItem(at: old) }
            let url = await Task.detached(priority: .userInitiated) {
                PhotoExport.write(image, origin: origin, crop: crop, to: folder, name: String(format: "MyTune-%02d-tuned", index + 1))
            }.value
            if let url {
                photo.edited = url
                photo.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 360)
                version += 1   // redraw the grid
            }
            if photos.count > 1, let session = photo.session, var found = Self.manualChanges(session.recipe, from: session.autoRecipe ?? batchRecipe ?? recipe) {
                found.from = photo.id
                withAnimation { offer = found }
            }
        }
        photo.session?.isQuiet = true
        fineTuning = nil
    }

    nonisolated private static func faceCrop(_ bounds: CGRect, in image: CGImage) -> UIImage? {
        let side = max(bounds.width, bounds.height) * 1.5
        // Core Image rows start at the bottom; CGImage cropping starts at the top.
        let rect = CGRect(x: bounds.midX - side / 2, y: CGFloat(image.height) - bounds.midY - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
        guard let part = image.cropping(to: rect) else { return nil }
        return UIImage(cgImage: part).resized(maxSide: 200)
    }

    private func saveAll() {
        isSaving = true
        let files = files
        Task {
            let result = await PhotoExport.saveToPhotos(files)
            message = PhotoExport.message(for: result)
            if case .saved = result { Haptics.success() }
            isSaving = false
        }
    }
}

/// One photo of a batch in the full editor. "Done" puts the fine-tuned version back into the
/// batch, and (when the user changed MyTune's edits) asks whether to remember the change.
struct BatchFineTuneView: View {
    @EnvironmentObject private var store: ProfileStore
    @ObservedObject var session: EditSession
    let finish: (CGImage?) async -> Void
    @State private var isRendering = false
    @State private var askToRemember = false
    @State private var confirmLeave = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        EditorView(session: session)
            .navigationTitle("Fine-tune")
            .navigationBarTitleDisplayMode(.inline)
            // No swipe-back: a stray swipe must never throw the fine-tuning away.
            .navigationBarBackButtonHidden(true)
            .alert("Discard this fine-tuning?", isPresented: $confirmLeave) {
                Button("Keep editing", role: .cancel) {}
                Button("Discard changes", role: .destructive) { dismiss() }
            } message: {
                Text("The photo stays in your batch as it was before.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { if session.canUndo { confirmLeave = true } else { dismiss() } } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .disabled(isRendering)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isRendering ? "Saving…" : "Done") {
                        if store.profile != nil && !session.changesFromMyTune.isEmpty { askToRemember = true } else { done() }
                    }
                    .disabled(isRendering || session.isAnalyzing)
                }
            }
            .alert("Remember this for your next photos?", isPresented: $askToRemember) {
                Button("Just this photo", role: .cancel) { session.markLearned(); done() }
                Button("Remember") {
                    if let profile = store.profile { store.profile = session.learnedProfile(from: profile) }
                    if let record = session.takeHabitRecord() { store.record(record) }
                    session.markLearned()
                    done()
                }
                .keyboardShortcut(.defaultAction)
            } message: {
                Text("You changed " + session.changesFromMyTune.prefix(4).map(\.feature.title).joined(separator: ", ") + ". MyTune can use this from now on.")
            }
    }

    private func done() {
        isRendering = true
        Task {
            let image = await session.renderFullSizeImage()
            await finish(image)
            isRendering = false
        }
    }
}

/// The iPhone share sheet (Instagram, WhatsApp, AirDrop, …).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
