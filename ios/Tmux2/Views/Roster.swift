import SwiftUI

/// The tmux picker's order, for agenthubd's rows (`agents/src/view.rs`,
/// `build_nodes` and `band`): projects in the user's saved order
/// (`pick_proj_order`; a project it does not name yet goes in front, most
/// recent first), groups with no live row last; rows inside a project by
/// state band, then unread first, then most recently active.
enum Roster {
    /// The picker's state band, lowest first.
    static func band(_ agent: Agent) -> Int {
        if agent.isEnded { return 3 }
        return switch agent.status {
        case "needs_input": 0
        case "working": 1
        case "waiting": 2
        case "done": 3
        default: 1
        }
    }

    static func sortRows(_ rows: [Agent]) -> [Agent] {
        rows.sorted {
            (band($0), $0.unread ? 0 : 1, -($0.last_active_ms ?? 0))
                < (band($1), $1.unread ? 0 : 1, -($1.last_active_ms ?? 0))
        }
    }

    static func groups(_ rows: [Agent], by key: (Agent) -> String, order: [String])
        -> [(name: String, agents: [Agent])] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let latest = { (agents: [Agent]) in agents.compactMap(\.last_active_ms).max() ?? 0 }
        return Dictionary(grouping: rows, by: key)
            .map { (name: $0.key, agents: sortRows($0.value)) }
            .sorted { left, right in
                let leftLive = left.agents.contains { !$0.isEnded }
                let rightLive = right.agents.contains { !$0.isEnded }
                if leftLive != rightLive { return leftLive }
                switch (rank[left.name], rank[right.name]) {
                case let (l?, r?): return l < r
                case (nil, _?): return true
                case (_?, nil): return false
                case (nil, nil): return latest(left.agents) > latest(right.agents)
                }
            }
    }

    /// The fold key the tmux picker stores in `pick_folds`.
    static func foldKey(_ grouping: Grouping, _ name: String) -> String {
        (grouping == .server ? "srv\u{1}" : "proj\u{1}") + name
    }

    /// `pick_group` and the app's grouping, both ways.
    static func grouping(_ setting: String?) -> Grouping? {
        switch setting {
        case "project": .project
        case "server": .server
        case "flat": .status
        default: nil
        }
    }

    /// Recent is this app's own: tmux has no such view, so it is not shared.
    static func setting(_ grouping: Grouping) -> String? {
        switch grouping {
        case .project: "project"
        case .server: "server"
        case .status: "flat"
        case .recent: nil
        }
    }

    /// Words of the local search: title, slug, project, folder, branch,
    /// link, all of them in any order.
    static func matches(_ agent: Agent, _ query: String) -> Bool {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return true }
        let hay = [agent.title, agent.slug, agent.task, agent.note, agent.group, agent.host, agent.cwd,
                   agent.branch, agent.link]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        return words.allSatisfy { hay.contains($0) }
    }
}

extension Date {
    init(ms: Int64) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}

/// The compact "i" card: where the agent runs and what it is.
struct AgentInfoCard: View {
    @Environment(Fleet.self) private var fleet
    let agent: Agent
    @State private var fresh: Agent?
    @State private var problem: String?

    private var row: Agent { fresh ?? agent }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.title).font(.io(.headline))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                line("Slug", row.slug)
                line("Project", row.project.map { name in row.project_source.map { "\(name)  (\($0))" } ?? name })
                line("Folder", row.scratch == true ? nil : row.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath })
                line("Branch", row.branch ?? row.git_branch)
                line("Model", row.model.map(Item.modelName))
                line("Mode", row.permission_mode)
                line("State", row.isEnded ? "ended (\(row.reason ?? "?"))" : row.statusLabel)
                line("Runs on", row.link.map { "\($0) (linked)" } ?? "this Mac")
                line("Fork of", row.forked_from.map { from in
                    fleet.agents.first { $0.id == from.agent }.map(\.title) ?? from.agent })
                line("Kind", [row.owned == true ? "owned" : "terminal", row.kind].compactMap { $0 }.joined(separator: " "))
                line("Tmux", row.workspace.map { [$0.session, $0.window, $0.pane].compactMap { $0 }.joined(separator: " · ") })
                line("Can", row.can.map { $0.isEmpty ? "nothing now" : $0.joined(separator: ", ") })
                line(HarnessChoice.name(row.harnessID), row.harness_version)
                line("Started", row.started_ms.map { Date(ms: $0).formatted(date: .abbreviated, time: .shortened) })
                line("Title from", row.title_source)
                line("Id", row.id)
            }
            .font(.code(.caption))
            if let problem {
                Text(problem).font(.io(.caption)).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(minWidth: 320, maxWidth: 460, alignment: .leading)
        .textSelection(.enabled)
        .task {
            // `get`: the current row, ended or live, from its own node.
            do {
                fresh = try await fleet.daemon?.get(agent.ref) ?? agent
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func line(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary)
                Text(value).lineLimit(2).truncationMode(.middle)
            }
        }
    }
}

/// A project header's card: its folders, branches, models and machines.
struct GroupInfoCard: View {
    let name: String
    let agents: [Agent]

    private func distinct(_ values: [String?]) -> String {
        var seen: [String] = []
        for value in values.compactMap({ $0 }) where !seen.contains(value) { seen.append(value) }
        return seen.isEmpty ? "–" : seen.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.io(.headline))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow { Text("Agents").foregroundStyle(.secondary); Text(tally) }
                GridRow {
                    Text("Folders").foregroundStyle(.secondary)
                    Text(distinct(agents.map { $0.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } }))
                }
                GridRow { Text("Branches").foregroundStyle(.secondary); Text(distinct(agents.map { $0.branch })) }
                GridRow { Text("Models").foregroundStyle(.secondary); Text(distinct(agents.map { $0.model.map(Item.modelName) })) }
                GridRow { Text("Machines").foregroundStyle(.secondary); Text(distinct(agents.map { $0.link ?? "this Mac" })) }
            }
            .font(.code(.caption))
        }
        .padding(14)
        .frame(minWidth: 300, maxWidth: 460, alignment: .leading)
        .textSelection(.enabled)
    }

    private var tally: String {
        let live = agents.filter { !$0.isEnded }
        let count = { (status: String) in live.filter { $0.status == status }.count }
        return "\(count("working")) working · \(count("needs_input")) need input · \(count("waiting")) idle"
            + (live.count < agents.count ? " · \(agents.count - live.count) ended" : "")
    }
}

/// Rename or set the project of an agent (`act rename` / `act project`).
/// Empty clears the user's name or tag.
struct FactSheet: View {
    enum Fact: String, Identifiable {
        case rename = "Rename"
        case project = "Set project"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    let fact: Fact
    let agent: Agent
    let projects: [String]
    let apply: (String) async throws -> Void

    @State private var value = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField(fact == .rename ? "Name" : "Project", text: $value,
                          prompt: Text(fact == .rename ? agent.title : (agent.project ?? "")))
                if fact == .project, !projects.isEmpty {
                    Picker("Existing", selection: $value) {
                        Text("–").tag("")
                        ForEach(projects, id: \.self) { Text($0).tag($0) }
                    }
                }
                Text("Empty clears it: the name falls back to Claude's title, the project to the folder.")
                    .font(.io(.caption)).foregroundStyle(.secondary)
                if let problem {
                    Text(problem).font(.io(.footnote)).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("\(fact.rawValue): \(agent.title)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            do {
                                try await apply(value.trimmingCharacters(in: .whitespaces))
                                dismiss()
                            } catch {
                                problem = error.localizedDescription
                            }
                        }
                    }
                }
            }
            .onAppear {
                value = fact == .rename ? (agent.user_name ?? "") : (agent.project_source == "tag" ? agent.project ?? "" : "")
            }
        }
        .frame(minWidth: 420, minHeight: 220)
    }
}

/// The conversations `search` found: one line per agent, its snippet
/// under it.
struct SearchHitRow: View {
    let hit: LocalDaemon.SearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Image(systemName: hit.live ? "text.bubble" : "clock.arrow.circlepath")
                    .foregroundStyle(.secondary)
                Text(hit.name).font(.io(.subheadline).weight(.semibold)).lineLimit(1)
                Spacer()
                if let ms = hit.lastActive {
                    Text(AgentRow.ago(Date(ms: ms))).font(.io(.caption2)).foregroundStyle(.secondary)
                }
            }
            Text(hit.snippet).font(.io(.caption)).foregroundStyle(.secondary).lineLimit(3)
        }
    }
}
