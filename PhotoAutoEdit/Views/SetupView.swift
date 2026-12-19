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
            // Each new test photo starts from the choices made on the previous one.
            let startRecipe = finished.last ?? .starter
            Task {
                session = await EditSession.load(from: item, recipe: startRecipe)
                isLoading = false
                pickerItem = nil
            }
        }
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

                if finished.isEmpty {
                    TextField("Your first name (optional)", text: $store.userName)
                        .textContentType(.givenName)
                        .submitLabel(.done)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 12)
                        .background(Color(.secondarySystemBackground).opacity(0.85), in: Capsule())
                        .padding(.horizontal, 60)
                        .padding(.top, 22)
                }

                VStack(alignment: .leading, spacing: 18) {
                    step(1, "Edit \(photoCount) test photos", "Face, body and background, the way you like them.")
                    step(2, "MyTune learns your look", "From what you change, not from a preset.")
                    step(3, "Every new photo gets it", "Automatically. You can still change anything on any photo.")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground).opacity(0.85), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 24)
                .padding(.top, 28)

                PhotosPicker(selection: $pickerItem, matching: .images) {
                    HStack {
                        if isLoading { ProgressView().tint(.white) }
                        Text(isLoading ? "Loading…" : "Choose test photo \(finished.count + 1)")
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 17)
                    .background(Theme.blush, in: Capsule())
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

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.blush)
                .frame(width: 30, height: 30)
                .background(Theme.soft, in: Circle())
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
