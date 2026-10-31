import Foundation
import Observation

/// Every host at once, and the merged view of their agents.
@MainActor @Observable
final class Fleet {
    private(set) var hosts: [Host]
    private(set) var links: [HostLink] = []

    init() {
        hosts = HostStore.load()
        #if DEBUG
        if let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_HOST"],
           let data = spec.data(using: .utf8),
           let host = try? JSONDecoder().decode(Host.self, from: data) {
            hosts = [host]
        }
        #endif
        rebuild()
    }

    private func rebuild() {
        links.forEach { $0.disconnect() }
        links = hosts.map { host in
            let jumps = host.jump.flatMap { name in hosts.first { $0.name == name } }
            return HostLink(host: host, jumps: jumps.map { [$0] } ?? [])
        }
    }

    func save(_ list: [Host]) {
        hosts = list
        HostStore.save(list)
        rebuild()
        connectAll()
    }

    func connectAll() {
        links.forEach { $0.connect() }
    }

    func disconnectAll() {
        links.forEach { $0.disconnect() }
    }

    func reload() async {
        await withTaskGroup(of: Void.self) { group in
            for link in links {
                group.addTask { try? await link.reload() }
            }
        }
    }

    var agents: [Agent] { links.flatMap(\.agents).filter { $0.ended_ms == nil } }

    func link(for agent: Agent) -> HostLink? {
        links.first { $0.host.name == agent.host }
    }

    /// The agent's current row, which moves as the list refreshes.
    func current(_ agent: Agent) -> Agent {
        link(for: agent)?.agents.first { $0.id == agent.id } ?? agent
    }
}
