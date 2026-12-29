import AppIntents
import Foundation

struct AskTunyungIntent: AppIntent {
    static let title: LocalizedStringResource = "问 Tunyung"

    @Parameter(title: "问题")
    var prompt: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let q = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer: String
        if q.isEmpty {
            answer = "你还没说要问什么。"
        } else {
            answer = await AgentEngine.runHeadless(prompt: q, convId: "siri-" + String(UUID().uuidString.prefix(8)))
        }
        let spoken = Speaker.clean(answer)
        let short = spoken.count > 600 ? String(spoken.prefix(600)) + "…" : spoken
        return .result(value: answer, dialog: "\(short)")
    }
}

struct OpenTunyungIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 Tunyung 对话"
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppState.shared.tab = 1
        return .result()
    }
}

struct TunyungShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskTunyungIntent(),
                    phrases: ["问 \(.applicationName)", "让 \(.applicationName) 帮我", "Ask \(.applicationName)"],
                    shortTitle: "问 Tunyung",
                    systemImageName: "sparkles")
        AppShortcut(intent: OpenTunyungIntent(),
                    phrases: ["打开 \(.applicationName) 对话", "Open \(.applicationName)"],
                    shortTitle: "打开对话",
                    systemImageName: "bubble.left.and.bubble.right")
    }
}
