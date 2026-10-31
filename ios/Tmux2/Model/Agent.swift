import Foundation

/// One row of `agents/list`, tagged with the host it came from.
struct Agent: Identifiable, Decodable, Hashable {
    var id: String
    var kind: String?
    var status: String?
    var name: String?
    var user_name: String?
    var task: String?
    var note: String?
    var session: String?
    var cwd: String?
    var git_branch: String?
    var model: String?
    var project: String?
    var transcript_path: String?
    var last_active_ms: Int64?
    var ended_ms: Int64?
    var host: String = ""

    enum CodingKeys: String, CodingKey {
        case id, kind, status, name, user_name, task, note, session, cwd
        case git_branch, model, project, transcript_path, last_active_ms, ended_ms
    }

    var title: String { user_name ?? name ?? shortID }
    var shortID: String { String(id.split(separator: ":").last?.prefix(8) ?? "") }

    /// The same order the picker uses: an explicit tag, then the session,
    /// then the directory.
    var group: String {
        if let project, !project.isEmpty { return project }
        if let session, !session.isEmpty { return session }
        return cwd.map { ($0 as NSString).lastPathComponent } ?? "Other"
    }

    /// The rank a row sorts by: what wants you first.
    var urgency: Int {
        switch status {
        case "needs_input": 0
        case "working": 1
        case "waiting": 2
        default: 3
        }
    }

    var statusLabel: String {
        switch status {
        case "needs_input": "Needs input"
        case "working": "Working"
        case "waiting": "Idle"
        case "done": "Done"
        default: status ?? "Unknown"
        }
    }
}

struct AgentList: Decodable {
    var agents: [Agent]
}
