import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        TabView(selection: $state.tab) {
            HomeView()
                .tabItem { Label("工作台", systemImage: "house") }
                .tag(0)
            ChatCockpitView()
                .tabItem { Label("对话", systemImage: "bubble.left.and.bubble.right") }
                .tag(1)
            WorkflowsView()
                .tabItem { Label("编排", systemImage: "square.stack.3d.up") }
                .tag(2)
            PocketView()
                .tabItem { Label("口袋电脑", systemImage: "terminal") }
                .tag(3)
            ResourcesView()
                .tabItem { Label("资源", systemImage: "square.grid.2x2") }
                .tag(4)
        }
        .sheet(isPresented: $state.showOnboarding) {
            OnboardingView()
        }
    }
}
