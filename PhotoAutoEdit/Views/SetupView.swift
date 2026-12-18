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
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "wand.and.stars").font(.system(size: 56)).foregroundStyle(Theme.blush)
            Text(finished.isEmpty ? "Create your MyTune" : "Great, next one")
                .font(.title.bold())
            if finished.isEmpty {
                Text(Theme.tagline)
                    .font(.title3)
                    .foregroundStyle(Theme.muted)
            }
            Text("Pick a test photo and edit the face, body and background the way you like it. After \(photoCount) photos, every new photo gets your MyTune automatically.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label(isLoading ? "Loading…" : "Choose test photo \(finished.count + 1)", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.blush)
            .controlSize(.large)
            .padding(.horizontal)
            .disabled(isLoading)
            if !finishedSessions.isEmpty {
                Button {
                    goBack()
                } label: {
                    Label("Back to test photo \(finishedSessions.count)", systemImage: "chevron.backward")
                }
                .padding(.top, 4)
            }
            Spacer()
        }
    }

    /// Reopens the previous test photo with its edits, to change or replace it.
    private func goBack() {
        guard let previous = finishedSessions.popLast() else { return }
        store.removeLastRecord()
        previous.forgetHabitRecord()
        finished.removeLast()
        looks.removeLast()
        session = previous
    }

    private func finishPhoto(_ session: EditSession) {
        finished.append(session.recipe)
        looks.append(session.currentLook())
        finishedSessions.append(session)
        if let record = session.takeHabitRecord() { store.record(record) }
        self.session = nil
        if finished.count >= photoCount {
            var profile = EditRecipe.learned(from: finished)
            profile.lookTarget = LookMatcher.target(from: Array(zip(finished, looks)).map { (recipe: $0.0, look: $0.1) })
            store.profile = profile
        }
    }
}
