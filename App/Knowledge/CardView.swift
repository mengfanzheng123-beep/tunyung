import SwiftUI
import UIKit

struct CardView: View {
    let card: CardV1
    let onSend: (String) -> Void
    @Environment(\.openURL) private var openURL
    @State private var copiedIndex: Int? = nil

    init(card: CardV1, onSend: @escaping (String) -> Void) {
        self.card = card
        self.onSend = onSend
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let s = card.imageURL, let u = URL(string: s) {
                AsyncImage(url: u) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else if phase.error != nil {
                        HStack {
                            Image(systemName: "photo")
                            Text("图片加载失败").font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(maxHeight: 200)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title).font(.headline)
                if let sub = card.subtitle, !sub.isEmpty {
                    Text(sub).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let b = card.body, !b.isEmpty {
                Text(b).font(.body).textSelection(.enabled)
            }
            if let fields = card.fields, !fields.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(fields.enumerated()), id: \.offset) { pair in
                        HStack(alignment: .top) {
                            Text(pair.element.label).font(.subheadline).foregroundStyle(.secondary)
                            Spacer(minLength: 12)
                            Text(pair.element.value).font(.subheadline).multilineTextAlignment(.trailing).textSelection(.enabled)
                        }
                        if pair.offset < fields.count - 1 { Divider() }
                    }
                }
                .padding(10)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let buttons = card.buttons, !buttons.isEmpty {
                VStack(spacing: 8) {
                    ForEach(Array(buttons.enumerated()), id: \.offset) { pair in
                        Button {
                            tap(pair.element, index: pair.offset)
                        } label: {
                            HStack {
                                Image(systemName: icon(pair.element.action))
                                Text(copiedIndex == pair.offset ? "已复制" : pair.element.label)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color(.separator), lineWidth: 0.5))
    }

    private func icon(_ action: String) -> String {
        switch action {
        case "open": return "safari"
        case "copy": return "doc.on.doc"
        default: return "paperplane"
        }
    }

    private func tap(_ b: CardButton, index: Int) {
        switch b.action {
        case "open":
            if let u = URL(string: b.value.trimmed), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https" {
                openURL(u)
            }
        case "copy":
            UIPasteboard.general.string = b.value
            copiedIndex = index
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if copiedIndex == index { copiedIndex = nil }
            }
        default:
            onSend(b.value)
        }
    }
}
