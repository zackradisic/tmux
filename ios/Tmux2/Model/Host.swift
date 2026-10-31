import Foundation

/// A server the app connects to directly. `command` runs over ssh and is
/// the JSON line adapter; jump is another host's name.
struct Host: Identifiable, Codable, Hashable {
    var id = UUID()
    var name = ""
    var address = ""
    var port = 22
    var user = ""
    var jump: String?
    var command = "~/.local/bin/tmux2-app ~/.local/share/tmux2/bin/tmux -L tmux2"
}

enum HostStore {
    private static let key = "hosts"

    static func load() -> [Host] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Host].self, from: data)) ?? []
    }

    static func save(_ hosts: [Host]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(hosts), forKey: key)
    }
}
