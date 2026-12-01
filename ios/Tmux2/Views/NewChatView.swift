import SwiftUI

/// The empty new chat, as T3 Code's NewTaskDraftScreen: a centred
/// question ("What should we work on?", or "…build in <folder>?" with the
/// folder tappable), the server under it ("on laptop ›", a red dot when it
/// is offline), and nothing started until the first send.
struct NewChatHero: View {
    let agent: Agent
    let source: (any DaemonSource)?
    @State private var choosingFolder = false

    private var chats: NewChats { NewChats.shared }
    private var config: NewChats.Config { chats.config(agent) }

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Spacer(minLength: 0)
            Group {
                if config.cwd.isEmpty {
                    Text("What should we work on?")
                } else {
                    Button { choosingFolder = true } label: {
                        (Text("What should we build in ")
                            + Text((config.cwd as NSString).lastPathComponent).underline()
                            + Text("?"))
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.role(.h3).weight(.semibold))
            .foregroundStyle(Theme.Palette.heading)
            .multilineTextAlignment(.center)
            HStack(spacing: Theme.Space.sm) {
                FolderChip(agent: agent) { choosingFolder = true }
                ServerControl(agent: agent)
            }
            if let from = chats.inherited[agent.key] {
                // Where the settings came from; the folder is the risky one
                // (two agents in one working tree), so it is named.
                Text(config.cwd.isEmpty ? "Settings from “\(from)”"
                     : "Same folder as “\(from)”, and its model, mode and project")
                    .font(.role(.small))
                    .foregroundStyle(config.cwd.isEmpty ? Theme.Palette.muted : Theme.Palette.warning)
                    .multilineTextAlignment(.center)
            }
            if let note = chats.notes[agent.key] {
                Label(note, systemImage: "bolt.horizontal.circle")
                    .font(.role(.small))
                    .foregroundStyle(Theme.Palette.warning)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, Theme.Space.lg)
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(agent: agent, source: source)
        }
        .task(id: source?.state == .online) {
            if let source, source.state == .online { await chats.load(source) }
        }
    }
}

/// "No folder" or the folder's name, as a chip that opens the picker.
struct FolderChip: View {
    let agent: Agent
    let pick: () -> Void

    var body: some View {
        let cwd = NewChats.shared.config(agent).cwd
        Button(action: pick) {
            Label(cwd.isEmpty ? "No folder" : NewChats.short(cwd),
                  systemImage: cwd.isEmpty ? "bubble.left" : "folder")
                .lineLimit(1)
                .truncationMode(.head)
        }
        .buttonStyle(ChipStyle())
        .overlay {
            if !cwd.isEmpty, NewChats.shared.inherited[agent.key] != nil {
                Theme.pill.stroke(Theme.Palette.warning, lineWidth: 1)
            }
        }
        .help("Where it works: no folder gives it a scratch folder of its own")
    }
}

/// "on <server> ›": the daemon's own machine and its linked nodes.
struct ServerControl: View {
    let agent: Agent

    var body: some View {
        let chats = NewChats.shared
        let config = chats.config(agent)
        let nodes = chats.nodes[agent.host] ?? []
        let current = chats.node(config)
        Menu {
            ForEach(nodes) { node in
                Button {
                    // Folder cleared, harness and model checked against it.
                    chats.move(agent, to: node.link ?? "")
                } label: {
                    if (node.link ?? "") == config.node {
                        Label(node.online ? node.name : "\(node.name) (offline)", systemImage: "checkmark")
                    } else {
                        Text(node.online ? node.name : "\(node.name) (offline)")
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "desktopcomputer")
                Text("on \(current?.name ?? (config.node.isEmpty ? agent.host : config.node))")
                if current?.online == false {
                    Circle().fill(Theme.Palette.danger).frame(width: 6, height: 6)
                }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle())
        .disabled(nodes.count < 2)
    }
}

/// The draft's settings above its composer: model (with its harness),
/// mode, project tag.
struct NewChatControls: View {
    @Environment(Fleet.self) private var fleet
    let agent: Agent
    @State private var naming = false
    @State private var projectName = ""
    @State private var choosingModel = false

    var body: some View {
        let chats = NewChats.shared
        let config = chats.config(agent)
        let node = chats.node(config)
        let harness = node?.harness(config.harness)
        let modes = harness?.modes ?? (config.harness == nil ? PermissionMode.allCases.map(\.rawValue) : [])
        ScrollView(.horizontal) {
            HStack(spacing: Theme.Space.xs + 2) {
                Button { choosingModel = true } label: {
                    Label {
                        Text(modelLabel(config, harness))
                    } icon: {
                        HarnessMark(kind: config.harness ?? HarnessChoice.claude)
                    }
                }
                .help("Model, and the harness that runs it")
                // A harness with no modes has no chip.
                if !modes.isEmpty {
                Menu {
                    ForEach(modes, id: \.self) { mode in
                        pick(PermissionMode.label(mode), on: (config.mode.isEmpty ? "default" : config.mode) == mode) {
                            chats.setMode(mode == "default" ? "" : mode, for: agent)
                        }
                    }
                } label: {
                    Label(PermissionMode.label(config.mode),
                          systemImage: config.mode == HarnessChoice.bypass ? "lock.open" : "lock.shield")
                }
                .help("Permission mode for this chat")
                }
                Menu {
                    pick("No project", on: config.project.isEmpty) {
                        var next = config; next.project = ""; chats.set(next, for: agent)
                    }
                    ForEach(projects, id: \.self) { name in
                        pick(name, on: config.project == name) {
                            var next = config; next.project = name; chats.set(next, for: agent)
                        }
                    }
                    Button("New project…", systemImage: "plus") { projectName = ""; naming = true }
                } label: {
                    Label(config.project.isEmpty ? "Project" : config.project, systemImage: "tag")
                }
            }
            .menuStyle(.button)
            .buttonStyle(ChipStyle())
            .padding(.horizontal, Theme.Space.lg)
        }
        .scrollIndicators(.hidden)
        .sheet(isPresented: $choosingModel) { ModelPicker(agent: agent) }
        #if DEBUG
        .task {
            // Scripted check: the picker open, for a screenshot.
            guard ProcessInfo.processInfo.environment["TMUX2_TEST_MODEL_PICKER"] != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            choosingModel = true
        }
        #endif
        .alert("Project", isPresented: $naming) {
            TextField("Name", text: $projectName)
            Button("Cancel", role: .cancel) {}
            Button("Tag") {
                var next = chats.config(agent)
                next.project = projectName.trimmingCharacters(in: .whitespaces)
                chats.set(next, for: agent)
            }
        } message: {
            Text("The project this chat is filed under in the list.")
        }
    }

    /// Projects the list already has, by tag.
    private var projects: [String] {
        let source = fleet.sources.first { $0.name == agent.host }
        return Array(Set((source?.agents ?? []).compactMap(\.project).filter { !$0.isEmpty })).sorted()
    }

    private func modelLabel(_ config: NewChats.Config, _ harness: HarnessChoice.Harness?) -> String {
        if config.model.isEmpty {
            if let id = harness?.defaultModel, let label = harness?.models.first(where: { $0.id == id })?.label {
                return label
            }
            return "Default model"
        }
        // A full id (inherited from an agent) reads as its name, "Opus 5.5".
        let label = harness?.models.first { $0.id == config.model }?.label
        if let label, label != config.model { return label }
        return config.harness == nil ? Item.modelName(config.model) : config.model
    }

    @ViewBuilder private func pick(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        if on {
            Button(title, systemImage: "checkmark", action: action)
        } else {
            Button(title, action: action)
        }
    }
}

/// The model, grouped by the harness that runs it: Claude Code's, then
/// OpenCode's (recent first), so choosing a model chooses its harness. A
/// harness the server does not have shows greyed, and says so.
struct ModelPicker: View {
    let agent: Agent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chats = NewChats.shared
        let config = chats.config(agent)
        let node = chats.node(config)
        let server = node?.name ?? (config.node.isEmpty ? agent.host : config.node)
        let groups = node?.choices ?? NewChats.Node(id: "", name: server, link: nil, online: false,
                                                    models: NewChats.aliases, modes: [], folders: [], scratch: false).choices
        NavigationStack {
            List {
                ForEach(groups, id: \.id) { harness in
                    Section {
                        if harness.available {
                            ForEach(harness.models, id: \.id) { model in
                                row(model, harness, on: chosen(model, harness, config))
                            }
                            if harness.models.isEmpty {
                                Text("No models listed").font(.role(.small)).foregroundStyle(Theme.Palette.muted)
                            }
                        } else {
                            Text("Not installed on \(server)")
                                .font(.role(.small))
                                .foregroundStyle(Theme.Palette.faint)
                        }
                    } header: {
                        HStack(spacing: 6) {
                            HarnessMark(kind: harness.id)
                            Text(harness.label)
                        }
                        .opacity(harness.available ? 1 : 0.5)
                    }
                }
            }
            .navigationTitle("Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #else
        .presentationDetents([.large])
        #endif
    }

    private func chosen(_ model: HarnessChoice.Model, _ harness: HarnessChoice.Harness, _ config: NewChats.Config) -> Bool {
        guard (config.harness ?? HarnessChoice.claude) == harness.id else { return false }
        if config.model.isEmpty { return model.id == "default" || model.id == harness.defaultModel }
        return config.model == model.id
    }

    private func row(_ model: HarnessChoice.Model, _ harness: HarnessChoice.Harness, on: Bool) -> some View {
        Button {
            var next = NewChats.shared.config(agent)
            next.harness = harness.id == HarnessChoice.claude ? nil : harness.id
            next.model = model.id == "default" || model.id == harness.defaultModel ? "" : model.id
            if !next.mode.isEmpty, !harness.modes.contains(next.mode) { next.mode = "" }
            NewChats.shared.set(next, for: agent)
            dismiss()
        } label: {
            // A Claude full id reads as its name ("Fable 5.2"), the id under it.
            let title = harness.id == HarnessChoice.claude && model.label == model.id && model.id.hasPrefix("claude-")
                ? Item.modelName(model.id) : model.label
            let plain = title.lowercased() == model.id.lowercased()
            let detail = [plain ? nil : model.id, model.recent ? "recent" : nil].compactMap { $0 }.joined(separator: " · ")
            HStack(spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.role(.ui)).foregroundStyle(Theme.Palette.text)
                    if !detail.isEmpty {
                        Text(detail).font(.role(.small)).foregroundStyle(Theme.Palette.muted).lineLimit(1)
                    }
                }
                Spacer()
                if on { Image(systemName: "checkmark").foregroundStyle(Theme.Palette.link) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// The setting: new Claude Code chats start in the bypass mode the daemon
/// lists. Off: the last used mode, else the daemon's default.
struct SkipPermissionsToggle: View {
    @AppStorage(NewChats.skipKey) private var skip = true

    var body: some View {
        Toggle("New chats skip permission prompts", isOn: $skip)
    }
}

/// T3's compact chip: a capsule with an icon and the current value.
struct ChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.role(.small).weight(.medium))
            .foregroundStyle(Theme.Palette.muted)
            .padding(.horizontal, Theme.pick(10, mac: 6))
            .padding(.vertical, Theme.pick(6, mac: 2))
            .background(Theme.Palette.raised.opacity(configuration.isPressed ? 0.6 : 1), in: Theme.pill)
            .overlay(Theme.pill.stroke(Theme.Palette.border, lineWidth: 1))
            .contentShape(Theme.pill)
    }
}

/// Where the chat works: no folder (first, the default), the chosen
/// machine's recent folders, a typed path, and on the Mac the Finder.
struct FolderPicker: View {
    let agent: Agent
    let source: (any DaemonSource)?
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    #if os(macOS)
    @State private var browsing = false
    #endif

    var body: some View {
        let chats = NewChats.shared
        let config = chats.config(agent)
        let node = chats.node(config)
        NavigationStack {
            List {
                Section {
                    row("No folder", detail: "A scratch folder of its own", icon: "bubble.left", on: config.cwd.isEmpty) {
                        choose("")
                    }
                }
                if let folders = node?.folders, !folders.isEmpty {
                    Section("Recent on \(node?.name ?? agent.host)") {
                        ForEach(folders, id: \.self) { path in
                            row((path as NSString).lastPathComponent, detail: NewChats.short(path),
                                icon: "folder", on: config.cwd == path) { choose(path) }
                        }
                    }
                }
                Section {
                    HStack {
                        TextField("Folder", text: $typed, prompt: Text("~/Code/project"))
                            .font(.role(.code))
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .onSubmit { if !typed.isEmpty { choose(typed) } }
                        Button("Use") { choose(typed) }.disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    #if os(macOS)
                    if config.node.isEmpty, source is LocalDaemon {
                        Button("Choose in Finder…", systemImage: "folder.badge.plus") { browsing = true }
                    }
                    #endif
                } header: {
                    Text("Another folder")
                } footer: {
                    Text("As it is on \(node?.name ?? agent.host); ~ is its home.")
                }
            }
            .navigationTitle("Folder")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            #if os(macOS)
            .fileImporter(isPresented: $browsing, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { choose(url.path(percentEncoded: false)) }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 440)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func choose(_ path: String) {
        var next = NewChats.shared.config(agent)
        next.cwd = path.trimmingCharacters(in: .whitespaces)
        NewChats.shared.set(next, for: agent)
        dismiss()
    }

    private func row(_ title: String, detail: String, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.md) {
                Image(systemName: icon).frame(width: 22).foregroundStyle(Theme.Palette.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.role(.ui)).foregroundStyle(Theme.Palette.text)
                    Text(detail).font(.role(.small)).foregroundStyle(Theme.Palette.muted).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                if on { Image(systemName: "checkmark").foregroundStyle(Theme.Palette.link) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
