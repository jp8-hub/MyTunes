import SwiftUI

/// "Use MyTune in your iPhone's own Photos app": the two ways in, step by step, for new users.
struct PhotosGuideView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var route = 0
    @State private var shown = 0

    private struct Step: Identifiable {
        let id = UUID()
        let symbol: String
        let title: String
        let detail: String?
    }

    private var shareSteps: [Step] {
        [Step(symbol: "photo.on.rectangle", title: "Open a photo in Photos", detail: nil),
         Step(symbol: "square.and.arrow.up", title: "Tap Share", detail: "Bottom left. You can pick several photos at once."),
         Step(symbol: "sparkles", title: "Tap MyTune", detail: "In the row of apps. Not there? Swipe the row to the end, tap More, and add MyTune to Favorites: then it's always in front."),
         Step(symbol: "checkmark.circle", title: "Done", detail: "Your tuned photo is saved as a new photo, with its date and place. The original stays.")]
    }

    private var editSteps: [Step] {
        [Step(symbol: "photo.on.rectangle", title: "Open a photo in Photos", detail: nil),
         Step(symbol: "slider.horizontal.3", title: "Tap Edit", detail: "The sliders icon at the bottom."),
         Step(symbol: "ellipsis.circle", title: "Tap … at the top right, then Extensions", detail: nil),
         Step(symbol: "sparkles", title: "Tap MyTune", detail: "The first time it may be under More: switch MyTune on once, then it's always in front. Tap Done to keep the edit; you can undo it in Photos any time.")]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label("Use MyTune in your iPhone's own Photos app", systemImage: "photo.on.rectangle")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Theme.ink)
                    Text("Apple's built-in Photos app, the one you already use.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.muted)
                    Text("Tune any picture in 2 taps")
                        .font(.headline)
                        .foregroundStyle(Theme.blush)
                    Picker("Way", selection: $route) {
                        Text("Share (easiest)").tag(0)
                        Text("Edit").tag(1)
                    }
                    .pickerStyle(.segmented)

                    let steps = route == 0 ? shareSteps : editSteps
                    VStack(spacing: 10) {
                        ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                            stepRow(index + 1, step)
                                .opacity(index < shown ? 1 : 0)
                                .offset(y: index < shown ? 0 : 12)
                        }
                    }
                }
                .padding(20)
            }
            .background(Theme.paper.ignoresSafeArea())
            .navigationTitle("Your Photos app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Got it") { dismiss() }.tint(Theme.blush) }
            }
            .task(id: route) { await reveal() }
        }
    }

    private func reveal() async {
        shown = 0
        for i in 1...4 {
            try? await Task.sleep(nanoseconds: 140_000_000)
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { shown = i }
        }
    }

    private func stepRow(_ number: Int, _ step: Step) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(Theme.blush).frame(width: 30, height: 30)
                Text("\(number)").font(.subheadline.weight(.bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 4) {
                Label(step.title, systemImage: step.symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                if let detail = step.detail {
                    Text(detail).font(.footnote).foregroundStyle(Theme.muted)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The small card on the start page that opens the guide (until it is closed).
struct PhotosGuideCard: View {
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle")
                .font(.title2)
                .foregroundStyle(Theme.blush)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("Use MyTune in your iPhone's own Photos app").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                Text("Apple's built-in Photos app, the one you already use.").font(.footnote).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide")
        }
        .padding(.leading, 16)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Show how") { open() }
    }
}
