import SwiftUI

@main
struct PhotoAutoEditApp: App {
    @StateObject private var store = ProfileStore()
    @State private var showSplash = !SelfTest.isRequested

    var body: some Scene {
        WindowGroup {
            Group {
                if store.profile == nil {
                    SetupView()
                } else {
                    HomeView()
                }
            }
            .environmentObject(store)
            .overlay { if showSplash { SplashView(done: { showSplash = false }) } }
            // Switches and highlights use blush; everything else stays in clean system styling.
            .tint(Theme.blush)
            .task {
                // `-selftest`: check the whole photo pipeline on this phone, log it and quit.
                if SelfTest.isRequested {
                    await SelfTest.run()
                    exit(0)
                }
            }
        }
    }
}

/// Continues the launch screen for a moment: the logo settles in, then everything fades to the app.
struct SplashView: View {
    var done: () -> Void
    @State private var logoIn = false
    @State private var fading = false

    var body: some View {
        ZStack {
            Color("LaunchBackground").ignoresSafeArea()
            Image("LaunchLogo")
                .scaleEffect(logoIn ? 1 : 0.94)
                .opacity(logoIn ? 1 : 0.85)
                .shadow(color: .black.opacity(logoIn ? 0.08 : 0), radius: 12, y: 4)
        }
        .opacity(fading ? 0 : 1)
        .allowsHitTesting(!fading)
        .task {
            withAnimation(.easeOut(duration: 0.6)) { logoIn = true }
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            withAnimation(.easeInOut(duration: 0.45)) { fading = true }
            try? await Task.sleep(nanoseconds: 470_000_000)
            done()
        }
    }
}
