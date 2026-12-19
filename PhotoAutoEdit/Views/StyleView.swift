import SwiftUI

/// "MyTune": the learned preferences as exact numbers, which the user can
/// change at any time, or relearn from 3 new test photos.
struct StyleView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var confirmRedo = false
    @State private var showPhotosGuide = false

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
                            VStack(alignment: .leading, spacing: 2) {
                                FeatureRow(feature: feature, setting: binding(for: feature))
                                if let source = source(of: feature) {
                                    Text(source).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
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
            Section {
                Button { showPhotosGuide = true } label: {
                    Label("Use MyTune directly in your phone's Photos app", systemImage: "photo.on.rectangle")
                }
            } footer: {
                Text("Straight from the Photos app you already use.")
            }
            Section {
                HStack(spacing: 14) {
                    Image("AboutIcon")
                        .resizable()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 13.5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13.5, style: .continuous).strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MyTune").font(.headline)
                        Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text("Everything stays on your iPhone.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            } header: {
                Text("About")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .navigationTitle(store.styleTitle)
        .sheet(isPresented: $showPhotosGuide) { PhotosGuideView() }
        .confirmationDialog("Start over with 3 new test photos?", isPresented: $confirmRedo, titleVisibility: .visible) {
            Button("Redo setup") { store.startRedo() }
        } message: {
            Text("Your current tune stays until the 3 new photos are done, and you can cancel any time.")
        }
    }

    private func binding(for feature: EditFeature) -> Binding<FeatureSetting> {
        Binding(get: { (store.profile ?? .starter)[feature] },
                set: { newValue in
                    var profile = store.profile ?? .starter
                    profile[feature] = newValue
                    profile.setLearnedCount(feature, 0)
                    store.profile = profile
                })
    }

    /// Where a value comes from, such as "learned from 3 photos" or "set by you".
    private func source(of feature: EditFeature) -> String? {
        guard let profile = store.profile else { return nil }
        let setting = profile[feature]
        let used = feature.isSwitchOnly ? setting.enabled : abs(setting.amount) >= 0.005
        guard used else { return nil }
        switch profile.learnedCount(feature) {
        case 0?: return "set by you"
        case let n?: return "learned from \(n) photo\(n == 1 ? "" : "s")"
        case nil: return "learned from your setup photos"
        }
    }
}
