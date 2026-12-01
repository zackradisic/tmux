import Foundation

/// The desktop z3's list order (`~/Code/z3/src/listnav.rs`, `ListNav::groups`),
/// so the phone shows projects and rows as the Mac does:
///
/// - A group is the row's `project` ("(no project)" when it has none).
/// - Projects: those with no live row (every row done or ended) last; then the
///   position in z3's `proj_order` (a name it does not list goes after every
///   listed one); then first seen, over every row the daemon sent in its
///   order, archived ones too, so archiving a project's first row does not move it.
/// - Other groupings (server): live groups first, then latest activity, then name.
/// - Rows: by state (needs input, working, idle, done) under `attention`,
///   by title (lower-cased) under `title`, nothing first under `recent`;
///   then most recently active, then id, then node.
/// - Header tally: rows needing the user (needs input, or a pending
///   permission or question) and rows working.
enum ListOrder {
    enum Sort: String {
        case attention, recent, title
    }

    struct Group {
        var name: String
        /// Every row of the group the list holds (folded or not).
        var agents: [Agent]
        /// The rows the search lets through (all with no search).
        var shown: [Agent]
        var needs: Int
        var working: Int
        var live: Bool
    }

    /// z3's project of a row (`live.rs`, `parse_agent`).
    static func project(_ agent: Agent) -> String {
        let name = agent.project?.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? "(no project)" : name
    }

    /// z3's `Status::parse` rank: needs input 0, working 1, waiting (and
    /// anything unknown) 2, done/ended 3.
    static func rank(_ agent: Agent) -> Int {
        if agent.isEnded { return 3 }
        return switch agent.status {
        case "needs_input": 0
        case "working": 1
        case "done", "ended", "gone": 3
        default: 2
        }
    }

    /// z3's `attention`: needs input, or a permission or question pending
    /// (not while its link is down: z3 shows that instead).
    static func needs(_ agent: Agent) -> Bool {
        !agent.isEnded && (agent.status == "needs_input" || (agent.request != nil && !agent.isLinkDown))
    }

    static func rowsBefore(_ a: Agent, _ b: Agent, sort: Sort) -> Bool {
        switch sort {
        case .attention:
            let (x, y) = (rank(a), rank(b))
            if x != y { return x < y }
        case .title:
            let (x, y) = (a.title.lowercased(), b.title.lowercased())
            if x != y { return x < y }
        case .recent:
            break
        }
        let (x, y) = (a.last_active_ms ?? 0, b.last_active_ms ?? 0)
        if x != y { return x > y }
        if a.id != b.id { return a.id < b.id }
        return (a.node ?? "") < (b.node ?? "")
    }

    /// - all: every row the daemon sent, in its order (first-seen comes from it).
    /// - listed: whether a row is in the list at all (z3: not archived).
    /// - shown: the search; with one, groups with no match are dropped.
    /// - order: z3's `proj_order` for project grouping; nil for the
    ///   live-then-latest order of the other groupings.
    static func groups(_ all: [Agent], listed: (Agent) -> Bool, shown: ((Agent) -> Bool)? = nil,
                       by key: (Agent) -> String = project, order: [String]?, sort: Sort) -> [Group] {
        var groups: [Group] = []
        var at: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        for agent in all {
            let name = key(agent)
            if firstSeen[name] == nil { firstSeen[name] = firstSeen.count }
            guard listed(agent) else { continue }
            if at[name] == nil {
                at[name] = groups.count
                groups.append(Group(name: name, agents: [], shown: [], needs: 0, working: 0, live: false))
            }
            let g = at[name]!
            groups[g].agents.append(agent)
            if needs(agent) { groups[g].needs += 1 }
            if !agent.isEnded, agent.status == "working" { groups[g].working += 1 }
            if rank(agent) != 3 { groups[g].live = true }
        }
        for g in groups.indices {
            groups[g].agents.sort { rowsBefore($0, $1, sort: sort) }
            groups[g].shown = shown.map { test in groups[g].agents.filter(test) } ?? groups[g].agents
        }
        if let order {
            let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            groups.sort { x, y in
                let a = (x.live ? 0 : 1, place[x.name] ?? Int.max, firstSeen[x.name] ?? 0)
                let b = (y.live ? 0 : 1, place[y.name] ?? Int.max, firstSeen[y.name] ?? 0)
                return a < b
            }
        } else {
            let latest = { (g: Group) in g.agents.compactMap(\.last_active_ms).max() ?? 0 }
            groups.sort { x, y in
                if x.live != y.live { return x.live }
                let (a, b) = (latest(x), latest(y))
                if a != b { return a > b }
                return x.name < y.name
            }
        }
        if shown != nil { groups.removeAll { $0.shown.isEmpty } }
        return groups
    }
}

/// The keys of z3's `~/z3/state.toml` the list follows (`settings.rs`):
/// `proj_order`, `folds`, `list_group`, `list_sort`. z3 writes that file
/// from memory whenever it saves, so the phone only ever reads it.
struct Z3ListState: Codable, Equatable {
    var projOrder: [String] = []
    var folds: [String] = []
    var listGroup: String?
    var listSort: String?

    var sort: ListOrder.Sort { listSort.flatMap { ListOrder.Sort(rawValue: $0.trimmingCharacters(in: .whitespaces)) } ?? .attention }

    /// Defensive: a key of the wrong type, or a file that is not TOML,
    /// leaves that key at its default.
    static func parse(_ text: String) -> Z3ListState {
        let values = TopLevelToml.values(text)
        func strings(_ key: String) -> [String] {
            if case .strings(let list)? = values[key] { return list }
            return []
        }
        func string(_ key: String) -> String? {
            if case .string(let value)? = values[key] { return value }
            return nil
        }
        return Z3ListState(projOrder: strings("proj_order"), folds: strings("folds"),
                           listGroup: string("list_group"), listSort: string("list_sort"))
    }
}

/// Just enough TOML for z3's state file: the top-level `key = value` lines
/// (before any `[table]`), with strings and arrays of strings read and
/// everything else skipped. Arrays may span lines and carry comments.
enum TopLevelToml {
    enum Value: Equatable {
        case string(String)
        case strings([String])
        case other
    }

    static func values(_ text: String) -> [String: Value] {
        var s = Scan(Array(text.unicodeScalars))
        var out: [String: Value] = [:]
        while !s.done {
            s.skipBlank(newlines: true)
            guard let c = s.peek else { break }
            if c == "#" { s.skipLine(); continue }
            // A table: z3's keys are all above the first one.
            if c == "[" { break }
            let key = s.key()
            s.skipBlank(newlines: false)
            guard let key, s.peek == "=" else { s.skipLine(); continue }
            s.next()
            s.skipBlank(newlines: false)
            let value = s.value()
            if out[key] == nil { out[key] = value }
            s.skipLine()
        }
        return out
    }

    private struct Scan {
        let c: [Unicode.Scalar]
        var i = 0
        init(_ c: [Unicode.Scalar]) { self.c = c }
        var done: Bool { i >= c.count }
        var peek: Unicode.Scalar? { i < c.count ? c[i] : nil }
        mutating func next() { i += 1 }

        mutating func skipBlank(newlines: Bool) {
            while let p = peek, p == " " || p == "\t" || (newlines && (p == "\n" || p == "\r")) { i += 1 }
        }

        mutating func skipLine() {
            while let p = peek, p != "\n" { i += 1 }
            if peek == "\n" { i += 1 }
        }

        /// A bare or quoted key; nil for anything else on the line.
        mutating func key() -> String? {
            if peek == "\"" || peek == "'" { return quoted() }
            var key = ""
            while let p = peek, p.properties.isAlphabetic || ("0"..."9").contains(p) || p == "_" || p == "-" {
                key.unicodeScalars.append(p)
                i += 1
            }
            return key.isEmpty ? nil : key
        }

        mutating func value() -> TopLevelToml.Value {
            switch peek {
            case "\"", "'":
                return quoted().map { .string($0) } ?? .other
            case "[":
                return array()
            default:
                return .other
            }
        }

        /// `[ "a", "b", ]`, across lines; any element that is not a string
        /// makes the whole array `.other` (it is still skipped whole).
        mutating func array() -> TopLevelToml.Value {
            i += 1
            var list: [String] = []
            var plain = true
            while let p = peek {
                switch p {
                case " ", "\t", "\n", "\r", ",":
                    i += 1
                case "#":
                    while let q = peek, q != "\n" { i += 1 }
                case "]":
                    i += 1
                    return plain ? .strings(list) : .other
                case "\"", "'":
                    if let text = quoted() { list.append(text) } else { return .other }
                case "[":
                    plain = false
                    _ = array()
                default:
                    plain = false
                    while let q = peek, q != ",", q != "]", q != "\n" { i += 1 }
                }
            }
            return .other
        }

        /// A basic ("…", with escapes) or literal ('…') one-line string.
        mutating func quoted() -> String? {
            guard let quote = peek else { return nil }
            i += 1
            var out = ""
            while let p = peek {
                i += 1
                if p == quote { return out }
                if p == "\n" { return nil }
                if p == "\\", quote == "\"", let e = peek {
                    i += 1
                    switch e {
                    case "n": out += "\n"
                    case "t": out += "\t"
                    case "r": out += "\r"
                    case "b": out += "\u{8}"
                    case "f": out += "\u{C}"
                    case "u", "U":
                        let width = e == "u" ? 4 : 8
                        guard i + width <= c.count,
                              let code = UInt32(String(String.UnicodeScalarView(c[i..<i + width])), radix: 16),
                              let scalar = Unicode.Scalar(code) else { return nil }
                        out.unicodeScalars.append(scalar)
                        i += width
                    default: out.unicodeScalars.append(e)
                    }
                    continue
                }
                out.unicodeScalars.append(p)
            }
            return nil
        }
    }
}
