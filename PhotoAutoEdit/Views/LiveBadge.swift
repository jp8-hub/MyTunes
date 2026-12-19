import Photos
import PhotosUI
import SwiftUI

/// "LIVE" on a Live Photo: tap to switch between Live and still; press and hold to play it with the
/// tune (the movie is made once, with progress, then kept until the edits change).
struct LiveBadge: View {
    @ObservedObject var session: EditSession
    @State private var making: Double?
    @State private var playing: PHLivePhoto?
    @State private var madeFor: EditRecipe?
    @State private var made: (photo: URL, video: URL)?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: session.keepLive ? "livephoto" : "livephoto.slash")
                .font(.caption.weight(.bold))
            if let making {
                Text("LIVE \(Int(making * 100)) %").font(.caption2.weight(.bold)).monospacedDigit()
            } else {
                Text(session.keepLive ? "LIVE" : "STILL").font(.caption2.weight(.bold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
        .contentShape(Capsule())
        .onTapGesture {
            Haptics.toggle()
            withAnimation(.snappy) { session.keepLive.toggle() }
        }
        .onLongPressGesture(minimumDuration: 0.35) { play() }
        .accessibilityElement()
        .accessibilityLabel(session.keepLive ? "Live Photo, on" : "Live Photo, off: saves a still photo")
        .accessibilityHint("Double-tap to switch. Hold to play.")
        .accessibilityAction(named: "Play") { play() }
        .fullScreenCover(isPresented: Binding(get: { playing != nil }, set: { if !$0 { playing = nil } })) {
            if let playing { LivePlayer(livePhoto: playing) { self.playing = nil } }
        }
    }

    private func play() {
        guard making == nil else { return }
        Haptics.tick()
        Task {
            if made == nil || madeFor != session.recipe {
                making = 0
                made = await session.exportLive { making = $0 }
                madeFor = session.recipe
                making = nil
            }
            guard let made else { return }
            PHLivePhoto.request(withResourceFileURLs: [made.photo, made.video], placeholderImage: session.preview,
                                targetSize: .zero, contentMode: .aspectFit) { photo, info in
                let degraded = (info[PHLivePhotoInfoIsDegradedKey] as? Bool) ?? false
                if let photo, !degraded { Task { @MainActor in playing = photo } }
            }
        }
    }
}

/// The edited Live Photo, full screen, playing once (hold to play again).
struct LivePlayer: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    let close: () -> Void

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .black
        let view = PHLivePhotoView()
        view.livePhoto = livePhoto
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: host.leadingAnchor), view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                                     view.topAnchor.constraint(equalTo: host.topAnchor), view.bottomAnchor.constraint(equalTo: host.bottomAnchor)])
        let done = UIButton(type: .system, primaryAction: UIAction(title: "Done") { _ in close() })
        done.configuration = .filled()
        done.configuration?.baseBackgroundColor = UIColor(Theme.blush)
        done.configuration?.cornerStyle = .capsule
        done.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(done)
        NSLayoutConstraint.activate([done.trailingAnchor.constraint(equalTo: host.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                                     done.topAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor, constant: 8)])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { view.startPlayback(with: .full) }
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
