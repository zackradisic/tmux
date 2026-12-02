import Foundation

/// A server the app connects to directly, over ssh. `command` runs there:
/// for an `agenthub` host, `agenthub link`, a stdio pipe to that host's
/// daemon (it starts the daemon if need be); for a `tmux2` host, the
/// legacy JSON line adapter tied to the tmux fork. `jump` is another
/// host's name.
struct Host: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case agenthub
        case tmux2

        var title: String {
            switch self {
            case .agenthub: "agenthub daemon"
            case .tmux2: "tmux2 adapter (legacy)"
            }
        }

        /// A full path: a non-interactive ssh command does not read the
        /// login profile, so `~/.local/bin` is often not on its PATH.
        var defaultCommand: String {
            switch self {
            case .agenthub: "~/.local/bin/agenthub link"
            case .tmux2: "~/.local/bin/tmux2-app ~/.local/share/tmux2/bin/tmux -L tmux2"
            }
        }
    }

    var id = UUID()
    var name = ""
    var address = ""
    var port = 22
    var user = ""
    var jump: String?
    var kind = Kind.agenthub
    var command = Kind.agenthub.defaultCommand

    init(id: UUID = UUID(), name: String = "", address: String = "", port: Int = 22, user: String = "",
         jump: String? = nil, kind: Kind = .agenthub, command: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.port = port
        self.user = user
        self.jump = jump
        self.kind = kind
        self.command = command ?? kind.defaultCommand
    }

    /// Hosts saved before there was a kind are the tmux2 adapter's.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try c.decodeIfPresent(String.self, forKey: .address) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        jump = try c.decodeIfPresent(String.self, forKey: .jump)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .tmux2
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? kind.defaultCommand
    }
}

enum HostStore {
    private static let key = "hosts"
    private static let seededKey = "hostsSeeded"
    /// Once: this MacBook's entry moves to its daemon.
    private static let agenthubKey = "hostsAgenthub1"
    /// Once: every legacy tmux2 host moves to its agenthub daemon (tmux2
    /// is gone from every machine).
    private static let allAgenthubKey = "hostsAgenthub2"
    /// Once: the home Mac first, this MacBook second (re-added if it was
    /// removed), so the list does not hang on a MacBook that is away.
    private static let homeFirstKey = "hostsHomeFirst1"
    private static let homeAddress = "100.92.81.34"
    private static let macAddress = "100.85.119.5"

    /// The hosts the app starts with. This MacBook runs agenthubd as a
    /// replica, so it also shows the boxes linked to it. The home Mac has
    /// no daemon yet and no Homebrew: its tmux runs through the `tmux2`
    /// wrapper, which finds the bundled libevent.
    private static let seeds = [
        Host(name: "mac", address: macAddress, user: "zackradisic", kind: .agenthub),
        Host(name: "home", address: "100.92.81.34", user: "zack", kind: .agenthub),
    ]

    static func load() -> [Host] {
        var hosts: [Host] = []
        if let data = UserDefaults.standard.data(forKey: key) {
            hosts = (try? JSONDecoder().decode([Host].self, from: data)) ?? []
        }
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: seededKey) {
            // Once: the seeds go first, and a host already kept at a seed's
            // address stays as it is (its name keys the recent list).
            let first = seeds.map { seed in hosts.first { $0.address == seed.address } ?? seed }
            let rest = hosts.filter { host in !seeds.contains { $0.address == host.address } }
            hosts = first + rest
            defaults.set(true, forKey: seededKey)
        }
        if !defaults.bool(forKey: agenthubKey) {
            hosts = migrated(hosts)
            defaults.set(true, forKey: agenthubKey)
        }
        if !defaults.bool(forKey: allAgenthubKey) {
            hosts = allAgenthub(hosts)
            defaults.set(true, forKey: allAgenthubKey)
        }
        if !defaults.bool(forKey: homeFirstKey) {
            hosts = homeFirst(hosts)
            defaults.set(true, forKey: homeFirstKey)
        }
        save(hosts)
        return hosts
    }

    /// This MacBook's saved entry becomes its daemon's (same id, name,
    /// address and user) and goes first; every other host stays as it was.
    static func migrated(_ hosts: [Host]) -> [Host] {
        var hosts = hosts
        if let at = hosts.firstIndex(where: { $0.address == macAddress }) {
            var mac = hosts.remove(at: at)
            if mac.kind != .agenthub {
                mac.kind = .agenthub
                mac.command = Host.Kind.agenthub.defaultCommand
            }
            hosts.insert(mac, at: 0)
        } else {
            hosts.insert(seeds[0], at: 0)
        }
        return hosts
    }

    /// Every tmux2 host becomes an agenthub one (same id, name, address,
    /// user and jump; the command becomes `agenthub link`).
    static func allAgenthub(_ hosts: [Host]) -> [Host] {
        hosts.map { host in
            guard host.kind == .tmux2 else { return host }
            var h = host
            h.kind = .agenthub
            h.command = Host.Kind.agenthub.defaultCommand
            return h
        }
    }

    /// The home Mac's entry first (kept as it is, else the seed), this
    /// MacBook's second (kept, else the seed), every other host after.
    static func homeFirst(_ hosts: [Host]) -> [Host] {
        let home = hosts.first { $0.address == homeAddress } ?? seeds[1]
        let mac = hosts.first { $0.address == macAddress } ?? seeds[0]
        let rest = hosts.filter { $0.address != homeAddress && $0.address != macAddress }
        return [home, mac] + rest
    }

    static func save(_ hosts: [Host]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(hosts), forKey: key)
    }
}
