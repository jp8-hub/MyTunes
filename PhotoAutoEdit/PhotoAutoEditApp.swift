import SwiftUI

@main
struct PhotoAutoEditApp: App {
    @StateObject private var store = ProfileStore()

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
