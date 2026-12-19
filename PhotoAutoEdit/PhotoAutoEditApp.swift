import SwiftUI

@main
struct PhotoAutoEditApp: App {
    @StateObject private var store = ProfileStore()
    @State private var showSplash = !SelfTest.isRequested && !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-autosave") })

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
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-autosave-prepare") { await SelfTest.prepareKillTest() }
                if args.contains("-autosave-check") { SelfTest.checkKillTest(); exit(0) }
            }
        }
    }
}

/// Continues the launch screen for a moment, pixel for pixel: same colour, same logo, same size
/// and place (the middle of the whole screen, like the system's launch screen), so nothing jumps.
/// Then the logo gently grows a touch while everything fades to the app, in one smooth movement.
struct SplashView: View {
    var done: () -> Void
    @State private var leaving = false

    var body: some View {
        ZStack {
            Color("LaunchBackground")
            Image("LaunchLogo")
                .scaleEffect(leaving ? 1.06 : 1)
        }
        .ignoresSafeArea()
        .opacity(leaving ? 0 : 1)
        .allowsHitTesting(!leaving)
        .task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.55)) { leaving = true }
            try? await Task.sleep(nanoseconds: 600_000_000)
            done()
        }
    }
}
