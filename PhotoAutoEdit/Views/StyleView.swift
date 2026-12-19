import SwiftUI

/// "MyTune": the learned preferences as exact numbers, which the user can
/// change at any time, or relearn from 3 new test photos.
struct StyleView: View {
    @EnvironmentObject private var store: ProfileStore
    @State private var confirmRedo = false
    @State private var showPhotosGuide = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.xxl) {
                nameCard
                Text("Every new photo starts with these values, learned from your test photos. Keep only the parts you want and change any value by hand.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.muted)
                    .padding(.horizontal, Theme.Space.xs)
                ForEach(EditGroup.allCases) { group in groupCard(group) }
                VStack(spacing: Theme.Space.m) {
                    linkRow("Use MyTune in your iPhone's own Photos app", detail: "Apple's built-in Photos app, the one you already use.",
                            symbol: "photo.on.rectangle") { showPhotosGuide = true }
                    linkRow("Redo the 3-photo setup", detail: "Edit 3 new test photos and MyTune learns your style again.",
                            symbol: "arrow.triangle.2.circlepath") { confirmRedo = true }
                }
                about
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.top, Theme.Space.s)
            .padding(.bottom, 40)
        }
        .background(Theme.paper.ignoresSafeArea())
        .navigationTitle(store.styleTitle)
        .navigationBarTitleDisplayMode(.large)
        .sheet(isPresented: $showPhotosGuide) { PhotosGuideView() }
        .confirmationDialog("Start over with 3 new test photos?", isPresented: $confirmRedo, titleVisibility: .visible) {
            Button("Redo setup") { store.startRedo() }
        } message: {
            Text("Your current tune stays until the 3 new photos are done, and you can cancel any time.")
        }
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("YOUR NAME").font(Theme.Font.overline).foregroundStyle(Theme.muted).tracking(0.6)
            HStack(spacing: Theme.Space.m) {
                IconTile(symbol: "person.fill")
                TextField("Your first name (optional)", text: $store.userName)
                    .font(Theme.Font.rowTitle)
                    .textContentType(.givenName)
                    .submitLabel(.done)
            }
            Text("Used to greet you and to name your tune. Stays on your iPhone.")
                .font(.caption).foregroundStyle(Theme.muted)
        }
        .card()
    }

    private func groupCard(_ group: EditGroup) -> some View {
        let on = store.isAutoApplied(group)
        return VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                Text(group.title).font(Theme.Font.title).foregroundStyle(Theme.ink)
                Spacer()
                Toggle(isOn: store.binding(for: group)) {
                    Text("Use").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                }
                .fixedSize()
                .tint(Theme.blush)
                .accessibilityLabel("Use \(group.title.lowercased()) edits")
            }
            if on {
                VStack(spacing: 0) {
                    let features = group.features
                    ForEach(Array(features.enumerated()), id: \.element) { index, feature in
                        FeatureRow(feature: feature, compact: true, learned: learned(feature), setting: binding(for: feature))
                            .padding(.vertical, Theme.Space.m)
                        if index < features.count - 1 {
                            Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 44)
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.l)
                .card(padding: 0)
                if group == .background, store.profile?.lookTarget != nil {
                    Text("Brightness, warmth, contrast and colour adapt to each photo around these values: a dark photo gets more brightness, a bright one less.")
                        .font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, Theme.Space.xs)
                }
            } else {
                Text("Off: new photos keep their \(group.title.lowercased()) as it is.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .card()
            }
        }
        .animation(Theme.spring, value: on)
    }

    private func linkRow(_ title: String, detail: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.m) {
                IconTile(symbol: symbol, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.Font.rowTitle).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                    Text(detail).font(.caption).foregroundStyle(Theme.muted).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted.opacity(0.7))
            }
            .card()
        }
        .buttonStyle(.plain)
    }

    private var about: some View {
        HStack(spacing: 14) {
            Image("AboutIcon")
                .resizable()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("MyTune").font(.headline)
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0") · Everything stays on your iPhone.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xs)
        .accessibilityElement(children: .combine)
    }

    /// How many photos a value was learned from (nil: set by hand or not used).
    private func learned(_ feature: EditFeature) -> Int? {
        guard let profile = store.profile else { return nil }
        let setting = profile[feature]
        let used = feature.isSwitchOnly ? setting.enabled : abs(setting.amount) >= 0.005
        guard used else { return nil }
        switch profile.learnedCount(feature) {
        case 0?: return nil
        case let n?: return n
        case nil: return max(store.tunePhotoCount, 3)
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
}
