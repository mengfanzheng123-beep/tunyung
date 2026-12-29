// TEMPORARY stubs for the early core compile. Removed at integration.
import SwiftUI

enum PocketTools { @MainActor static func all() -> [AgentTool] { [] } }
enum WorkflowTools { @MainActor static func all() -> [AgentTool] { [] } }
enum MultiAgent { @MainActor static func tools(depth: Int) -> [AgentTool] { [] } }
@MainActor final class MCPHub: ObservableObject { static let shared = MCPHub(); func agentTools() -> [AgentTool] { [] } }
@MainActor final class PluginHub: ObservableObject { static let shared = PluginHub(); func agentTools() -> [AgentTool] { [] } }

@main
struct TempApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    NavigationLink("评测台") { EvalBenchView() }
                    NavigationLink("局域网") { LANServerView() }
                    NavigationLink("端侧") { OnDeviceStatusView() }
                    NavigationLink("知识库") { KnowledgeView() }
                    NavigationLink("记忆") { MemoryView() }
                    Button("预览") { _ = PreviewHub.shared.open("demo/index.html") }
                }
            }
            .task { _ = AppState.shared; _ = await AgentEngine.runHeadless(prompt: "hi") }
        }
    }
}
