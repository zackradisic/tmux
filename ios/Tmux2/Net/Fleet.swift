import Foundation
import Observation

/// Every source at once, and the merged view of their agents. On iOS the
/// sources are the ssh hosts; on the Mac, this machine's agenthubd.
@MainActor @Observable
final class Fleet {
    private(set) var hosts: [Host]
    private(set) var links: [HostLink] = []
    /// The daemon the views' daemon features use: the Mac's local one, or
    /// on iOS the first agenthub host that is online (else the first), so
    /// one host down does not take the list and the chats with it.
    var daemon: (any DaemonSource)? {
        #if os(macOS)
        return local
        #else
        return remotes.first { $0.state == .online } ?? remotes.first
        #endif
    }
    private var local: (any DaemonSource)?
    /// iOS: the agenthub hosts, the first of them also `daemon`.
    private(set) var remotes: [RemoteDaemon] = []
    /// The New agent sheet, asked for by Cmd-N.
    var composingNewAgent = false

    init() {
        #if os(macOS)
        // The Mac app is the local daemon's client; its ssh hosts are not
        // offered (the code stays, the phone uses it).
        hosts = []
        local = LocalDaemon()
        #else
        hosts = HostStore.load()
        #endif
        #if DEBUG
        if let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_HOST"],
           let data = spec.data(using: .utf8),
           let host = try? JSONDecoder().decode(Host.self, from: data) {
            hosts = [host]
        }
        // Lets `devicectl device copy from` fetch the key over USB.
        // Not for the graph's scripted checks: a rebuilt Mac binary's keychain
        // read waits on a permission prompt.
        // iOS only: the Mac app is not sandboxed, its Documents is the owner's.
        #if os(iOS)
        let writesKey = true
        #else
        let writesKey = false
        #endif
        if writesKey, ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH"] == nil,
           let line = try? Keys.publicLine(),
           let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? line.write(to: folder.appending(path: "public-key.txt"), atomically: true, encoding: .utf8)
        }
        #endif
        rebuild()
    }

    private func rebuild() {
        links.forEach { $0.disconnect() }
        remotes.forEach { $0.disconnect() }
        let jumps = { (host: Host) in host.jump.flatMap { name in self.hosts.first { $0.name == name } }.map { [$0] } ?? [] }
        links = hosts.filter { $0.kind == .tmux2 }.map { HostLink(host: $0, jumps: jumps($0)) }
        remotes = hosts.filter { $0.kind == .agenthub }.map { RemoteDaemon(host: $0, jumps: jumps($0)) }
        #if os(iOS)
        // Files on a linked node come straight from it when one of these
        // hosts turns out to be that node (`MediaRoutes`).
        MediaRoutes.shared.closeAll()
        let relay = remotes.first?.host.id
        let direct = hosts.filter { $0.id != relay && $0.jump == nil && !$0.address.isEmpty }
        MediaRoutes.shared.dials = { _, link in Self.directDials(direct, link: link) }
        #endif
    }

    /// Every host as a way to reach a node's daemon directly, the one named
    /// like the node's link first. A legacy tmux2 host runs `agenthub link`
    /// for this (its own command is the tmux adapter).
    nonisolated static func directDials(_ hosts: [Host], link: String?) -> [DirectDial] {
        let link = link?.lowercased() ?? ""
        let named = { (host: Host) in
            !link.isEmpty && (host.name.lowercased() == link || host.address.lowercased() == link)
        }
        return (hosts.filter(named) + hosts.filter { !named($0) }).map { host in
            var host = host
            if host.kind != .agenthub { host.command = Host.Kind.agenthub.defaultCommand }
            let dial = host
            return DirectDial(key: dial.id.uuidString, name: link.isEmpty ? dial.name : link) {
                SSHLine(host: dial, jumps: [])
            }
        }
    }

    func save(_ list: [Host]) {
        hosts = list
        HostStore.save(list)
        rebuild()
        connectAll()
    }

    /// Everything agents come from, the daemon first.
    var sources: [any AgentSource] {
        #if os(macOS)
        return (local.map { [$0] } ?? []) + links
        #else
        let first = daemon.map { [$0 as any AgentSource] } ?? []
        return first + remotes.filter { $0 !== (daemon as? RemoteDaemon) } + links
        #endif
    }

    func connectAll() {
        sources.forEach { $0.connect() }
    }

    /// Back in the foreground: ssh links check they are still alive and
    /// start over if not; the rest connect as usual.
    func wakeAll() {
        // A direct file connection may have died silently while suspended:
        // the next read dials afresh rather than wait on it.
        MediaRoutes.shared.closeAll()
        for source in sources {
            if let remote = source as? RemoteDaemon { remote.wake() } else { source.connect() }
        }
    }

    func disconnectAll() {
        sources.forEach { $0.disconnect() }
        MediaRoutes.shared.closeAll()
    }

    func reload() async {
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { @MainActor in try? await source.reload() }
            }
        }
    }

    /// The daemon's rows as it sends them (ended ones only when asked
    /// for); ssh hosts' live rows.
    var agents: [Agent] {
        #if DEBUG
        if ListChurn.on { return ListChurn.shared.rows }
        #endif
        // The daemon's rows first; another host adds the agents it alone
        // has (a node the daemon is not linked to, or the daemon down).
        let primary = daemon as? RemoteDaemon
        var rows = daemon?.agents ?? []
        var have = Set(rows.map(\.ref))
        for remote in remotes where remote !== primary {
            for agent in remote.agents where have.insert(agent.ref).inserted { rows.append(agent) }
        }
        return rows + links.flatMap(\.agents).filter { $0.ended_ms == nil }
    }

    /// Where an agent's requests go: straight to the host that runs it when
    /// the phone reaches that host itself and it is up, else the host its
    /// row came from. A row the first host listed for a linked node (a
    /// replica showing the home Mac's agents) otherwise sent everything
    /// through that host, so a sleeping MacBook held up messages to agents
    /// that were not on it.
    func source(for agent: Agent) -> (any AgentSource)? {
        #if os(iOS)
        if let owner = owner(of: agent) { return owner }
        #endif
        return sources.first { $0.name == agent.host }
    }

    #if os(iOS)
    /// The online host whose daemon is the agent's node and lists it.
    private func owner(of agent: Agent) -> RemoteDaemon? {
        guard let node = agent.node else { return nil }
        return remotes.first { remote in
            remote.node == node && remote.state == .online && remote.agents.contains { $0.ref == agent.ref }
        }
    }
    #endif

    /// The agent's current row, which moves as the list refreshes.
    func current(_ agent: Agent) -> Agent {
        source(for: agent)?.agents.first { $0.ref == agent.ref } ?? agent
    }
}
