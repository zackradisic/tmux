import SwiftUI

/// What a fork starts from: the whole conversation, or (Claude only) up
/// to one message.
struct ForkRequest: Identifiable {
    let id = UUID()
    /// A Claude message uuid (`fork`'s `at`); nil is the whole conversation.
    var at: String?
    /// "Fork with prompt…": the sheet asks for the fork's first message.
    var withPrompt = false
}

extension Agent {
    /// The daemon offers `fork` on this row (PROTOCOL.md "Fork").
    var canForkHere: Bool { allows("fork") }
    /// "Fork from here" is offered on Claude rows only: there `at` is a
    /// message uuid. OpenCode's `at` is "the history before this message"
    /// and Codex's a turn id, which the app does not map yet.
    var canForkAtMessage: Bool { allows("fork") && isClaude }

    /// The uuid of the Claude record a transcript item came from (`key`
    /// is `<uuid>` or `<uuid>:<block>`); nil when it is not a uuid.
    static func messageUUID(_ key: String) -> String? {
        let head = String(key.split(separator: ":").first ?? "")
        return UUID(uuidString: head) != nil ? head.lowercased() : nil
    }
}

/// The fork sheet over a chat, and opening the new agent when it is made.
struct ChatFork: ViewModifier {
    let agent: Agent
    @Binding var request: ForkRequest?

    func body(content: Content) -> some View {
        content
            .sheet(item: $request) { request in ForkAgentSheet(agent: agent, at: request.at, withPrompt: request.withPrompt) }
            #if DEBUG
            .task {
                // TMUX2_TEST_FORK=1: the sheet; =at: from the last message; GO: press Fork.
                guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_FORK"], !ForkTest.ran else { return }
                ForkTest.ran = true
                try? await Task.sleep(for: .seconds(2.5))
                request = ForkRequest(at: spec == "at" ? "00000000-0000-4000-8000-000000000001" : nil)
            }
            #endif
    }
}

/// `fork {agent, name?, model?, mode?, at?, prompt?}`: a name (the
/// source's title with " (fork)"), and model and mode left to inherit
/// unless picked; with `withPrompt` also the fork's first message (sent
/// once the fork holds the copy). The daemon's error is shown as it says it.
struct ForkAgentSheet: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    let agent: Agent
    var at: String?
    var withPrompt = false

    @State private var prompt = ""

    @State private var name = ""
    @State private var model = ""
    @State private var mode = ""
    @State private var problem: String?
    @State private var forking = false

    private var daemon: (any DaemonSource)? { fleet.daemon }

    /// The source's harness as `new_chat` lists it on its node.
    private var harness: HarnessChoice.Harness? {
        guard let daemon else { return nil }
        return NewChats.shared.nodes[daemon.name]?.first { ($0.link ?? "") == (agent.link ?? "") }?.harness(agent.harnessID)
    }

    private var models: [(id: String, label: String)] {
        if let harness { return harness.models.filter { $0.id != "default" }.map { ($0.id, $0.label) } }
        return agent.isClaude ? ["opus", "sonnet", "haiku", "fable"].map { ($0, $0.capitalized) } : []
    }

    private var modes: [String] {
        harness?.modes ?? (agent.isClaude ? PermissionMode.allCases.map(\.rawValue) : [])
    }

    var body: some View {
        NavigationStack {
            Form {
                if withPrompt {
                    Section {
                        TextField("What should the fork do?", text: $prompt, axis: .vertical)
                            .lineLimit(3...10)
                    } header: {
                        Text("First message")
                    } footer: {
                        Text("Sent to the fork once it has the copy of this conversation.")
                    }
                }
                Section {
                    TextField("Name", text: $name)
                } footer: {
                    Text(at == nil ? "A new agent with a copy of this conversation. This one is left as it is."
                         : "A new agent with this conversation up to the message you pressed.")
                }
                Section {
                    Picker("Model", selection: $model) {
                        Text(agent.model.map { "Same (\(Item.modelName($0)))" } ?? "Same as this agent").tag("")
                        ForEach(models, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    Picker("Mode", selection: $mode) {
                        Text(agent.permission_mode.map { "Same (\(PermissionMode.label($0)))" } ?? "Same as this agent").tag("")
                        ForEach(modes, id: \.self) { Text(PermissionMode.label($0)).tag($0) }
                    }
                }
                if let problem {
                    Text(problem).font(.io(.footnote)).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(withPrompt ? "Fork with prompt" : at == nil ? "Fork \(agent.title)" : "Fork from here")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if forking { ProgressView() } else { Button("Fork") { fork() }.disabled(daemon?.state != .online || (withPrompt && trimmedPrompt.isEmpty)) }
                }
            }
            .onAppear { if name.isEmpty { name = "\(agent.title) (fork)" } }
            .task {
                if let daemon, NewChats.shared.nodes[daemon.name] == nil, daemon.state == .online {
                    await NewChats.shared.load(daemon)
                }
                #if DEBUG
                if ProcessInfo.processInfo.environment["TMUX2_TEST_FORK_GO"] != nil {
                    try? await Task.sleep(for: .seconds(1.5))
                    fork()
                }
                #endif
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func fork() {
        guard let daemon, !forking else { return }
        if withPrompt && trimmedPrompt.isEmpty { return }
        var body = agent.ref.body("fork")
        if withPrompt { body["prompt"] = trimmedPrompt }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { body["name"] = trimmed }
        if !model.isEmpty { body["model"] = model }
        if !mode.isEmpty { body["mode"] = mode }
        if let at { body["at"] = at }
        forking = true
        Task {
            defer { forking = false }
            do {
                let reply = try await daemon.call(body, label: "Fork", seconds: 60) as? [String: Any]
                guard let id = reply?["agent"] as? String else { throw ForkError.noAgent }
                dismiss()
                // AgentsView opens it once its row is listed (as a new chat's).
                NewChats.shared.started = ("", id, daemon.name)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

enum ForkError: LocalizedError {
    case noAgent
    var errorDescription: String? { "The daemon's reply named no new agent" }
}

#if DEBUG
@MainActor enum ForkTest { static var ran = false }
#endif
