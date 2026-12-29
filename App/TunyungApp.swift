import SwiftUI

@main
struct TunyungApp: App {
    @StateObject private var state = AppState.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .preferredColorScheme(state.colorScheme)
                .tint(Color("AccentColor"))
        }
    }
}
