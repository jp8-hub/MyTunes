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
    /// Date, place, camera details and HDR of the picked file, for the saved copy.
    var origin: PhotoOrigin?
    private let previewSource: CIImage
    private var analysis: PhotoAnalysis?
    /// The analysis with everyone in it; `analysis` is the same, focused on the chosen person.
    private var fullAnalysis: PhotoAnalysis?

    /// Faces of everyone in the photo, cut from the preview, for the person picker (left to right).
    @Published private(set) var peopleThumbnails: [UIImage] = []
    /// Which person the face and body edits are for (index into `peopleThumbnails`).
    @Published private(set) var selectedPerson: Int?

    func selectPerson(_ index: Int) {
        guard let fullAnalysis, fullAnalysis.people.indices.contains(index), index != selectedPerson || focusCentres != nil else { return }
        selectedPerson = index
        focusCentres = nil
        let focused = fullAnalysis.focused(on: index)
        analysis = focused
        draft = nil
        makeCleanPlate()
        scheduleErase()
        autosaveNow()
        // Which tools fit this person takes a moment: never on the main thread, and a later pick wins.
        personGeneration += 1
        let wanted = personGeneration
        Task {
            let features = await Task.detached(priority: .userInitiated) { focused.availableFeatures() }.value
            if wanted == self.personGeneration { self.available = features }
        }
    }
    private var personGeneration = 0

    private func makeThumbnails(_ analysis: PhotoAnalysis) -> [UIImage] {
        guard analysis.people.count > 1 else { return [] }
        return analysis.people.map { person in
            // The upper part of the person (usually the face), as a square.
            let box = person.box
            let side = max(min(box.width, box.height * 0.45), 8)
            let rect = CGRect(x: box.midX - side / 2, y: box.maxY - side, width: side, height: side)
                .intersection(previewSource.extent)
            guard let cg = PhotoEditor.context.createCGImage(previewSource, from: rect) else { return UIImage() }
            return UIImage(cgImage: cg)
        }
    }
    /// The preview with people and brushed areas erased. Erasing is slow, so it is
    /// only redone when the erase choices change, not on every slider move.
    private var erasedSource: CIImage?
    /// The photo with the edited person removed (see PersonLayer): what a slimmer body uncovers.
    private var cleanPlate: CIImage?
    private var plateGeneration = 0

    /// The clean plate is being worked out right now (only one at a time: it is heavy).
    private var plateRunning = false

    /// Works out the clean plate for the person being edited, once, in the background.
    /// Quick changes of person only start one job: the latest choice, after a short pause.
    private func makeCleanPlate() {
        guard analysis != nil else { return }
        plateGeneration += 1
        cleanPlate = nil
        guard !plateRunning else { return }   // the running job starts the latest one when it ends
        plateRunning = true
        Task {
            var first = true
            while true {
                let wanted = self.plateGeneration
                // The first plate starts right away; after that, wait for quick person changes to settle.
                if !first { try? await Task.sleep(nanoseconds: 350_000_000) }
                first = false
                guard wanted == self.plateGeneration, let analysis = self.analysis else { continue }
                let source = self.previewSource
                let plate = await Task.detached(priority: .utility) {
                    autoreleasepool { PersonLayer.cleanPlate(source, analysis: analysis) }
                }.value
                guard wanted == self.plateGeneration else { continue }
                self.cleanPlate = plate
                Diag.log("Clean plate ready: \(plate != nil)")
                self.scheduleRender()
                break
            }
            self.plateRunning = false
        }
    }

    @Published var recipe: EditRecipe {
        didSet {
            if recipe.isActive(.removePeople) != oldValue.isActive(.removePeople) { scheduleErase() } else { scheduleRender() }
            recordChange()
            logShapeChange(from: oldValue)
        }
    }

    /// Numbers only, for reading on the Mac later: which body slider moved, to what, which way the
    /// person faces and how far the picture really moves (in pixels of the 1600 px preview).
    private var shapeLogTask: Task<Void, Never>?
    private func logShapeChange(from old: EditRecipe) {
        let changed = EditFeature.allCases.filter { $0.isShape && recipe[$0] != old[$0] }
        guard !changed.isEmpty, let analysis else { return }
        let recipe = self.recipe
        shapeLogTask?.cancel()
        shapeLogTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            for feature in changed {
                var single = EditRecipe()
                single[feature] = recipe[feature]
                let plan = Reshaper.plan(for: analysis, recipe: single)
                let shifts = plan.ops.compactMap { op -> CGFloat? in if case .push(_, let s) = op.kind { return abs(s) }; return nil }
                let face = analysis.mainBody.map { Int(Reshaper.facing($0, mask: analysis.personBitmap)) } ?? 9
                Diag.log(String(format: "Slider %@ %.0f: offered %@, view %d, moves %d, biggest %.0f px, average %.1f px",
                                       feature.rawValue, recipe[feature].amount * 100, analysis.availableFeatures().contains(feature) ? "yes" : "no",
                                       face, plan.ops.count, shifts.max() ?? 0, shifts.isEmpty ? 0 : shifts.reduce(0, +) / CGFloat(shifts.count)))
            }
        }
    }
    /// Areas the user painted over with the erase brush.
    @Published private(set) var strokes: [BrushStroke] = [] { didSet { recordChange() } }
    /// Areas painted with the smoothing brush (eraser strokes take smoothing away again).
    @Published private(set) var smoothStrokes: [BrushStroke] = [] { didSet { recordChange(); scheduleRender() } }
    /// Finger liquify pushes, in order (on the person only).
    @Published private(set) var pushes: [LiquifyPush] = [] { didSet { recordChange(); scheduleRender() } }
    /// The part of the photo to keep, or nil for the whole photo.
    @Published var crop: CropSettings = CropSettings() { didSet { recordChange() } }
    /// The recipe the photo started with, after MyTune was applied. Used to spot what the user changed.
    @Published private(set) var autoRecipe: EditRecipe?
    /// How strongly MyTune's own edits are applied: 1 = as learned, 0 = none of them.
    @Published private(set) var tuneStrength: Double = 1

    /// Turns all of MyTune's edits up or down together. Sliders the user moved by hand keep their value.
    func setTuneStrength(_ strength: Double) {
        guard let auto = autoRecipe else { return }
        let k = min(max(strength, 0), 1)
        var r = recipe
        for f in EditFeature.allCases where !f.isSwitchOnly && auto.isActive(f) {
            let now = auto[f].amount * tuneStrength
            guard abs(r[f].amount - now) < 0.006 else { continue }
            r[f].amount = auto[f].amount * k
        }
        tuneStrength = k
        if r != recipe { recipe = r }
    }

    /// A short note on what MyTune did to this photo, such as "dark photo, so +65 brightness".
    @Published private(set) var appliedNote: String?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    /// Everything the user can undo: edits, brush strokes and crop.
    private struct Snapshot: Equatable {
        var recipe: EditRecipe
        var strokes: [BrushStroke]
        var smoothStrokes: [BrushStroke]
        var pushes: [LiquifyPush] = []
        var crop: CropSettings
    }
    private var history: [Snapshot] = []
    private var historyIndex = 0
    private var isRestoring = false
    private var recordTask: Task<Void, Never>?
    @Published private(set) var preview: UIImage?
    /// The current edit at (nearly) full resolution, made once the edits rest: the editor shows it
    /// instead of the 1600 px preview, so zooming in and comparing with the original show the real,
    /// sharp result (the preview alone looked softer than the original, though the saved photo isn't).
    @Published private(set) var detail: UIImage?
    private var detailTask: Task<Void, Never>?
    @Published private(set) var isAnalyzing = true
    @Published private(set) var isRendering = false
    @Published private(set) var isErasing = false
    /// What the app is doing right now, for the "working" badge (nil = nothing to wait for).
    var busyLabel: String? {
        if isAnalyzing { return "Looking at your photo…" }
        if isErasing { return "Erasing…" }
        if isRendering { return workLabel }
        return nil
    }
    @Published private var workLabel = "Applying…"
    /// A brush or erase result the user is waiting for: a tap when it shows.
    private var tapWhenDone = false
    /// The edits this photo can use (for example no face edits when there is no face).
    @Published private(set) var available: Set<EditFeature> = []

    private var renderTask: Task<Void, Never>?
    private var eraseTask: Task<Void, Never>?

    /// - Parameter isAutoEdit: true when the recipe is the user's MyTune, applied to a new photo.
    /// Several chosen people (centres as fractions of the photo, bottom-left), from editing several photos.
    private var focusCentres: [CGPoint]?

    /// Set for the one photo edited from the home screen: its edits are kept on disk as the user works.
    private var autosaves = false
    private let isAutoEdit: Bool

    init(image: UIImage, recipe: EditRecipe, isAutoEdit: Bool = false, focusCentres: [CGPoint]? = nil,
         restoring: Autosave.State? = nil, lightShift: [EditFeature: Double] = [:]) {
        self.focusCentres = restoring?.focusCentres ?? focusCentres
        let focusCentres = self.focusCentres
        self.isAutoEdit = isAutoEdit
        original = image
        self.recipe = restoring?.recipe ?? recipe
        if let restoring {
            strokes = restoring.strokes
            smoothStrokes = restoring.smoothStrokes
            pushes = restoring.pushes ?? []
            crop = restoring.crop
        }
        previewSource = CIImage(image: image.resized(maxSide: 1600)) ?? CIImage()
        preview = image
        let source = previewSource
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (PhotoAnalysis, Set<EditFeature>)? in
                guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
                let analysis = PhotoAnalysis.analyze(cg)
                return (analysis, analysis.availableFeatures())
            }.value
            self.fullAnalysis = result?.0
            if let a = result?.0 {
                Diag.log("Photo \(Int(a.size.width))x\(Int(a.size.height)): faces \(a.faces.count) (landmarks \(a.faces.filter { !$0.nose.isEmpty }.count)), bodies \(a.bodies.count) (main joints \(a.mainBody?.joints.count ?? 0)), person mask \(a.personBitmap != nil), people \(a.people.count), features \(result?.1.count ?? 0)")
            } else {
                Diag.log("Photo analysis failed: no CGImage from the preview")
            }
            if let full = result?.0, let centres = focusCentres, centres.isEmpty {
                // Several-photo editing, and none of the chosen people is in this photo.
                self.analysis = full.focused(onPeople: [])
                self.available = self.analysis?.availableFeatures() ?? []
            } else if let full = result?.0, let centres = focusCentres, full.people.count > 1 {
                let chosen = Array(Set(centres.compactMap { full.personIndex(nearest: $0) })).sorted()
                self.selectedPerson = chosen.first
                self.analysis = full.focused(onPeople: chosen)
                self.available = self.analysis?.availableFeatures() ?? []
                self.peopleThumbnails = self.makeThumbnails(full)
            } else if let full = result?.0, full.people.count > 1, let main = full.mainIndex {
                let person = restoring?.selectedPerson.flatMap { full.people.indices.contains($0) ? $0 : nil } ?? main
                self.selectedPerson = person
                self.analysis = full.focused(on: person)
                self.available = self.analysis?.availableFeatures() ?? []
                self.peopleThumbnails = self.makeThumbnails(full)
            } else {
                self.analysis = result?.0
                self.available = result?.1 ?? []
            }
            // Bring this photo to the learned look: a dark photo gets more brightness than a bright one.
            if restoring == nil, let target = self.recipe.lookTarget, self.recipe.isTuneOn(.background) {
                let start = self.recipe
                let matched = await Task.detached(priority: .userInitiated) {
                    LookMatcher.match(source, recipe: start, target: target)
                }.value
                if self.recipe == start {
                    self.isRestoring = true
                    self.recipe = matched
                    self.isRestoring = false
                }
            }
            // A light change copied from another photo of a batch: added to this photo's own light,
            // exactly as the batch's "apply to all" rendered it.
            if restoring == nil, !lightShift.isEmpty {
                var shifted = self.recipe
                for (feature, shift) in lightShift {
                    shifted[feature] = FeatureSetting(enabled: true, amount: min(1, max(-1, shifted[feature].amount + shift)), option: shifted[feature].option)
                }
                self.isRestoring = true
                self.recipe = shifted
                self.isRestoring = false
            }
            if let restoring {
                self.autoRecipe = restoring.autoRecipe
            } else if isAutoEdit {
                self.autoRecipe = self.recipe
                self.appliedNote = MyTuneSummary.appliedNote(learned: recipe, applied: self.recipe, available: self.available)
            }
            // Undo history starts here, after MyTune was applied.
            self.history = [self.snapshot]
            self.historyIndex = 0
            self.updateUndoState()
            self.isAnalyzing = false
            self.makeCleanPlate()
            self.scheduleErase()
            self.autosaveNow()
        }
        resignObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.commitHistory(); self?.autosaveNow() }
        }
    }

    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    deinit { if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) } }

    // MARK: Autosave

    /// Keeps this photo and its edits on disk from now on (see `Autosave`).
    func startAutosave() {
        guard !autosaves else { return }
        autosaves = true
        Autosave.begin(original: original, state: autosaveState)
    }

    /// The photo was saved or closed on purpose.
    func stopAutosave() {
        guard autosaves else { return }
        autosaves = false
        Autosave.clear()
    }

    /// This photo's place in "Recently edited" (kept when it is opened again from there).
    var recentID = UUID()

    /// Saved to Photos: keep it in "Recently edited", with every edit, so it can be opened again.
    func rememberAsRecent(done: (() -> Void)? = nil) {
        guard !isAnalyzing, let shown = preview else { return }
        RecentEdits.add(id: recentID, original: original, edited: shown, state: autosaveState, done: done)
    }

    var autosaveState: Autosave.State {
        Autosave.State(recipe: recipe, autoRecipe: autoRecipe, strokes: strokes, smoothStrokes: smoothStrokes, pushes: pushes, crop: crop,
                       focusCentres: focusCentres, selectedPerson: selectedPerson, isAutoEdit: isAutoEdit)
    }

    private func autosaveNow() {
        guard autosaves, !isAnalyzing else { return }
        Autosave.save(autosaveState)
    }

    /// How the photo looks with the current light-and-colour edits.
    func currentLook() -> BackgroundAdvisor.Stats {
        LookMatcher.look(of: previewSource, recipe: recipe)
    }

    static func load(from item: PhotosPickerItem, recipe: EditRecipe, isAutoEdit: Bool = false) async -> EditSession? {
        async let liveLoad = LiveSource.load(from: item)
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return nil }
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: recipe, isAutoEdit: isAutoEdit)
        session.origin = PhotoOrigin(data: data)
        session.live = await liveLoad
        return session
    }

    // MARK: Live Photos

    /// The picked photo's movie, when it is a Live Photo.
    @Published var live: LiveSource?
    /// Save it as a Live Photo (the user can switch to a still photo).
    @Published var keepLive = true

    /// What can't move with the Live Photo's movie yet (body, erase, brushes, crop): saved as a still.
    var liveBlockers: [String] {
        guard live != nil else { return [] }
        var out = LiveTune.liveRecipe(recipe).leftOut.map(\.title)
        if !strokes.isEmpty { out.append("Erase brush") }
        if !smoothStrokes.isEmpty { out.append("Smooth brush") }
        if !pushes.isEmpty { out.append("Reshape") }
        if crop.isCropped { out.append("Crop") }
        return out
    }

    /// The tuned photo and movie, ready to save as one Live Photo.
    func exportLive(progress: @escaping (Double) -> Void) async -> (photo: URL, video: URL)? {
        guard let live, let analysis else { return nil }
        guard let photo = await exportFile() else { return nil }
        let video = FileManager.default.temporaryDirectory.appendingPathComponent("MyTune-live-\(Int(Date().timeIntervalSince1970)).mov")
        let recipe = recipe, key = previewSource
        do {
            try await LiveExport.renderMovie(live.video, keyAnalysis: analysis, keyImage: key, recipe: recipe, to: video,
                                             progress: { p in Task { @MainActor in progress(p) } })
        } catch {
            Diag.error("Live movie", error)
            return nil
        }
        if let id = live.identifier { _ = LiveExport.stamp(id, into: photo) }
        return (photo, video)
    }

    func dismissAppliedNote() { appliedNote = nil }

    /// For the self-test: the photo and analysis the preview is made from.
    var debugSource: CIImage { erasedSource ?? previewSource }
    var debugAnalysis: PhotoAnalysis? { analysis }
    var debugCleanPlate: CIImage? { cleanPlate }
    /// The background behind the person is still being worked out (the picture updates once more after).
    var isMakingPlate: Bool { plateRunning }

    // MARK: Undo and redo

    private var snapshot: Snapshot { Snapshot(recipe: recipe, strokes: strokes, smoothStrokes: smoothStrokes, pushes: pushes, crop: crop) }

    /// Called on every change. Waits until the user pauses, so one slider drag is one undo step.
    private func recordChange() {
        guard !isRestoring, !history.isEmpty else { return }
        canUndo = true
        recordTask?.cancel()
        recordTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            self.commitHistory()
        }
    }

    private func commitHistory() {
        recordTask?.cancel()
        recordTask = nil
        let current = snapshot
        guard !history.isEmpty, current != history[historyIndex] else { updateUndoState(); return }
        history = Array(history.prefix(historyIndex + 1)) + [current]
        // Keep the last 100 steps.
        if history.count > 100 { history.removeFirst(history.count - 100) }
        historyIndex = history.count - 1
        updateUndoState()
        autosaveNow()
    }

    private func updateUndoState() {
        canUndo = historyIndex > 0 || (!history.isEmpty && snapshot != history[historyIndex])
        canRedo = historyIndex < history.count - 1
    }

    func undo() {
        commitHistory()
        guard historyIndex > 0 else { return }
        Haptics.toggle()
        historyIndex -= 1
        restore(history[historyIndex])
    }

    func redo() {
        commitHistory()
        guard historyIndex < history.count - 1 else { return }
        Haptics.toggle()
        historyIndex += 1
        restore(history[historyIndex])
    }

    private func restore(_ state: Snapshot) {
        isRestoring = true
        let strokesChanged = state.strokes != strokes
        recipe = state.recipe
        strokes = state.strokes
        smoothStrokes = state.smoothStrokes
        pushes = state.pushes
        crop = state.crop
        isRestoring = false
        if strokesChanged { scheduleErase() }
        updateUndoState()
        autosaveNow()
    }

    /// The edits the user changed after MyTune was applied, as (feature, MyTune's value, new value).
    var changesFromMyTune: [(feature: EditFeature, from: Double, to: Double)] {
        guard let autoRecipe else { return [] }
        return EditFeature.allCases.compactMap { feature in
            guard feature.isSliderOnly, available.contains(feature) else { return nil }
            let from = autoRecipe.amount(feature), to = recipe.amount(feature)
            return abs(from - to) >= 0.05 ? (feature, from, to) : nil
        }
    }

    /// After the user saved changes they want to keep: MyTune remembers them for next time.
    func learnedProfile(from profile: EditRecipe) -> EditRecipe {
        var updated = profile
        for change in changesFromMyTune {
            var setting = updated[change.feature]
            // Recency-weighted: this photo counts like one more photo, and at least 40 %, so newer
            // habits win over time without one photo throwing the tune around.
            let photos = updated.learnedCount(change.feature) ?? (abs(setting.amount) >= 0.005 ? 3 : 0)
            let weight = photos == 0 ? 1 : max(0.4, 1 / Double(photos + 1))
            // Light and colour adapt to each photo, so remember the change on top of the usual value.
            let wanted = LookTarget.features.contains(change.feature) ? setting.amount + (change.to - change.from) : change.to
            let usual = setting.amount + (wanted - setting.amount) * weight
            setting.amount = min(max(usual, change.feature.range.lowerBound), change.feature.range.upperBound)
            setting.enabled = true
            setting.option = recipe[change.feature].option
            updated[change.feature] = setting
            updated.setLearnedCount(change.feature, max(photos, 0) + 1)
        }
        // The learned look moves a third of the way to this photo, as if it were one more test photo.
        if var target = updated.lookTarget {
            let look = currentLook()
            for feature in LookTarget.features where changesFromMyTune.contains(where: { $0.feature == feature }) {
                let measured = LookTarget.measured(look, for: feature)
                switch feature {
                case .exposure: target.brightness = target.brightness.map { $0 + (measured - $0) / 3 }
                case .contrast: target.contrast = target.contrast.map { $0 + (measured - $0) / 3 }
                case .warmth: target.warmth = target.warmth.map { $0 + (measured - $0) / 3 }
                default: target.colourfulness = target.colourfulness.map { $0 + (measured - $0) / 3 }
                }
            }
            updated.lookTarget = target
        }
        return updated
    }

    /// The print of the edited person's face (the user, while they set up or remember their tune).
    func editedFacePrint() async -> Data? {
        guard let analysis, let face = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }) else { return nil }
        let source = previewSource
        let mask = analysis.personBitmap
        return await Task.detached(priority: .utility) { () -> Data? in
            guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
            return FacePrints.signature(of: face, in: cg, mask: mask)?.archived()
        }.value
    }

    /// Marks the current edits as MyTune's, so they are not offered for learning again.
    func markLearned() { autoRecipe = recipe; autosaveNow() }

    // MARK: Erase brush

    func addStroke(_ stroke: BrushStroke) {
        guard !stroke.points.isEmpty else { return }
        strokes.append(stroke)
        scheduleErase()
    }

    /// Erases everything painted (and not rubbed out again) in one go.
    func addStrokes(_ new: [BrushStroke]) {
        let painted = new.filter { !$0.points.isEmpty }
        guard painted.contains(where: { !$0.isEraser }) else { return }
        strokes += painted
        tapWhenDone = true
        scheduleErase()
    }

    // MARK: Smoothing brush

    func addSmoothStroke(_ stroke: BrushStroke) {
        guard !stroke.points.isEmpty else { return }
        workLabel = "Smoothing…"
        tapWhenDone = true
        smoothStrokes.append(stroke)
    }

    // MARK: Liquify

    /// A person's outline was found: liquify can work (it only ever moves the person).
    var hasPerson: Bool { analysis?.personBitmap != nil }

    func addPush(_ push: LiquifyPush) {
        workLabel = "Shaping…"
        pushes.append(push)
    }

    /// One finger drag of the reshape tool, as several small pushes along its path (so things follow
    /// the finger smoothly); undo takes the whole drag back.
    /// The drag in progress, shown live (quick drafts) and not yet part of the edits.
    private var livePushes: [LiquifyPush] = []

    /// Shows a reshape drag while the finger is still on the photo.
    func previewPushes(_ list: [LiquifyPush]) {
        guard list != livePushes else { return }
        livePushes = list
        generation += 1
        renderDraft()
    }

    func addPushes(_ list: [LiquifyPush]) {
        livePushes = []
        guard !list.isEmpty else { scheduleRender(); return }
        workLabel = "Shaping…"
        let drag = (pushes.compactMap(\.drag).max() ?? 0) + 1
        pushes.append(contentsOf: list.map { var p = $0; p.drag = drag; return p })
    }

    /// Restore brush: the pushes that started or ended under the finger are taken back there.
    func restorePushes(near points: [CGPoint], radius: CGFloat) {
        let kept = pushes.filter { p in
            !points.contains { q in hypot(p.from.x - q.x, p.from.y - q.y) < radius || hypot(p.to.x - q.x, p.to.y - q.y) < radius }
        }
        if kept.count != pushes.count { workLabel = "Restoring…"; pushes = kept }
    }

    func undoPush() {
        guard let last = pushes.last else { return }
        if let drag = last.drag { pushes.removeAll { $0.drag == drag } } else { pushes.removeLast() }
    }

    func clearPushes() { if !pushes.isEmpty { pushes.removeAll() } }

    func undoSmoothStroke() { if !smoothStrokes.isEmpty { smoothStrokes.removeLast() } }

    func clearSmoothStrokes() { if !smoothStrokes.isEmpty { smoothStrokes.removeAll() } }

    func undoStroke() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        scheduleErase()
    }

    func clearStrokes() {
        guard !strokes.isEmpty else { return }
        strokes.removeAll()
        scheduleErase()
    }

    // MARK: Suggestion

    /// The user's habits (from 3+ finished photos). The background suggestion only exists once there are some.
    @Published var habits: [Habit] = []

    /// A suggestion from the user's habits for this photo, or nil when there is nothing to suggest.
    var habitSuggestion: BackgroundSuggestion? {
        guard let analysis, !habits.isEmpty else { return nil }
        return Habit.suggestion(from: habits, current: recipe, auto: autoRecipe ?? .starter,
                                hasOtherPeople: analysis.otherPeopleMask != nil, available: available)
    }

    private var habitRecorded = false

    /// The photo is being edited again (setup: back to an earlier test photo), so record it again later.
    func forgetHabitRecord() { habitRecorded = false }

    /// What the user did to this photo's background by hand; nil once it was recorded.
    func takeHabitRecord() -> HabitRecord? {
        guard !habitRecorded else { return nil }
        habitRecorded = true
        let before = autoRecipe ?? .starter
        var changes: [String: Double] = [:]
        for feature in EditGroup.background.features where feature.isSliderOnly {
            let delta = recipe.amount(feature) - before.amount(feature)
            if abs(delta) >= 0.05 { changes[feature.rawValue] = delta }
        }
        let erased = (recipe.isActive(.removePeople) && !before.isActive(.removePeople)) || !strokes.isEmpty
        return HabitRecord(changes: changes, erased: erased)
    }

    func apply(_ suggestion: BackgroundSuggestion) {
        var updated = recipe
        updated.setGroup(.background, enabled: true)
        for (feature, setting) in suggestion.changes where available.contains(feature) { updated[feature] = setting }
        recipe = updated
    }

    // MARK: Rendering

    /// Erasing runs one at a time. Changes while it runs are collected and erased right after, in
    /// one go; a result that no longer matches the brush strokes or the chosen person is thrown away.
    private var eraseGeneration = 0
    private var isEraseRunning = false

    private func scheduleErase() {
        guard analysis != nil else { return }
        eraseGeneration += 1
        let removePeople = recipe.isActive(.removePeople)
        guard removePeople || !strokes.isEmpty else {
            erasedSource = nil
            draft = nil
            isErasing = false
            scheduleRender()
            return
        }
        isErasing = true
        // Fast taps: wait for a short pause, then erase only the latest state.
        eraseTask?.cancel()
        eraseTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self.runErase()
        }
    }

    private func runErase() {
        guard !isEraseRunning, let analysis else { return }
        let wanted = eraseGeneration
        let removePeople = recipe.isActive(.removePeople), strokes = strokes, source = previewSource
        guard removePeople || !strokes.isEmpty else { isErasing = false; scheduleRender(); return }
        isEraseRunning = true
        Task {
            let (erased, good) = await Task.detached(priority: .userInitiated) { () -> (CIImage, Bool) in
                autoreleasepool {
                    let image = PhotoEditor.erase(source, analysis: analysis, removePeople: removePeople, strokes: strokes)
                    return (image, PhotoEditor.lastEraseLooksGood)
                }
            }.value
            self.isEraseRunning = false
            guard wanted == self.eraseGeneration else {
                // Something changed meanwhile: erase again with what is wanted now.
                if self.isErasing { self.runErase() }
                return
            }
            Diag.log("Erase done: people \(removePeople), strokes \(strokes.count)")
            if !good { self.appliedNote = "Erasing doesn't work well here: the area is too big to fill convincingly. Try a smaller brush area." }
            self.erasedSource = erased
            self.draft = nil
            self.isErasing = false
            if self.tapWhenDone { self.tapWhenDone = false; Haptics.done() }
            self.scheduleRender()
        }
    }

    /// Shows edits live while a slider moves: a small, fast draft right away (and again as
    /// soon as the last one is done), then the sharp preview once the finger rests.
    /// A batch photo that isn't on screen: changing it renders nothing (no drafts, no sharp or
    /// full-size previews) until it is shown again. With many photos open, those renders all at
    /// once used up the phone's memory.
    var isQuiet = false {
        didSet {
            guard isQuiet != oldValue else { return }
            if isQuiet {
                renderTask?.cancel(); detailTask?.cancel(); detail = nil; draft = nil
            } else {
                scheduleRender()
            }
        }
    }

    private func scheduleRender() {
        guard analysis != nil else { return }
        generation += 1
        if isQuiet { renderTask?.cancel(); detailTask?.cancel(); detail = nil; return }
        detailTask?.cancel()
        detail = nil
        renderDraft()
        renderTask?.cancel()
        let wanted = generation
        renderTask = Task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, wanted == self.generation else { return }
            self.requestSharp()
        }
    }

    /// One sharp render at a time; requests while it runs become one more render afterwards.
    private var isSharpRunning = false
    private var sharpPending = false

    private func requestSharp() {
        if isSharpRunning { sharpPending = true; return }
        isSharpRunning = true
        Task {
            await self.renderSharp(generation: self.generation)
            self.isSharpRunning = false
            if self.sharpPending {
                self.sharpPending = false
                self.requestSharp()
            } else if !self.isDrafting {
                // Nothing more to come: never leave the "busy" state on (a render that was
                // overtaken or failed would otherwise keep it forever).
                self.isRendering = false
            }
        }
    }

    /// Bumped on every change, so a slow render never replaces a newer picture.
    private var generation = 0
    private var shownGeneration = -1
    private var shownIsSharp = false
    private var isDrafting = false
    private var draftPending = false
    /// The photo (with erased areas) for the live preview while a slider moves, and its analysis at that size.
    /// Since only the moved part of the photo is re-warped, this is the full sharp preview size: no blurry draft.
    private var draft: (source: CIImage, analysis: PhotoAnalysis)?
    /// The draft's long side: the sharp size while drafts keep up with the finger; smaller when a
    /// draft takes too long (body edits on an older iPhone), so the picture still follows the slider.
    private var draftLongSide: CGFloat = 1200
    /// How long the last drafts took (ms), for the self-test on the phone.
    private(set) var draftTimes: [Double] = []
    private(set) var draftCount = 0

    private func makeDraft() {
        guard let analysis else { draft = nil; return }
        let source = erasedSource ?? previewSource
        let longSide = max(source.extent.width, source.extent.height)
        let factor = min(1, draftLongSide / max(longSide, 1))
        guard factor < 0.95 else { draft = (source, analysis); return }
        let width = (source.extent.width * factor).rounded(), height = (source.extent.height * factor).rounded()
        let scaled = source.transformed(by: CGAffineTransform(scaleX: width / source.extent.width,
                                                              y: height / source.extent.height))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        // Render the small copy once, so each draft starts from plain pixels.
        guard let cg = PhotoEditor.context.createCGImage(scaled, from: rect, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return }
        draft = (CIImage(cgImage: cg), analysis.scaled(by: width / source.extent.width))
    }

    private func renderDraft() {
        guard !isErasing else { return }
        if draft == nil { makeDraft() }
        guard let draft else { return }
        if isDrafting { draftPending = true; return }
        isDrafting = true
        isRendering = true
        let recipe = recipe, wanted = generation, smooth = smoothStrokes, plate = cleanPlate, pushes = pushes + livePushes
        // While the finger moves: the push as it is, without the slower clean-background check
        // (that runs on release, for the picture that is kept).
        // Drafts follow the finger, so they never run the clean-background check (several passes
        // over the body, far too slow on the phone to keep up: the photo only changed on release).
        // They use what the last sharp picture found; the sharp picture checks again.
        let ease: PersonLayer.Ease? = livePushes.isEmpty ? (sharpEase?.ease ?? .full) : .full
        let started = Date()
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    PhotoEditor.makeUIImage(PersonLayer.quickly { PersonLayer.withEase(ease) {
                        PhotoEditor.render(draft.source, analysis: draft.analysis, recipe: recipe, smoothStrokes: smooth, pushes: pushes, cleanPlate: plate)
                    } })
                }
            }.value
            // Never cover a sharp picture of the same or a newer state with a draft.
            if let image, wanted > self.shownGeneration || (wanted == self.shownGeneration && !self.shownIsSharp) {
                self.preview = image
                self.shownGeneration = wanted
                self.shownIsSharp = false
            }
            self.isDrafting = false
            self.draftCount += 1
            self.draftTimes.append(Date().timeIntervalSince(started) * 1000)
            if self.draftTimes.count > 40 { self.draftTimes.removeFirst() }
            Diag.log(String(format: "draft %.0f ms at %.0f px", Date().timeIntervalSince(started) * 1000, self.draftLongSide))
            // Too slow to follow the finger: smaller drafts from now on (the sharp one still follows).
            if Date().timeIntervalSince(started) > 0.12 && self.draftLongSide > 720 {
                self.draftLongSide = self.draftLongSide > 900 ? 900 : 720
                self.draft = nil
                Diag.log(String(format: "Live preview: draft took %.0f ms, smaller drafts now", Date().timeIntervalSince(started) * 1000))
            }
            if self.draftPending {
                self.draftPending = false
                self.renderDraft()
            }
        }
    }

    private func renderSharp(generation wanted: Int) async {
        guard let analysis else { return }
        let recipe = recipe, source = erasedSource ?? previewSource, smooth = smoothStrokes, plate = cleanPlate, pushes = pushes
        let (image, limited, ease) = await Task.detached(priority: .userInitiated) { () -> (UIImage?, Bool, PersonLayer.Ease) in
            autoreleasepool {
                PersonLayer.lastEase = 1
                let image = PhotoEditor.makeUIImage(PhotoEditor.render(source, analysis: analysis, recipe: recipe, smoothStrokes: smooth, pushes: pushes, cleanPlate: plate))
                return (image, Warper.lastLimited, PersonLayer.lastSides)
            }
        }.value
        guard let image, wanted >= self.shownGeneration else { return }
        sharpEase = (wanted, ease)
        if limited || ease.amount < 0.99 {
            appliedNote = ease.amount < 0.01 ? "Body shape left as it is here: the background behind it couldn't stay clean"
                                             : "Shape edits toned down on this photo to keep the background clean"
        }
        preview = image
        shownGeneration = wanted
        shownIsSharp = true
        if wanted == generation {
            scheduleDetail(generation: wanted)
            isRendering = false
            workLabel = "Applying…"
            if tapWhenDone && !isErasing { tapWhenDone = false; Haptics.done() }
        }
    }

    /// Renders the edits at full resolution, exactly as the preview shows them: the same people,
    /// joints and outlines (the preview's analysis, scaled up) and the same erase fill (the
    /// preview's, scaled up into the erased areas only). No second analysis, so less memory and
    /// no surprises. The photo is at most 4096 px on its long side, even from a 48 MP camera.
    func renderFullSize() async -> UIImage? {
        guard let cg = await renderFullSizeImage() else { return nil }
        return UIImage(cgImage: cg)
    }

    private func scheduleDetail(generation wanted: Int) {
        detailTask?.cancel()
        detailTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, wanted == self.generation else { return }
            guard let cg = await self.renderFullSizeImage(maxSide: 2800, cropped: false) else { return }
            guard !Task.isCancelled, wanted == self.generation else { return }
            self.detail = UIImage(cgImage: cg)
        }
    }

    /// How much slimming the sharp preview kept, and for which state: the full-size photo uses the same.
    private var sharpEase: (generation: Int, ease: PersonLayer.Ease)?

    func renderFullSizeImage(maxSide: CGFloat? = nil, cropped: Bool = true) async -> CGImage? {
        let recipe = recipe, crop = cropped ? crop : CropSettings(), smooth = smoothStrokes, pushes = pushes
        let ease = sharpEase.flatMap { $0.generation == generation ? $0.ease : nil }
        guard let analysis, var source = CIImage(image: original) else { return nil }
        if let maxSide, max(source.extent.width, source.extent.height) > maxSide {
            let k = maxSide / max(source.extent.width, source.extent.height)
            source = source.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            source = source.cropped(to: source.extent.integral)
        }
        let preview = previewSource, erased = erasedSource, plate = cleanPlate
        return await Task.detached(priority: .userInitiated) { () -> CGImage? in
            autoreleasepool {
                guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else { return nil }
                let base = CIImage(cgImage: cg)
                let factor = base.extent.width / max(preview.extent.width, 1)
                let full = analysis.scaled(by: factor)
                var photo = base
                if let erased { photo = PhotoEditor.upscaledErase(original: base, preview: preview, erased: erased) }
                let edited = PersonLayer.withEase(ease) {
                    PhotoEditor.render(photo, analysis: full, recipe: recipe, smoothStrokes: smooth, pushes: pushes, cleanPlate: plate)
                }
                let out = crop.apply(to: edited)
                return PhotoEditor.context.createCGImage(out, from: out.extent, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
            }
        }.value
    }

    /// For a batch photo not on screen: works out at preview size how much slimming stays clean
    /// (quick), then renders the full-size photo with that, one picture at a time.
    func renderQuietly() async -> CGImage? {
        guard let analysis else { return nil }
        let recipe = recipe, source = erasedSource ?? previewSource, smooth = smoothStrokes, plate = cleanPlate, pushes = pushes
        let wanted = generation
        let ease = await Task.detached(priority: .userInitiated) { () -> PersonLayer.Ease in
            autoreleasepool {
                PersonLayer.lastEase = 1
                _ = PhotoEditor.render(source, analysis: analysis, recipe: recipe, smoothStrokes: smooth, pushes: pushes, cleanPlate: plate)
                return PersonLayer.lastSides
            }
        }.value
        sharpEase = (wanted, ease)
        return await renderFullSizeImage()
    }

    /// Renders at full size and writes the file (HEIC or JPEG, with the photo's date, place and HDR).
    func exportFile() async -> URL? {
        guard let image = await renderFullSizeImage() else { return nil }
        let origin = origin, rect = crop.isCropped ? crop.rect : nil
        return await Task.detached(priority: .userInitiated) {
            PhotoExport.write(image, origin: origin, crop: rect, to: FileManager.default.temporaryDirectory,
                              name: "MyTune-\(Int(Date().timeIntervalSince1970))")
        }.value
    }
}

extension UIImage {
    /// The part of the image inside the crop (no copy of the pixels).
    func cropped(to crop: CropSettings) -> UIImage {
        guard crop.isCropped, let cg = cgImage else { return self }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let rect = CGRect(x: crop.rect.minX * w, y: crop.rect.minY * h,
                          width: crop.rect.width * w, height: crop.rect.height * h).integral
        guard let part = cg.cropping(to: rect) else { return self }
        return UIImage(cgImage: part, scale: scale, orientation: .up)
    }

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
