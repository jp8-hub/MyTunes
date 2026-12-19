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
    let recipe: EditRecipe
    @EnvironmentObject private var store: ProfileStore

    /// One photo of the batch.
    final class Photo: Identifiable {
        let id = UUID()
        var original: URL?
        var edited: URL?
        var thumbnail: UIImage?
        var originalThumbnail: UIImage?
        /// The faces found in it: which person (cluster) and where (0...1, bottom-left).
        var faces: [(cluster: Int, centre: CGPoint)] = []
        /// The fine-tuned edits, once the user opened it in the editor.
        var session: EditSession?
    }

    /// One person, seen in one or more photos.
    struct Person: Identifiable {
        let id: Int
        var face: UIImage
        var prints: [VNFeaturePrintObservation]
        var photoCount: Int
        var isMe: Bool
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
    /// Bumped when a photo object changes, so the grid redraws.
    @State private var version = 0
    @State private var folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTune-batch-\(UUID().uuidString)")

    private var files: [URL] { photos.compactMap(\.edited) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch phase {
                case .scanning:
                    progressHeader("Looking at photo \(min(progress + 1, items.count)) of \(items.count)…")
                case .choosing:
                    choosePeople
                case .editing:
                    progressHeader("Editing photo \(min(progress + 1, photos.count)) of \(photos.count)…")
                    grid
                case .done:
                    results
                }
            }
            .padding()
        }
        .background(Theme.paper)
        .navigationTitle("Several photos")
        .navigationBarTitleDisplayMode(.inline)
        .task { await scan() }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { shareFiles != nil }, set: { if !$0 { shareFiles = nil } })) {
            ShareSheet(items: shareFiles ?? [])
        }
        .navigationDestination(item: Binding(get: { fineTuning.map(PhotoRef.init) }, set: { if $0 == nil { fineTuning = nil } })) { ref in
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

    private func progressHeader(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.headline)
            ProgressView(value: Double(progress), total: Double(max(phase == .scanning ? items.count : photos.count, 1)))
                .tint(Theme.blush)
        }
    }

    // MARK: Choose people

    private var choosePeople: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Who should MyTune edit?").font(.title3.bold())
            Text(people.contains(where: \.isMe)
                 ? "You're already picked. Tap a friend to edit them too, in every photo they're in."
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
                            Text(person.isMe ? "You" : "In \(person.photoCount) photo\(person.photoCount == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(on ? .primary : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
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

    // MARK: Results

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 6)], spacing: 6) {
            ForEach(photos) { photo in
                let _ = version
                let shown = comparing == photo.id ? photo.originalThumbnail : photo.thumbnail
                Color.secondary.opacity(0.15)
                    .frame(height: 130)
                    .overlay {
                        if let shown {
                            Image(uiImage: shown).resizable().scaledToFill()
                        } else if phase == .done {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if comparing == photo.id {
                            Text("Original").font(.caption2.bold()).padding(4)
                                .background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white).padding(4)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    // Hold to see the original, like everywhere else in MyTune; tap to fine-tune.
                    .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 30) {
                    } onPressingChanged: { pressing in
                        guard phase == .done else { return }
                        comparing = pressing ? photo.id : (comparing == photo.id ? nil : comparing)
                    }
                    .simultaneousGesture(TapGesture().onEnded {
                        guard phase == .done, photo.original != nil, comparing == nil else { return }
                        openFineTune(photo)
                    })
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("\(files.count) photo\(files.count == 1 ? "" : "s") edited with MyTune", systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(Theme.blush)
            Text("Hold a photo to see the original. Tap it to fine-tune.").font(.footnote).foregroundStyle(.secondary)
            grid
            if photos.contains(where: { $0.edited == nil }) {
                Text("Some photos couldn't be opened and were skipped.").font(.footnote).foregroundStyle(.secondary)
            }
            if !files.isEmpty {
                Button { saveAll() } label: {
                    Label(isSaving ? "Saving…" : "Save all to Photos", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(Theme.blush).controlSize(.large).disabled(isSaving)
                Button { shareFiles = files } label: {
                    Label("Share all", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
        }
    }

    // MARK: Work

    /// Reads every photo once: keeps a copy, finds the faces and groups the same person together.
    private func scan() async {
        guard photos.isEmpty else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mine = store.myFacePrints.compactMap(FacePrints.unarchive)
        var clusters: [Person] = []
        var faceSizes: [Int: CGFloat] = [:]
        for (index, item) in items.enumerated() {
            let photo = Photo()
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                let upright = image.resized(maxSide: 4096)
                let url = folder.appendingPathComponent(String(format: "original-%02d.jpg", index + 1))
                if let jpeg = upright.jpegData(compressionQuality: 0.95), (try? jpeg.write(to: url)) != nil { photo.original = url }
                photo.originalThumbnail = upright.resized(maxSide: 360)
                let preview = upright.resized(maxSide: 1600)
                let found = await Task.detached(priority: .userInitiated) { () -> [(VNFeaturePrintObservation, CGPoint, UIImage?, CGFloat)] in
                    guard let cg = preview.cgImage else { return [] }
                    let analysis = PhotoAnalysis.analyze(cg)
                    return analysis.faces.compactMap { face in
                        guard let print = FacePrints.print(of: face, in: cg) else { return nil }
                        let centre: CGPoint
                        if let person = analysis.personIndex(of: face), let c = analysis.normalizedCentre(of: person) {
                            centre = c
                        } else {
                            centre = CGPoint(x: face.bounds.midX / analysis.size.width, y: face.bounds.midY / analysis.size.height)
                        }
                        return (print, centre, Self.faceCrop(face.bounds, in: cg), face.bounds.width)
                    }
                }.value
                for (print, centre, crop, width) in found {
                    // The closest known person, if close enough; otherwise someone new.
                    let best = clusters.indices.map { i in (i, clusters[i].prints.map { FacePrints.distance(print, $0) }.min() ?? .infinity) }
                        .min { $0.1 < $1.1 }
                    var id: Int
                    if let best, best.1 < FacePrints.sameThreshold {
                        id = best.0
                        clusters[id].prints.append(print)
                        if !photo.faces.contains(where: { $0.cluster == id }) { clusters[id].photoCount += 1 }
                        if let crop, width > (faceSizes[id] ?? 0) { clusters[id].face = crop; faceSizes[id] = width }
                    } else {
                        id = clusters.count
                        clusters.append(Person(id: id, face: crop ?? UIImage(), prints: [print], photoCount: 1, isMe: false))
                        faceSizes[id] = width
                    }
                    photo.faces.append((id, centre))
                }
            }
            photos.append(photo)
            progress = index + 1
        }
        // Which person is the user: the one whose faces are nearest the user's saved prints.
        if !mine.isEmpty {
            for i in clusters.indices {
                let d = clusters[i].prints.flatMap { p in mine.map { FacePrints.distance(p, $0) } }.min() ?? .infinity
                clusters[i].isMe = d < FacePrints.sameThreshold + 0.03
            }
        }
        // Not known yet: the person in the most photos is most likely the user.
        if !clusters.contains(where: \.isMe), let likely = clusters.max(by: { $0.photoCount < $1.photoCount }), clusters.count > 0,
           likely.photoCount * 2 > photos.count || clusters.count == 1 {
            clusters[likely.id].isMe = true
        }
        // "You" first, then by how often someone appears.
        people = clusters.sorted { ($0.isMe ? 1 : 0, $0.photoCount) > ($1.isMe ? 1 : 0, $1.photoCount) }
        chosen = Set(clusters.filter(\.isMe).map(\.id))
        progress = 0
        if people.count <= 1 {
            // Nobody to choose between: go straight on.
            await editAll()
        } else {
            phase = .choosing
        }
    }

    /// The chosen people's places in a photo; empty when none of them is in it.
    private func centres(for photo: Photo) -> [CGPoint] {
        photo.faces.filter { chosen.contains($0.cluster) }.map(\.centre)
    }

    /// One photo after another, so memory stays low even for many photos.
    private func editAll() async {
        phase = .editing
        progress = 0
        for (index, photo) in photos.enumerated() {
            if let original = photo.original, let image = UIImage(contentsOfFile: original.path) {
                let url = folder.appendingPathComponent(String(format: "MyTune-%02d.jpg", index + 1))
                let recipe = recipe
                let focus = centres(for: photo)
                let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                    guard let cg = image.cgImage else { return false }
                    let result = AutoEditor.edit(cg, recipe: recipe, focusCentres: focus)
                    return AutoEditor.writeJPEG(result.image, to: url)
                }.value
                if ok {
                    photo.edited = url
                    photo.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 360)
                }
            }
            progress = index + 1
        }
        phase = .done
    }

    private func openFineTune(_ photo: Photo) {
        if photo.session == nil, let original = photo.original, let image = UIImage(contentsOfFile: original.path) {
            photo.session = EditSession(image: image, recipe: recipe, focusCentres: centres(for: photo))
        }
        if photo.session != nil { fineTuning = photo }
    }

    /// After fine-tuning: the new version replaces the batch result.
    private func finishFineTune(_ photo: Photo, image: UIImage?) async {
        if let image, let url = photo.edited ?? photo.original.map({ folder.appendingPathComponent("MyTune-\($0.lastPathComponent)") }),
           let data = image.jpegData(compressionQuality: 0.92), (try? data.write(to: url)) != nil {
            photo.edited = url
            photo.thumbnail = image.resized(maxSide: 360)
            version += 1   // redraw the grid
        }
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
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                message = "MyTune needs permission to add photos. You can allow it in Settings."
                isSaving = false
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for file in files {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
                    }
                }
                message = "Saved \(files.count) photo\(files.count == 1 ? "" : "s") to your Photos."
            } catch {
                message = "Sorry, the photos couldn't be saved."
            }
            isSaving = false
        }
    }
}

/// One photo of a batch in the full editor. "Done" puts the fine-tuned version back into the batch.
struct BatchFineTuneView: View {
    @ObservedObject var session: EditSession
    let finish: (UIImage?) async -> Void
    @State private var isRendering = false

    var body: some View {
        EditorView(session: session)
            .navigationTitle("Fine-tune")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(isRendering)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(isRendering ? "Saving…" : "Done") {
                        isRendering = true
                        Task {
                            let image = await session.renderFullSize()
                            await finish(image)
                            isRendering = false
                        }
                    }
                    .disabled(isRendering || session.isAnalyzing)
                }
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
