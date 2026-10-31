import SwiftUI

private struct Source: Hashable {
    var path: String?
    var online: Bool
}

struct SessionView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openURL) private var openURL
    let agent: Agent

    @State private var items: [Item] = []
    @State private var capture = ""
    @State private var draft = ""
    @State private var problem: String?
    @State private var loaded = false

    private var row: Agent { fleet.current(agent) }
    private var link: HostLink? { fleet.link(for: agent) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(items) { ItemView(item: $0) }
                if items.isEmpty && !capture.isEmpty {
                    Text(capture).font(.caption).textSelection(.enabled)
                }
                Color.clear.frame(height: 1).id("end")
            }
            .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        .overlay {
            if !loaded {
                switch link?.state {
                case .failed(let why): ContentUnavailableView("Can't connect", systemImage: "wifi.slash", description: Text(why))
                case .offline: ContentUnavailableView("Offline", systemImage: "wifi.slash")
                default: ProgressView()
                }
            } else if items.isEmpty && capture.isEmpty {
                ContentUnavailableView("Nothing to show yet", systemImage: "text.bubble")
            }
        }
        .safeAreaInset(edge: .top) { banner }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(row.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if row.kind == "claude" {
                Button("Open in Claude", systemImage: "arrow.up.forward.app") { openInClaude() }
            }
        }
        // Runs again on every reconnect: the follow dies with the socket,
        // and a list served from cache opens before ssh is up.
        .task(id: Source(path: row.transcript_path, online: link?.state == .online)) {
            if link?.state == .online { await load() }
        }
        .onDisappear {
            if let path = row.transcript_path { link?.unfollow(path) }
        }
    }

    @ViewBuilder private var banner: some View {
        if row.status == "needs_input" {
            Button { openInClaude() } label: {
                Label(row.note ?? "Waiting for you. Answer in Claude", systemImage: "hand.raised")
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .tint(.orange)
            .padding(.horizontal)
        } else if let problem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.red)
                .padding(.horizontal)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom) {
            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .padding(10)
                .background(.thinMaterial, in: .rect(cornerRadius: 18))
            Button("Send", systemImage: "arrow.up.circle.fill") { send() }
                .labelStyle(.iconOnly)
                .font(.title2)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func load() async {
        defer { loaded = true }
        guard let link else { return }
        if let path = row.transcript_path, row.kind == "claude" {
            do {
                items = try await link.follow(path) { merge($0) }
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        } else {
            // No native transcript for this kind yet: the pane's text.
            do {
                let result = try await link.call("agents/capture", ["id": row.id])
                capture = (result as? String) ?? ""
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func merge(_ changed: [Item]) {
        for item in changed {
            if let at = items.firstIndex(where: { $0.key == item.key }) {
                items[at] = item
            } else {
                items.append(item)
            }
        }
    }

    private func send() {
        let text = draft
        draft = ""
        Task {
            do {
                _ = try await link?.call("mailbox/deliver", ["to": row.id, "from": "iphone", "body": text])
                problem = nil
            } catch {
                draft = text
                problem = error.localizedDescription
            }
        }
    }

    private func openInClaude() {
        Task {
            guard let id = try? await link?.remoteSession(of: row),
                  let url = URL(string: "https://claude.ai/code/\(id)") else {
                problem = "Remote Control is off for this session"
                return
            }
            openURL(url)
        }
    }
}

private struct ItemView: View {
    let item: Item

    var body: some View {
        switch item.kind {
        case "user":
            Text(item.text ?? "")
                .font(.subheadline)
                .padding(10)
                .background(.tint.opacity(0.15), in: .rect(cornerRadius: 14))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .textSelection(.enabled)
        case "assistant":
            Text(markdown(item.text ?? ""))
                .font(.subheadline)
                .textSelection(.enabled)
        case "reasoning":
            Text(item.text ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(3)
        case "tool":
            ToolView(item: item)
        default:
            Text(item.text ?? "").font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private struct ToolView: View {
    let item: Item

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if let input = item.input { block(input) }
                if let output = item.output, !output.isEmpty { block(output) }
            }
        } label: {
            HStack(spacing: 8) {
                icon
                VStack(alignment: .leading) {
                    Text(item.name ?? "Tool").font(.caption.weight(.semibold))
                    if !item.summary.isEmpty {
                        Text(item.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    @ViewBuilder private var icon: some View {
        switch item.state {
        case "running": ProgressView().controlSize(.mini)
        case "error": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        default: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }

    private func block(_ text: String) -> some View {
        ScrollView(.horizontal) {
            Text(text).font(.caption2).textSelection(.enabled)
        }
        .frame(maxHeight: 280)
    }
}
