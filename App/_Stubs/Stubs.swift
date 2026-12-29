// TEMPORARY stubs for the early core compile. Removed at integration.
import SwiftUI

enum PocketTools { @MainActor static func all() -> [AgentTool] { [] } }
enum KnowledgeTools { @MainActor static func all() -> [AgentTool] { [] } }
enum WorkflowTools { @MainActor static func all() -> [AgentTool] { [] } }
enum MultiAgent { @MainActor static func tools(depth: Int) -> [AgentTool] { [] } }
@MainActor final class MCPHub: ObservableObject { static let shared = MCPHub(); func agentTools() -> [AgentTool] { [] } }
@MainActor final class PluginHub: ObservableObject { static let shared = PluginHub(); func agentTools() -> [AgentTool] { [] } }
struct MemoryItem { var id: String; var text: String; var tags: String; var created: Date }
enum MemoryStore { @MainActor static func relevant(_ q: String, limit: Int) -> [MemoryItem] { [] } }
struct KnowledgeBase: Codable, Identifiable { var id: String; var name: String; var docCount: Int }

@main
struct TempApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    NavigationLink("评测台") { EvalBenchView() }
                    NavigationLink("局域网") { LANServerView() }
                    NavigationLink("端侧") { OnDeviceStatusView() }
                    Button("预览") { _ = PreviewHub.shared.open("demo/index.html") }
                }
            }
            .task { _ = AppState.shared; _ = await AgentEngine.runHeadless(prompt: "hi") }
        }
    }
}
