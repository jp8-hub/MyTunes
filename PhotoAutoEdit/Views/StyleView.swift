import SwiftUI

/// "MyTune": the learned preferences as exact numbers, which the user can
/// change at any time, or relearn from 3 new test photos.
struct StyleView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var confirmRedo = false

    var body: some View {
        Form {
            Section {
                TextField("Your first name (optional)", text: $store.userName)
                    .textContentType(.givenName)
                    .submitLabel(.done)
            } header: {
                Text("Your name")
            } footer: {
                Text("Used to greet you and to name your saved style. Stays on your iPhone.")
            }
            Section {
                Text("These are the values MyTune learned from your test photos. Every new photo starts with them. Keep only the parts you want, and change any value by hand.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(EditGroup.allCases) { group in
                Section {
                    Toggle(isOn: store.binding(for: group)) {
                        Text("Use \(group.title.lowercased()) edits").bold()
                    }
                    if store.isAutoApplied(group) {
                        ForEach(group.features) { feature in
                            FeatureRow(feature: feature, setting: binding(for: feature))
                        }
                    }
                } header: {
                    Label(group.title, systemImage: group.systemImage)
                } footer: {
                    if group == .background, store.profile?.lookTarget != nil {
                        Text("Brightness, warmth, contrast and colour adapt to each photo around these values: a dark photo gets more brightness, a bright one less.")
                    }
                }
            }
            Section {
                Button("Redo the 3-photo setup") { confirmRedo = true }
            } footer: {
                Text("Edit 3 new test photos and MyTune learns your style again.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .navigationTitle(store.styleTitle)
        .confirmationDialog("Start over with 3 new test photos?", isPresented: $confirmRedo, titleVisibility: .visible) {
            Button("Redo setup", role: .destructive) { store.reset() }
        }
    }

    private func binding(for feature: EditFeature) -> Binding<FeatureSetting> {
        Binding(get: { (store.profile ?? .starter)[feature] },
                set: { newValue in
                    var profile = store.profile ?? .starter
                    profile[feature] = newValue
                    store.profile = profile
                })
    }
}
