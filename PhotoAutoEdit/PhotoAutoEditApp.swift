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
        }
    }
}
