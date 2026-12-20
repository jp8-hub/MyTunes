import PhotosUI
import SwiftUI

/// First run: the user edits 3 test photos the way they like, and the app
/// learns a preference profile from them.
struct SetupView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var pickerItem: PhotosPickerItem?
    @State private var session: EditSession?
    @State private var finished: [EditRecipe] = []
    /// How each finished test photo looked, to learn the target look from.
    @State private var looks: [BackgroundAdvisor.Stats] = []
    /// The finished test photos, so the user can go back to one.
    @State private var finishedSessions: [EditSession] = []
    @State private var isLoading = false

    private let photoCount = 3

    var body: some View {
        NavigationStack {
            Group {
                if let session {
                    EditorView(session: session)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Menu {
                                    Button {
                                        // Wrong photo: pick another one for this step.
                                        self.session = nil
                                    } label: {
                                        Label("Choose a different photo", systemImage: "photo.on.rectangle")
                                    }
                                    if !finishedSessions.isEmpty {
                                        Button {
                                            goBack()
                                        } label: {
                                            Label("Back to test photo \(finishedSessions.count)", systemImage: "chevron.backward")
                                        }
                                    }
                                } label: {
                                    Label("Change photo", systemImage: "arrow.triangle.2.circlepath")
                                }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button(finished.count + 1 == photoCount ? "Finish" : "Next photo") {
                                    finishPhoto(session)
                                }
                            }
                        }
                } else {
                    intro
                }
            }
            .background(Theme.paper)
            .toolbar {
                if store.isRedoingSetup && session == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { store.cancelRedo() }
                    }
                }
            }
            .navigationTitle("Test photo \(min(finished.count + 1, photoCount)) of \(photoCount)")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            isLoading = true
            // Every test photo starts clean, at 0 (first setup and redo alike): nothing is preset and
            // nothing is carried over from the photo before, so each photo shows what the user wants.
            let startRecipe = EditRecipe.neutral
            Task {
                session = await EditSession.load(from: item, recipe: startRecipe)
                isLoading = false
                pickerItem = nil
            }
        }
    }

    /// Which photos teach MyTune best. On photo 2 and 3 it asks for something different.
    private var photoTips: some View {
        let tips: [(String, String)] = finished.isEmpty
            ? [("person.fill", "Just you, face clearly visible"),
               ("figure.stand", "Head to at least the hips, for the body tools"),
               ("sun.max", "Good light, no sunglasses")]
            : [("arrow.triangle.2.circlepath", "A different photo from the last one"),
               ("figure.seated.side", "Another pose or place: sitting, outside, a selfie"),
               ("person.2", "With friends works too: you pick yourself")]
        return VStack(alignment: .leading, spacing: 10) {
            Text(finished.isEmpty ? "BEST PHOTOS TO START WITH" : "FOR THIS ONE")
                .font(.caption.weight(.semibold))
                .tracking(1)
                .foregroundStyle(Theme.muted)
            ForEach(tips, id: \.1) { tip in
                HStack(spacing: 12) {
                    Image(systemName: tip.0)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.blush)
                        .frame(width: 24)
                    Text(tip.1).font(.subheadline).foregroundStyle(Theme.ink)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
    }

    private var intro: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image("Monogram")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64)
                    .padding(.top, 56)
                    .accessibilityLabel("MyTune logo")

                if finished.isEmpty, let greeting = store.greeting {
                    Text(greeting)
                        .font(.headline)
                        .foregroundStyle(Theme.blush)
                        .padding(.top, 22)
                }
                Text(finished.isEmpty ? "MyTune" : "Great, now photo \(finished.count + 1)")
                    .font(.system(size: 38, weight: .bold))
                    .foregroundStyle(Theme.ink)
                    .padding(.top, 24)
                Text(finished.isEmpty ? Theme.tagline : "\(photoCount - finished.count) more to go. MyTune is learning your look.")
                    .font(.title3)
                    .foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)

                progressDots.padding(.top, 22)
                if !finishedSessions.isEmpty { photoCards.padding(.top, 22) }

                if finished.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle").font(.title3).foregroundStyle(Theme.blush)
                        TextField("Your first name (optional)", text: $store.userName)
                            .font(Theme.Font.rowTitle)
                            .textContentType(.givenName)
                            .submitLabel(.done)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 14)
                    .background(Capsule().fill(Theme.card))
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                    .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
                    .padding(.horizontal, 40)
                    .padding(.top, 24)
                }

                VStack(alignment: .leading, spacing: 0) {
                    step(1, "photo.stack", "Edit \(photoCount) test photos", "Face, body and background, the way you like them.")
                    Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 52).padding(.vertical, 14)
                    step(2, "sparkles", "MyTune learns your look", "From what you change, not from a preset.")
                    Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 52).padding(.vertical, 14)
                    step(3, "wand.and.stars", "Every new photo gets it", "Automatically. You can still change anything on any photo.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card(radius: Theme.Radius.l, padding: Theme.Space.xl)
                .padding(.horizontal, 24)
                .padding(.top, 28)

                photoTips
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                PhotosPicker(selection: $pickerItem, matching: .images) {
                    HStack(spacing: 10) {
                        if isLoading { ProgressView().tint(Color(UIColor.systemBackground)) } else { Image(systemName: "photo.on.rectangle.angled") }
                        Text(isLoading ? "Loading…" : "Choose test photo \(finished.count + 1)")
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color(UIColor.systemBackground))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Theme.ink, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 6)
                }
                .disabled(isLoading)
                .padding(.horizontal, 24)
                .padding(.top, 28)

                if !finishedSessions.isEmpty {
                    Button {
                        goBack()
                    } label: {
                        Label("Back to test photo \(finishedSessions.count)", systemImage: "chevron.backward")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(Theme.blush)
                    .padding(.top, 14)
                }

                Label("Everything stays on your iPhone", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .padding(.top, 22)
                    .padding(.bottom, 32)
            }
            .frame(maxWidth: .infinity)
        }
        .background(
            LinearGradient(colors: [Theme.soft, Theme.paper], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        )
    }

    /// One dot per test photo: filled when done.
    private var progressDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<photoCount, id: \.self) { index in
                Capsule()
                    .fill(index < finished.count ? Theme.blush : Theme.blush.opacity(0.2))
                    .frame(width: index == finished.count ? 22 : 8, height: 8)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(finished.count) of \(photoCount) test photos done")
    }

    /// The test photos so far as cards: done ones with their edit, the next one waiting.
    private var photoCards: some View {
        HStack(spacing: 10) {
            ForEach(0..<photoCount, id: \.self) { index in
                ZStack {
                    if index < finishedSessions.count, let image = finishedSessions[index].preview ?? Optional(finishedSessions[index].original) {
                        Image(uiImage: image).resizable().scaledToFill()
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "checkmark.circle.fill").font(.title3)
                                    .foregroundStyle(.white, Theme.blush).padding(6)
                            }
                    } else {
                        RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous)
                            .fill(index == finishedSessions.count ? Theme.soft : Theme.card)
                            .overlay {
                                VStack(spacing: 4) {
                                    Image(systemName: index == finishedSessions.count ? "plus" : "photo").font(.title3.weight(.semibold))
                                    Text("Photo \(index + 1)").font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(index == finishedSessions.count ? Theme.blush : Theme.muted.opacity(0.6))
                            }
                    }
                }
                .frame(width: 96, height: 124)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous)
                    .strokeBorder(index == finishedSessions.count ? Theme.blush.opacity(0.5) : Theme.hairline,
                                  style: StrokeStyle(lineWidth: 1.5, dash: index == finishedSessions.count ? [5, 4] : [])))
                .shadow(color: .black.opacity(0.06), radius: 8, y: 4)
            }
        }
        .accessibilityHidden(true)
    }

    private func step(_ number: Int, _ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            IconTile(symbol: symbol, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).foregroundStyle(Theme.ink)
                Text(detail).font(.subheadline).foregroundStyle(Theme.muted)
            }
        }
    }

    /// Reopens the previous test photo with its edits, to change or replace it.
    private func goBack() {
        guard let previous = finishedSessions.popLast() else { return }
        store.removeLastRecord()
        previous.forgetHabitRecord()
        _ = finished.popLast()
        _ = looks.popLast()
        session = previous
    }

    private func finishPhoto(_ session: EditSession) {
        finished.append(session.recipe)
        looks.append(session.currentLook())
        finishedSessions.append(session)
        if let record = session.takeHabitRecord() { store.record(record) }
        // Remember the user's face, so editing several photos can find them.
        Task { store.addMyFace(await session.editedFacePrint()) }
        self.session = nil
        if finished.count >= photoCount {
            var profile = EditRecipe.learned(from: finished)
            profile.lookTarget = LookMatcher.target(from: Array(zip(finished, looks)).map { (recipe: $0.0, look: $0.1) })
            if store.isRedoingSetup { store.finishRedo(with: profile) } else { store.profile = profile }
            Haptics.reveal()
        }
    }
}
