import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var providers: [ProviderConfig] = []
    @Published var activeProviderId: String = ""
    @Published var mode: ApprovalMode = .auto
    @Published var tab: Int = 0
    @Published var showOnboarding = false
    @Published var openConversationId: String? = nil
    @Published var pendingPrompt: String? = nil
    @Published var appearance: Int = 0   // 0 system, 1 light, 2 dark
    @Published var conversationsVersion = 0

    var activeProvider: ProviderConfig? {
        providers.first { $0.id == activeProviderId } ?? providers.first
    }

    private init() {
        Workspace.seedIfEmpty()
        Agents.ensureDefault()
        Vault.refreshRedactor()
        reload()
        mode = ApprovalMode(rawValue: Store.shared.setting("mode") ?? "") ?? .auto
        appearance = Int(Store.shared.setting("appearance") ?? "0") ?? 0
        showOnboarding = providers.isEmpty
        OnDevice.install()
    }

    func reload() {
        providers = Store.shared.providers()
        activeProviderId = Store.shared.setting("active_provider") ?? providers.first?.id ?? ""
    }

    func setActive(_ id: String) {
        activeProviderId = id
        Store.shared.setSetting("active_provider", id)
    }

    func setMode(_ m: ApprovalMode) {
        mode = m
        Store.shared.setSetting("mode", m.rawValue)
    }

    func setAppearance(_ a: Int) {
        appearance = a
        Store.shared.setSetting("appearance", "\(a)")
    }

    func save(_ p: ProviderConfig, key: String?) {
        var p = p
        if let k = key?.trimmed, !k.isEmpty {
            if p.keyRef.isEmpty { p.keyRef = "key_" + p.id }
            Vault.set(k, account: p.keyRef)
            Vault.refreshRedactor()
        }
        Store.shared.saveProvider(p)
        reload()
        if activeProviderId.isEmpty || !providers.contains(where: { $0.id == activeProviderId }) { setActive(p.id) }
    }

    func delete(_ p: ProviderConfig) {
        if !p.keyRef.isEmpty { Vault.delete(p.keyRef) }
        Store.shared.deleteProvider(p.id)
        Vault.refreshRedactor()
        reload()
    }

    var colorScheme: ColorScheme? {
        switch appearance { case 1: return .light; case 2: return .dark; default: return nil }
    }

    func startChat(with prompt: String) {
        pendingPrompt = prompt
        openConversationId = nil
        tab = 1
    }
}
