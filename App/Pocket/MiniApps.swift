import Foundation
import SwiftUI
import WebKit
import UIKit

/// An offline mini-app: a self-contained HTML file in Workspace/apps/<slug>/index.html.
struct MiniApp: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var icon: String        // SF Symbol name
    var path: String        // workspace-relative html path
    var pinned: Bool
    var created: Date
}

enum MiniApps {
    static let kind = "miniapp"

    @MainActor
    static func all() -> [MiniApp] {
        Store.shared.list(kind, MiniApp.self).sorted { $0.created < $1.created }
    }

    @MainActor
    static func pinned() -> [MiniApp] { all().filter { $0.pinned } }

    static func validIcon(_ icon: String) -> String {
        let t = icon.trimmed
        if !t.isEmpty, UIImage(systemName: t) != nil { return t }
        return "app.fill"
    }

    static func slug(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        var s = ""
        for u in name.lowercased().unicodeScalars {
            if allowed.contains(u) { s.unicodeScalars.append(u) }
            else if u == " " || u == "_" { s += "-" }
        }
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "app" : String(s.prefix(40))
    }

    /// Creates (or updates, when an app with the same name exists) a mini-app and pins it.
    @MainActor
    @discardableResult
    static func create(name: String, icon: String, html: String) -> MiniApp? {
        let nm = name.trimmed.isEmpty ? "小程序" : name.trimmed
        if var existing = all().first(where: { $0.name == nm }), let u = Workspace.resolve(existing.path) {
            guard PocketFS.writeText(html, to: u) else { return nil }
            existing.icon = validIcon(icon)
            existing.pinned = true
            Store.shared.put(kind, existing.id, existing)
            WorkspaceEvents.shared.bump(changed: existing.path)
            return existing
        }
        let id = UUID().uuidString
        var folder = "apps/" + slug(nm)
        if let u = Workspace.resolve(folder), PocketFS.exists(u) {
            folder += "-" + String(id.prefix(4)).lowercased()
        }
        let path = folder + "/index.html"
        guard let u = Workspace.resolve(path), PocketFS.writeText(html, to: u) else { return nil }
        let app = MiniApp(id: id, name: nm, icon: validIcon(icon), path: path, pinned: true, created: Date())
        Store.shared.put(kind, id, app)
        WorkspaceEvents.shared.bump(changed: path)
        return app
    }

    @MainActor
    static func update(_ app: MiniApp) {
        Store.shared.put(kind, app.id, app)
        WorkspaceEvents.shared.bump(changed: nil)
    }

    @MainActor
    static func setPinned(_ app: MiniApp, _ pinned: Bool) {
        var a = app
        a.pinned = pinned
        update(a)
    }

    @MainActor
    static func rename(_ app: MiniApp, to name: String) {
        let n = name.trimmed
        guard !n.isEmpty else { return }
        var a = app
        a.name = n
        update(a)
    }

    /// Removes the app record and moves its folder to the trash (recoverable).
    @MainActor
    static func delete(_ app: MiniApp) {
        Store.shared.remove(kind, app.id)
        if let u = Workspace.resolve(app.path) {
            let folder = u.deletingLastPathComponent()
            if Workspace.relative(folder).hasPrefix("apps/") { PocketFS.moveToTrash(folder) } else { PocketFS.moveToTrash(u) }
        }
        WorkspaceEvents.shared.bump(changed: nil)
    }

    /// Registers an existing workspace html file as a mini-app.
    @MainActor
    @discardableResult
    static func register(path: String, name: String, icon: String = "app.fill") -> MiniApp {
        let app = MiniApp(id: UUID().uuidString, name: name, icon: validIcon(icon), path: path, pinned: true, created: Date())
        Store.shared.put(kind, app.id, app)
        WorkspaceEvents.shared.bump(changed: nil)
        return app
    }
}

// MARK: - Web view plumbing

@MainActor
final class PocketWebBox: ObservableObject {
    let webView: WKWebView
    init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.allowsBackForwardNavigationGestures = true
    }
}

/// Hosts an existing WKWebView inside a container so it can be re-parented safely.
struct PocketHostedWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .systemBackground
        attach(to: v)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if webView.superview !== uiView { attach(to: uiView) }
    }

    private func attach(to v: UIView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.alpha = 1
        webView.isUserInteractionEnabled = true
        v.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            webView.topAnchor.constraint(equalTo: v.topAnchor),
            webView.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
    }
}

// MARK: - Runner

struct MiniAppRunnerView: View {
    let app: MiniApp
    @Environment(\.dismiss) private var dismiss
    @StateObject private var box = PocketWebBox()
    @State private var missing = false

    init(app: MiniApp) { self.app = app }

    var body: some View {
        NavigationStack {
            Group {
                if missing {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                        Text("找不到小程序文件：\(app.path)").font(.callout).multilineTextAlignment(.center)
                        Text("可能已被删除或移到回收站。").font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding()
                } else {
                    PocketHostedWebView(webView: box.webView)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        load()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("重新加载")
                }
            }
        }
        .onAppear { load() }
    }

    private func load() {
        guard let u = Workspace.resolve(app.path), FileManager.default.fileExists(atPath: u.path) else {
            missing = true
            return
        }
        missing = false
        box.webView.loadFileURL(u, allowingReadAccessTo: Workspace.root)
    }
}

// MARK: - Grid (home screen)

struct MiniAppTile: View {
    let app: MiniApp
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(0.15))
                Image(systemName: MiniApps.validIcon(app.icon))
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 56, height: 56)
            Text(app.name)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// Simple rename sheet (field is not auto-focused).
struct PocketRenameSheet: View {
    let title: String
    @State var text: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(title: String, text: String, onSave: @escaping (String) -> Void) {
        self.title = title
        self._text = State(initialValue: text)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(text)
                        dismiss()
                    }
                    .disabled(text.trimmed.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct MiniAppGrid: View {
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var apps: [MiniApp] = []
    @State private var running: MiniApp? = nil
    @State private var renaming: MiniApp? = nil
    @State private var deleting: MiniApp? = nil
    @State private var showDelete = false

    private let columns = [GridItem(.adaptive(minimum: 72), spacing: 12)]

    init() {}

    var body: some View {
        Group {
            if apps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("还没有固定的小程序").font(.subheadline)
                    Text("在「口袋电脑 → 小程序」里用一句话让智能体做一个，完成后会出现在这里，可离线使用。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(apps) { app in
                        Button {
                            running = app
                        } label: {
                            MiniAppTile(app: app)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                MiniApps.setPinned(app, false)
                            } label: { Label("取消固定", systemImage: "pin.slash") }
                            Button {
                                renaming = app
                            } label: { Label("重命名", systemImage: "pencil") }
                            Button(role: .destructive) {
                                deleting = app
                                showDelete = true
                            } label: { Label("删除（移到回收站）", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: events.version) { _, _ in reload() }
        .fullScreenCover(item: $running) { app in
            MiniAppRunnerView(app: app)
        }
        .sheet(item: $renaming) { app in
            PocketRenameSheet(title: "重命名小程序", text: app.name) { MiniApps.rename(app, to: $0) }
        }
        .confirmationDialog("删除这个小程序？", isPresented: $showDelete, titleVisibility: .visible) {
            Button("删除（文件移到回收站）", role: .destructive) {
                if let d = deleting { MiniApps.delete(d) }
                deleting = nil
            }
            Button("取消", role: .cancel) { deleting = nil }
        }
    }

    private func reload() { apps = MiniApps.pinned() }
}
