import SwiftUI

struct AgentsView: View {
    @Environment(Fleet.self) private var fleet
    @State private var query = ""
    @State private var showHosts = false
    @State private var path: [Agent] = []

    /// Everything here runs on the phone: filter, sort and group never
    /// touch the network.
    private var groups: [(name: String, agents: [Agent])] {
        let words = query.lowercased().split(separator: " ")
        let rows = fleet.agents.filter { agent in
            let hay = [agent.title, agent.task, agent.note, agent.group, agent.host, agent.cwd]
                .compactMap { $0 }.joined(separator: " ").lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        return Dictionary(grouping: rows, by: \.group)
            .map { name, agents in
                (name, agents.sorted {
                    ($0.urgency, -($0.last_active_ms ?? 0)) < ($1.urgency, -($1.last_active_ms ?? 0))
                })
            }
            .sorted {
                let left = $0.agents[0], right = $1.agents[0]
                return (left.urgency, $0.name) < (right.urgency, $1.name)
            }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                HostStrip()
                ForEach(groups, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.agents) { agent in
                            NavigationLink(value: agent) { AgentRow(agent: agent) }
                        }
                    }
                }
            }
            .overlay {
                if fleet.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No hosts", systemImage: "server.rack")
                    } description: {
                        Text("Add a server running tmux2.")
                    } actions: {
                        Button("Add host") { showHosts = true }
                    }
                } else if groups.isEmpty && !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Agents")
            .navigationDestination(for: Agent.self) { SessionView(agent: $0) }
            .searchable(text: $query)
            .refreshable { await fleet.reload() }
            .toolbar {
                Button("Hosts", systemImage: "server.rack") { showHosts = true }
            }
            .sheet(isPresented: $showHosts) { HostsView() }
            #if DEBUG
            .onChange(of: fleet.agents.count, initial: true) {
                if ProcessInfo.processInfo.environment["TMUX2_TEST_OPEN"] != nil, path.isEmpty,
                   let first = fleet.agents.first {
                    path = [first]
                }
            }
            #endif
        }
    }
}

/// A host that is not up says so: a dead link must not look like an empty
/// list.
private struct HostStrip: View {
    @Environment(Fleet.self) private var fleet

    var body: some View {
        ForEach(fleet.links.filter { $0.state != .online }) { link in
            switch link.state {
            case .failed(let why):
                Label("\(link.host.name): \(why)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.footnote)
            case .connecting:
                Label("Connecting to \(link.host.name)", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            default:
                Label("\(link.host.name) offline", systemImage: "wifi.slash")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }
        }
    }
}

struct AgentRow: View {
    @Environment(Fleet.self) private var fleet
    let agent: Agent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(agent.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if let ms = agent.last_active_ms {
                        Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let line = agent.task ?? agent.note {
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Text(agent.statusLabel + (fleet.links.count > 1 ? " · \(agent.host)" : ""))
                    .font(.caption2)
                    .foregroundStyle(agent.status == "needs_input" ? .orange : .secondary)
            }
        }
    }

    private var color: Color {
        switch agent.status {
        case "needs_input": .orange
        case "working": .green
        case "waiting": .blue
        default: .gray
        }
    }
}
