import SwiftUI
import UIKit

@main
struct PhotoAutoEditApp: App {
    @StateObject private var store = ProfileStore()
    @State private var showSplash = !SelfTest.isRequested && !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-autosave") })

    var body: some Scene {
        WindowGroup {
            ZStack {
                Group {
                    if store.profile == nil || store.isRedoingSetup {
                        SetupView()
                    } else {
                        HomeView()
                    }
                }
                // Its own layer over the whole window, independent of the app's layout below (which
                // settles its safe areas and bars while the splash shows): the logo never moves.
                if showSplash {
                    SplashView(done: { showSplash = false })
                        .ignoresSafeArea()
                        .zIndex(1)
                }
            }
            .environmentObject(store)
            // Switches and highlights use blush; everything else stays in clean system styling.
            .tint(Theme.blush)
            .task {
                // `-selftest`: check the whole photo pipeline on this phone, log it and quit.
                let args = ProcessInfo.processInfo.arguments
                // Test runs only: the phone must not lock in the middle (auto-lock is at most 5 minutes).
                // Normal use never changes the idle timer.
                let testRun = SelfTest.isRequested || args.contains(where: { $0.hasPrefix("-autosave") })
                if testRun { UIApplication.shared.isIdleTimerDisabled = true }
                defer { if testRun { UIApplication.shared.isIdleTimerDisabled = false } }
                if SelfTest.isRequested {
                    await SelfTest.run()
                    UIApplication.shared.isIdleTimerDisabled = false
                    exit(0)
                }
                Haptics.prepare()
                if args.contains("-autosave-prepare") { await SelfTest.prepareKillTest() }
                if args.contains("-autosave-check") { SelfTest.checkKillTest(); exit(0) }
                #if DEBUG
                if args.contains("-make-test-album") { await TestAlbum.make() }
                #endif
                #if DEBUG && targetEnvironment(simulator)
                // `-demo-home` (simulator only): a sample tune, to look at the start page.
                if args.contains("-demo-home"), store.profile == nil {
                    var demo = EditRecipe.starter
                    demo[.waist] = FeatureSetting(enabled: true, amount: -0.35)
                    demo[.noseWidth] = FeatureSetting(enabled: true, amount: -0.2)
                    demo[.blush] = FeatureSetting(enabled: true, amount: 0.4, option: 2)
                    demo[.smoothSkin] = FeatureSetting(enabled: true, amount: 0.45)
                    demo[.warmth] = FeatureSetting(enabled: true, amount: 0.15)
                    store.userName = "Johanna"
                    store.profile = demo
                }
                #endif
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
        GeometryReader { geo in
            // The system launch screen centres the logo on the whole screen, at its natural size.
            Image("LaunchLogo")
                .interpolation(.high)
                .scaleEffect(leaving ? 1.04 : 1)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .background(Color("LaunchBackground"))
        .ignoresSafeArea()
        .compositingGroup()
        .opacity(leaving ? 0 : 1)
        .allowsHitTesting(!leaving)
        .task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            withAnimation(.easeInOut(duration: 0.5)) { leaving = true }
            try? await Task.sleep(nanoseconds: 550_000_000)
            done()
        }
    }
}
