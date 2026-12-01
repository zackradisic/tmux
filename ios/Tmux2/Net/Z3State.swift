import Foundation
import Observation

/// Desktop z3's list state (project order, folds, grouping, sort) read from
/// its `~/z3/state.toml` on the daemon's own node, the Mac, through the
/// daemon's `file` op (PROTOCOL.md "Files": `~` is that node's home; a
/// frontend on the daemon may read any file its user can). Read only: z3
/// rewrites the whole file from memory, so a write here would be lost or
/// would clobber z3's.
///
/// The last good read is kept on the phone, so the list keeps its order
/// offline. With no state.toml on the Mac (`absent`), the list falls back
/// to the tmux picker's `pick_proj_order` and `pick_folds`.
///
/// Folding a project on the phone is the phone's own: an overlay on z3's
/// folds, dropped for a project when z3's own fold of it changes (the
/// latest choice wins).
@MainActor @Observable final class Z3State {
    static let shared = Z3State()

    static let path = "~/z3/state.toml"

    /// z3's list state as last read; nil before the first read, or when the
    /// Mac has no state.toml.
    private(set) var list: Z3ListState?
    /// The Mac answered that there is no state.toml.
    private(set) var absent = false
    private(set) var readAt: Date?
    private(set) var problem: String?
    /// Phone-only folds: project name to folded.
    private(set) var overlay: [String: Bool] = [:]

    @ObservationIgnored private var lastTry: Date?
    @ObservationIgnored private var running = false
    private static let listKey = "z3.state.list"
    private static let absentKey = "z3.state.absent"
    private static let overlayKey = "z3.state.foldOverlay"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.listKey) {
            list = try? JSONDecoder().decode(Z3ListState.self, from: data)
        }
        absent = defaults.bool(forKey: Self.absentKey)
        if let data = defaults.data(forKey: Self.overlayKey) {
            overlay = (try? JSONDecoder().decode([String: Bool].self, from: data)) ?? [:]
        }
    }

    /// Read state.toml again. `force` (a pull, the app coming forward)
    /// skips the 5 s guard that keeps overlapping triggers to one read.
    func refresh(_ daemon: (any DaemonSource)?, force: Bool = false) async {
        guard let daemon, daemon.state == .online, !running else { return }
        if !force, let lastTry, Date().timeIntervalSince(lastTry) < 5 { return }
        // `file` is a per-agent op: any row of the daemon's own node routes
        // it there (a linked node's copy would read that node's home).
        let own = daemon.agents.filter { $0.link == nil && ($0.node == nil || $0.node == daemon.node) }
        guard let agent = own.first(where: { !$0.isEnded }) ?? own.first else { return }
        running = true
        lastTry = Date()
        defer { running = false }
        var body = agent.ref.body("file")
        body["path"] = Self.path
        body["offset"] = 0
        body["len"] = 1 << 20
        do {
            let reply = try await daemon.call(body, label: "z3 state", seconds: 20) as? [String: Any]
            guard let reply,
                  let data = reply["data"] as? Data ?? (reply["data"] as? String).flatMap({ Data(base64Encoded: $0) })
            else { throw Z3StateError.badReply }
            adopt(Z3ListState.parse(String(decoding: data, as: UTF8.self)))
        } catch {
            let text = error.localizedDescription
            if text.contains("not_found") {
                list = nil
                absent = true
                problem = nil
                save()
            } else {
                // Kept as it was: offline, a refused read, a daemon without `file`.
                problem = text
            }
        }
    }

    private func adopt(_ next: Z3ListState) {
        if let list {
            // z3 changed a project's fold: its own choice wins over the phone's.
            let changed = Set(list.folds).symmetricDifference(next.folds)
            for name in changed { overlay[name] = nil }
        }
        list = next
        absent = false
        problem = nil
        readAt = Date()
        save()
    }

    /// Folded on the phone: its own toggle, else z3's.
    func folded(_ name: String) -> Bool {
        overlay[name] ?? list?.folds.contains(name) ?? false
    }

    func toggle(_ name: String) {
        let next = !folded(name)
        // Back to z3's state: no overlay left for it.
        overlay[name] = next == (list?.folds.contains(name) ?? false) ? nil : next
        save()
    }

    private func save() {
        let defaults = UserDefaults.standard
        if let list, let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.listKey)
        } else {
            defaults.removeObject(forKey: Self.listKey)
        }
        defaults.set(absent, forKey: Self.absentKey)
        if let data = try? JSONEncoder().encode(overlay) { defaults.set(data, forKey: Self.overlayKey) }
    }
}

enum Z3StateError: LocalizedError {
    case badReply
    var errorDescription: String? { "Bad reply to the state.toml read" }
}
