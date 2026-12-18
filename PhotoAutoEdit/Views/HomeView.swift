import PhotosUI
import SwiftUI

/// After setup: pick any photo and it is edited with the saved style straight away.
struct HomeView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var pickerItem: PhotosPickerItem?
    @State private var session: EditSession?
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label(isLoading ? "Loading…" : "Edit a photo", systemImage: "wand.and.stars")
                            .font(.headline)
                    }
                    .disabled(isLoading)
                } footer: {
                    Text("Your MyTune is applied automatically. You can still change anything afterwards.")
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
                        Label("MyTune", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("See and change the exact values MyTune learned, or redo the 3-photo setup.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .navigationTitle("MyTune")
            .navigationDestination(item: $session) { session in
                PhotoResultView(session: session)
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            isLoading = true
            let recipe = store.recipeForNewPhoto()
            Task {
                session = await EditSession.load(from: item, recipe: recipe)
                isLoading = false
                pickerItem = nil
            }
        }
    }
}

/// The edited photo, with manual touch-ups and saving.
struct PhotoResultView: View {
    @ObservedObject var session: EditSession
    @State private var isSaving = false
    @State private var savedMessage: String?

    var body: some View {
        EditorView(session: session)
            .navigationTitle("Your photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save") { save() }
                        .disabled(isSaving || session.isAnalyzing)
                }
            }
            .alert(savedMessage ?? "", isPresented: Binding(get: { savedMessage != nil },
                                                            set: { if !$0 { savedMessage = nil } })) {
                Button("OK", role: .cancel) {}
            }
    }

    private func save() {
        isSaving = true
        Task {
            if let image = await session.renderFullSize() {
                UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                savedMessage = "Saved to your Photos."
            } else {
                savedMessage = "Sorry, the photo couldn't be saved."
            }
            isSaving = false
        }
    }
}

extension EditSession: Hashable {
    nonisolated static func == (lhs: EditSession, rhs: EditSession) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
