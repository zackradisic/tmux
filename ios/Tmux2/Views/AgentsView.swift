import SwiftUI

/// The picker's `v`: the same rows under different headers.
enum Grouping: String, CaseIterable {
    case project = "Projects"
    case server = "Servers"
    case status = "Status"
    /// One flat list, most recently opened first.
    case recent = "Recent"

    func key(_ agent: Agent) -> String {
        switch self {
        case .project: agent.group
        case .server: agent.serverName
        case .status: agent.statusLabel
        case .recent: ""
        }
    }
}

struct AgentsView: View {
    @Environment(Fleet.self) private var fleet
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif
    @State private var query = ""
    @State private var showHosts = false
    /// Folded: the pushed agent, as on any iPhone.
    @State private var path: [Agent] = []
    /// Unfolded: the agent beside the list, as `host<tab>id`, since rows are
    /// refetched all the time and a whole `Agent` stops matching its row.
    @State private var selected: String?
    @State private var forking: Agent?
    @State private var daemonFork: Agent?
    /// The daemon fork sheet asks for the fork's first message.
    @State private var daemonForkPrompt = false
    /// The id `spawn` answered, until its row shows up.
    @State private var pendingOpen: String?
    @AppStorage("grouping") private var grouping = Grouping.project
    @AppStorage(Typeface.key) private var typeface = Typeface.platformDefault
    @AppStorage("collapsedGroups") private var collapsedText = ""
    /// Agents opened here, newest first: `seconds<tab>host<tab>id` a line.
    @AppStorage("recentAgents") private var recentText = ""
    @AppStorage("recentOpen") private var recentOpen = true
    /// agenthubd: only rows that stopped for you.
    @AppStorage("unreadOnly") private var unreadOnly = false
    /// agenthubd: the conversations `search` found for the submitted query.
    @State private var hits: [LocalDaemon.SearchHit] = []
    @State private var searched = ""
    @State private var searching = false
    @State private var infoKey: String?
    @State private var groupInfo: String?
    @State private var fact: (kind: FactSheet.Fact, agent: Agent)?
    @State private var actionProblem: String?
    /// A terminal agent whose End agent waits on the confirmation.
    @State private var ending: Agent?
    /// The grouping change came from the shared setting, not the user.
    @State private var adopting = false
    /// Recent's order as last taken: opening an agent stamps it viewed, and
    /// rows must not jump under the finger. Taken again when the view
    /// shows, the app comes forward, or on pull to refresh.
    @State private var recentOrder: [String] = []
    /// A refresh (pull, ⌘R, the title's Refresh) is running.
    @State fileprivate var refreshing = false
    @Environment(\.scenePhase) private var scenePhase
    /// The agents as a graph in place of the list (Views/Graph).
    @State private var graphMode = false
    /// A pinch on the list, on its way to the graph.
    @State private var graphPinch = GraphPinch()
    /// The split's sidebar, shown or collapsed from the detail pane's bar.
    @State private var columns: NavigationSplitViewVisibility = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TMUX2_TEST_COLUMNS"] == "all" { return .all }
        #endif
        return .automatic
    }()
    /// A pinch on the open chat, on its way to the graph.
    @State private var chatPinch = GraphPinch()
    /// Notes / Terms over the list (NotebookViews), from the bar's button.
    @State private var notebook: NotebookScreen.Tab?
    /// The host picker for a terminal (ShellViews).
    @State private var pickingTerminal = false

    private var daemon: (any DaemonSource)? { fleet.daemon }

    /// Everything here runs on the phone: filter, sort and group never
    /// touch the network.
    private var groups: [(name: String, agents: [Agent])] {
        if let daemon {
            // Desktop z3's order (ListOrder): its proj_order and sort from
            // the Mac's state.toml (Z3State), else the tmux picker's order.
            let listed = { (agent: Agent) in daemon.includeEnded || (!agent.isEnded && !agent.isArchived) }
            let filtering = unreadOnly || !query.isEmpty
            let shown = { (agent: Agent) in (!unreadOnly || agent.unread) && Roster.matches(agent, query) }
            let z3 = Z3State.shared.list
            let sort = z3?.sort ?? .attention
            switch grouping {
            case .recent: return []
            case .project:
                return ListOrder.groups(fleet.agents, listed: listed, shown: filtering ? shown : nil,
                                        order: z3?.projOrder ?? daemon.projOrder, sort: sort)
                    .map { (name: $0.name, agents: $0.shown) }
            case .server:
                return ListOrder.groups(fleet.agents, listed: listed, shown: filtering ? shown : nil,
                                        by: { $0.link ?? daemon.name }, order: nil, sort: sort)
                    .map { (name: $0.name, agents: $0.shown) }
            case .status:
                let rows = fleet.agents.filter { listed($0) && shown($0) }
                return Roster.groups(rows, by: \.statusLabel, order: ["Needs input", "Working", "Idle", "Done"])
            }
        }
        let words = query.lowercased().split(separator: " ")
        let rows = fleet.agents.filter { agent in
            let hay = [agent.title, agent.task, agent.note, agent.group, agent.host, agent.cwd]
                .compactMap { $0 }.joined(separator: " ").lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        return Dictionary(grouping: rows, by: grouping.key)
            .map { name, agents in
                (name, agents.sorted {
                    ($0.urgency, $0.unread ? 0 : 1, -($0.last_active_ms ?? 0))
                        < ($1.urgency, $1.unread ? 0 : 1, -($1.last_active_ms ?? 0))
                })
            }
            .sorted {
                let left = $0.agents[0], right = $1.agents[0]
                if grouping == .server { return $0.name < $1.name }
                return (left.urgency, -latest($0.agents), $0.name) < (right.urgency, -latest($1.agents), $1.name)
            }
    }

    /// The last few opened that are still running. More are kept than
    /// shown, so one ending lets the next back in.
    private var recent: [(agent: Agent, seen: Date)] {
        let rows = AgentKeys.index(fleet.agents)
        return Self.recentLines(recentText).compactMap { seconds, key -> (Agent, Date)? in
            rows[key].map { ($0, Date(timeIntervalSince1970: seconds)) }
        }
        .prefix(5)
        .map { $0 }
    }

    /// The Recent view: every row, most recently opened first. Opened is
    /// the daemon's `viewed_ms` (any frontend's `act view`, a send, an
    /// answer), so the Mac and the phone agree; this device's own record
    /// covers a daemon without it.
    /// `recentRows` in the order taken last; agents new since then on top.
    private var frozenRecent: [(agent: Agent, seen: Date?)] {
        let rows = recentRows
        let place = Dictionary(recentOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let new = rows.filter { place[$0.agent.key] == nil }
        let known = rows.filter { place[$0.agent.key] != nil }.sorted { place[$0.agent.key]! < place[$1.agent.key]! }
        return new + known
    }

    private func takeRecentOrder() {
        recentOrder = recentRows.map(\.agent.key)
    }

    /// Pull to refresh, ⌘R, the title's Refresh: Recent's order taken
    /// again, the rows refetched. One at a time; the spinner shows at
    /// least 0.4 s so it reads as a refresh.
    fileprivate func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            let start = ContinuousClock.now
            await runRefresh()
            let left = .milliseconds(400) - (ContinuousClock.now - start)
            if left > .zero { try? await Task.sleep(for: left) }
            refreshing = false
        }
    }

    fileprivate func runRefresh() async {
        await fleet.reload()
        await Z3State.shared.refresh(daemon, force: true)
        #if DEBUG && os(iOS)
        if ListChurn.on { ListPullProbe.say("refresh: reloaded, order taken") }
        #endif
        takeRecentOrder()
    }

    private var recentRows: [(agent: Agent, seen: Date?)] {
        var local: [String: Double] = [:]
        let index = AgentKeys.index(fleet.agents)
        for (seconds, saved) in Self.recentLines(recentText) {
            guard let key = index[saved]?.key else { continue }
            local[key] = max(local[key] ?? 0, seconds)
        }
        let rows = fleet.agents.filter { agent in
            (daemon?.includeEnded ?? true || (!agent.isEnded && !agent.isArchived))
                && (!unreadOnly || agent.unread)
                && Roster.matches(agent, query)
        }
        return rows.compactMap { agent -> (Agent, Date?, Double)? in
            let acked = agent.viewed_ms.map { Double($0) / 1000 } ?? 0
            let mine = local[agent.key] ?? 0
            let when = max(acked, mine)
            return (agent, when > 0 ? Date(timeIntervalSince1970: when) : nil, when)
        }
        .sorted { ($0.2, -($0.0.last_active_ms ?? 0)) > ($1.2, -($1.0.last_active_ms ?? 0)) }
        .map { ($0.0, $0.1) }
    }

    /// Stamp `viewed_ms` (`act view`) for every frontend's Recent.
    private func markViewed(_ agent: Agent) {
        guard let daemon, agent.allows("view"), daemon.state == .online else { return }
        #if DEBUG
        // Scripted runs against the owner's daemon leave his rows as they were.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_NO_VIEW"] != nil { return }
        #endif
        Task { try? await daemon.act(agent, "view") }
    }

    private func opened(_ agent: Agent) {
        markViewed(agent)
        let older = recentText.split(separator: "\n").filter { line in
            let key = line.split(separator: "\t", maxSplits: 1).last.map(String.init)
            return key != agent.key && key != agent.legacyKey
        }.map(String.init)
        let line = "\(Date().timeIntervalSince1970)\t\(agent.key)"
        recentText = ([line] + older).prefix(500).joined(separator: "\n")
    }

    /// `recentAgents`: a line per opening, `<seconds><tab><Agent.key>` (an
    /// older line's key is the `legacyKey`), newest first.
    private static func recentLines(_ text: String) -> [(seconds: Double, key: String)] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard fields.count == 2, let seconds = Double(fields[0]) else { return nil }
            return (seconds, fields[1])
        }
    }

    #if os(iOS)
    private var wide: Bool { width == .regular }
    #else
    /// A Mac window is always the split view.
    private let wide = true
    #endif

    @ViewBuilder
    private func row(_ agent: Agent, seen: Date? = nil) -> some View {
        let shows = rowShows
        Group {
            if wide {
                // A plain button: the list's own selection did not open
                // anything on the Duo.
                Button { show(agent) } label: { AgentRow(agent: agent, seen: seen, shows: shows).contentShape(.rect) }
                    .buttonStyle(.plain)
                    // T3's sidebar row: selected on a raised card, radius 12.
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .fill(selected == agent.key ? Theme.Palette.raised : .clear)
                            .padding(.horizontal, Theme.pick(Theme.Space.sm, mac: 4))
                    )
            } else {
                NavigationLink(value: agent) { AgentRow(agent: agent, seen: seen, shows: shows) }
                    .listRowBackground(Theme.Palette.ground)
            }
        }
        // T3's row: 10 above and below (1 on the Mac); the dot near the edge.
        .listRowInsets(EdgeInsets(top: Theme.Metrics.rowPad, leading: wide ? Theme.Space.md : Theme.Space.sm + 2,
                                  bottom: Theme.Metrics.rowPad, trailing: Theme.Space.md))
        .listRowSeparator(Theme.Metrics.rowSeparators ? .automatic : .hidden)
        .listRowSeparatorTint(Theme.Palette.border)
        .opacity(stale(agent) ? 0.55 : 1)
        .popover(isPresented: Binding(get: { infoKey == agent.key }, set: { if !$0 { infoKey = nil } })) {
            AgentInfoCard(agent: agent)
        }
        .contextMenu {
            Button("Copy ID", systemImage: "doc.on.doc") { agent.copyAddress() }
            if daemon != nil, agent.canForkHere {
                // agenthubd's `fork` (ForkViews).
                Button("Fork…", systemImage: "arrow.triangle.branch") { daemonForkPrompt = false; daemonFork = agent }
                Button("Fork with prompt…", systemImage: "arrow.triangle.branch") { daemonForkPrompt = true; daemonFork = agent }
            } else if agent.canFork {
                Button("Fork…", systemImage: "arrow.branch") { forking = agent }
            }
            if let daemon {
                daemonActions(daemon, agent)
            }
        }
    }

    /// What a row says that its group header does not.
    private var rowShows: AgentRow.Shows {
        switch grouping {
        case .project: [.otherMachine]
        case .status: [.project, .otherMachine]
        case .server: [.project]
        case .recent: [.project, .machine]
        }
    }

    /// The rows are what the daemon last said, not what it says now.
    /// This row's own host is down: its row is what that host last said.
    private func stale(_ agent: Agent) -> Bool {
        (fleet.source(for: agent) ?? daemon).map { $0.state != .online } ?? false
    }

    /// User facts go to the agent's own node (`act`); a down link or a
    /// down daemon refuses them, so they are off then.
    @ViewBuilder
    private func daemonActions(_ daemon: any DaemonSource, _ agent: Agent) -> some View {
        let reachable = daemon.state == .online && !agent.isLinkDown
        Button("Info", systemImage: "info.circle") { infoKey = agent.key }
        Divider()
        Group {
            if agent.unread {
                Button("Mark read", systemImage: "envelope.open") { act(agent, "ack") }
            } else if !agent.isEnded {
                Button("Mark unread", systemImage: "envelope.badge") { act(agent, "unack") }
            }
            Button("Rename…", systemImage: "pencil") { fact = (.rename, agent) }
            Button("Set project…", systemImage: "folder") { fact = (.project, agent) }
            if agent.isArchived {
                Button("Unarchive", systemImage: "tray.and.arrow.up") { act(agent, "unarchive") }
            } else {
                Button("Archive", systemImage: "archivebox") { act(agent, "archive") }
            }
            if agent.isEnded, agent.isClaude || agent.harnessID == HarnessChoice.opencode
                || agent.harnessID == HarnessChoice.antigravity {
                Divider()
                Button("Resume", systemImage: "play.circle") { resume(agent) }
            }
        }
        .disabled(!reachable)
        // `kill` in `can` is the daemon saying it can end this row: owned
        // rows always, terminal rows on a daemon that signals their pid.
        if agent.allows("kill"), !agent.isEnded {
            Divider()
            Button("End agent", systemImage: "xmark.circle", role: .destructive) {
                if agent.owned == true { end(agent) } else { ending = agent }
            }
            .disabled(!reachable)
        }
    }

    private func end(_ agent: Agent) {
        guard let daemon else { return }
        Task {
            do {
                try await daemon.kill(agent)
                actionProblem = nil
            } catch {
                actionProblem = "End \(agent.title): \(error.localizedDescription)"
            }
        }
    }

    private func act(_ agent: Agent, _ verb: String, _ value: String? = nil) {
        Task {
            do {
                try await daemon?.act(agent, verb, value)
                actionProblem = nil
            } catch {
                actionProblem = "\(verb.capitalized) \(agent.title): \(error.localizedDescription)"
            }
        }
    }

    /// An ended Claude session back, owned this time, on the node that ran
    /// it.
    private func resume(_ agent: Agent) {
        guard let daemon, let cwd = agent.cwd else { return }
        // Claude resumes by its session uuid; OpenCode by the full id.
        let claude = agent.isClaude
        let uuid = claude ? agent.id.split(separator: ":").last.map(String.init) ?? agent.id : agent.id
        Task {
            do {
                openWhenListed(try await daemon.spawn(SpawnOptions(cwd: cwd, name: agent.user_name ?? "",
                                                                   resume: uuid, node: agent.link ?? "",
                                                                   harness: claude ? "" : agent.harnessID)))
                actionProblem = nil
            } catch {
                actionProblem = "Resume \(agent.title): \(error.localizedDescription)"
            }
        }
    }

    /// Opening an unread agent is getting to it: `act ack`, as a jump to
    /// its pane is in the tmux picker.
    private func acknowledge(_ agent: Agent) {
        guard let daemon, agent.unread, daemon.state == .online, !agent.isLinkDown else { return }
        #if DEBUG
        // Scripted runs against the owner's daemon leave his rows as they were.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_NO_VIEW"] != nil { return }
        #endif
        Task { try? await daemon.act(agent, "ack") }
    }

    /// The submitted search: the conversations, from the store.
    private func searchConversations() {
        guard let daemon, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let text = query
        searching = true
        Task {
            defer { searching = false }
            do {
                hits = try await daemon.search(text)
                searched = text
                actionProblem = nil
            } catch {
                actionProblem = "Search: \(error.localizedDescription)"
            }
        }
    }

    /// A hit's agent may be ended and not in the list: fetch its row.
    private func openHit(_ hit: LocalDaemon.SearchHit) {
        // `search` reads this node's own store: the hit is its row, even
        // when a linked node runs a session under the same id.
        let ref = AgentRef(id: hit.agent, node: daemon?.node)
        let same = fleet.agents.filter { $0.id == hit.agent }
        if let agent = same.first(where: { $0.ref == ref }) ?? same.first(where: { $0.link == nil }) ?? (same.count == 1 ? same[0] : nil) {
            show(agent)
            return
        }
        Task {
            if let agent = try? await daemon?.get(ref) { show(agent) }
        }
    }

    /// Move a project one place in the saved order (`pick_proj_order`).
    private func moveProject(_ name: String, by step: Int) {
        guard let daemon else { return }
        let shown = groups.map(\.name)
        // The order as shown first, then the rest of the saved names.
        var order = shown + daemon.projOrder.filter { !shown.contains($0) }
        guard let at = order.firstIndex(of: name), order.indices.contains(at + step) else { return }
        order.swapAt(at, at + step)
        daemon.setSetting("pick_proj_order", order)
    }

    /// A spawned agent's row and the spawn's reply race: the row's event
    /// can land first. Open it now if it is here, else when it comes.
    private func openWhenListed(_ id: String) {
        if let agent = fleet.agents.first(where: { $0.id == id }) {
            pendingOpen = nil
            show(agent)
        } else {
            pendingOpen = id
        }
    }

    private func show(_ agent: Agent) {
        if wide { selected = agent.key } else { path = [agent] }
    }

    private func latest(_ agents: [Agent]) -> Int64 {
        agents.compactMap(\.last_active_ms).max() ?? 0
    }

    /// z3's folds (state.toml) with the phone's own toggles over them.
    private var followsZ3: Bool { daemon != nil && Z3State.shared.list != nil && grouping != .status }

    private var collapsed: Set<String> {
        if followsZ3 {
            return Set(groups.map(\.name).filter { Z3State.shared.folded($0) }.map(foldKey))
        }
        if let daemon {
            // `pick_folds` holds expanded flags; false is folded.
            return Set(daemon.folds.filter { !$0.value }.map(\.key))
        }
        return Set(collapsedText.split(separator: "\n").map(String.init))
    }

    /// Folds are per grouping: a project can share a server's name.
    private func foldKey(_ name: String) -> String {
        daemon != nil ? Roster.foldKey(grouping, name) : "\(grouping.rawValue)/\(name)"
    }

    private func toggle(_ name: String) {
        if followsZ3 {
            Z3State.shared.toggle(name)
            return
        }
        if let daemon {
            var folds = daemon.folds
            folds[foldKey(name)] = collapsed.contains(foldKey(name))
            daemon.setSetting("pick_folds", folds)
            return
        }
        var names = collapsed
        if names.remove(foldKey(name)) == nil { names.insert(foldKey(name)) }
        collapsedText = names.sorted().joined(separator: "\n")
    }

    var body: some View {
        // Size class, not device: the folded Duo is compact like any
        // iPhone, unfolded (and iPad) is regular and shows both at once.
        Group {
            if wide {
                #if os(macOS)
                NavigationSplitView(columnVisibility: $columns) {
                    // The frame as well, or the split restores a column
                    // too narrow for a row. The split opens the column at
                    // its least width, not its ideal: SidebarOpening widens it.
                    list.frame(minWidth: Theme.Metrics.sidebarMin)
                        .navigationSplitViewColumnWidth(min: Theme.Metrics.sidebarMin, ideal: Theme.Metrics.sidebarIdeal,
                                                        max: Theme.Metrics.sidebarMax)
                        .background(SidebarOpening(width: Theme.Metrics.sidebarIdeal, least: Theme.Metrics.sidebarMin))
                        .toolbar(removing: .sidebarToggle)
                } detail: {
                    // The grounds show through the title bar (SessionView.chrome).
                    detail.toolbar { sidebarToggle }
                        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                }
                #else
                NavigationSplitView(columnVisibility: $columns) {
                    list.toolbar(removing: .sidebarToggle)
                } detail: { detail.toolbar { sidebarToggle } }
                #endif
            } else {
                NavigationStack(path: $path) {
                    list.navigationDestination(for: Agent.self) { sessionHost($0).id($0.key) }
                }
            }
        }
        // Folding or unfolding keeps the agent that was open.
        .onChange(of: wide) {
            if wide, let agent = path.last { selected = agent.key }
            if !wide, let open { path = [open] }
        }
        .onChange(of: path) { if let agent = path.last { opened(agent) } }
        .onChange(of: selected) {
            if let open {
                opened(open)
                acknowledge(open)
            }
        }
        // Idle list: the top few chats' last turns into the cache, so they
        // open at once (TranscriptCache.warm).
        .task(id: "\(fleet.sources.map { $0.state == .online }) \(fleet.agents.count) \(open?.key ?? "")") {
            await TranscriptCache.shared.warm(fleet.agents, sources: fleet.sources, skip: open?.key)
        }
        // Opened while (re)connecting: the ack goes once it can.
        .onChange(of: daemon?.state == .online) { if let open { acknowledge(open); markViewed(open) } }
        #if os(iOS)
        // A tapped notification (AgentAlerts): open its agent once its row is here.
        .onChange(of: [AgentAlerts.shared.opening ?? ""] + fleet.agents.map(\.key), initial: true) {
            if let key = AgentAlerts.shared.opening, let agent = fleet.agents.first(where: { $0.key == key }) {
                AgentAlerts.shared.opening = nil
                show(agent)
            }
        }
        #endif
    }

    @ViewBuilder private var detail: some View {
        if wideGraph {
            graphView
                .navigationTitle("Graph")
        } else if let open {
            // A new view per agent, so its transcript state starts clean.
            sessionHost(open).id(open.key)
        } else if let daemon, daemon.state != .online {
            Notice(symbol: "bolt.horizontal.circle", title: "Not connected to agenthubd",
                   detail: "Conversations load from the daemon. The list shows what it last said; "
                       + "this reconnects on its own.")
                .background(Theme.Palette.ground)
        } else {
            // T3's empty split detail.
            Notice(symbol: "sidebar.left", title: "Select an agent",
                   detail: "Choose one from the list, or start a new agent.",
                   action: fleet.sources.contains(where: \.canSpawn) ? ("New chat", { fleet.composingNewAgent = true }) : nil)
                .background(Theme.Palette.ground)
        }
    }

    /// One group: its header (a row, not the section's header: T3's
    /// headers do not stick to the top), then its rows unless folded.
    @ViewBuilder
    private func groupSection(_ group: (name: String, agents: [Agent])) -> some View {
        // A search shows every match, folded project or not.
        let open = !query.isEmpty || !collapsed.contains(foldKey(group.name))
        Section {
            header(group, open: open)
            if open {
                ForEach(group.agents, id: \.key) { row($0) }
            }
        }
    }

    private func header(_ group: (name: String, agents: [Agent]), open: Bool) -> some View {
        GroupHeader(name: group.name, agents: group.agents, open: open) { toggle(group.name) }
            .id(Self.headerRow(group.name))
            .listRowInsets(EdgeInsets(top: Theme.Metrics.headerTop, leading: wide ? Theme.Space.md : Theme.Space.sm + 2,
                                      bottom: Theme.Metrics.headerBottom, trailing: Theme.Space.md))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .popover(isPresented: Binding(get: { groupInfo == group.name },
                                          set: { if !$0 { groupInfo = nil } })) {
                GroupInfoCard(name: group.name, agents: group.agents)
            }
            .contextMenu {
                if daemon != nil {
                    Button("Info", systemImage: "info.circle") { groupInfo = group.name }
                    if grouping == .project, Z3State.shared.list != nil {
                        // z3 rewrites state.toml from memory: the phone never writes it.
                        Button("Order follows z3 on the Mac", systemImage: "desktopcomputer") {}
                            .disabled(true)
                    } else if grouping == .project, query.isEmpty {
                        Button("Move up", systemImage: "arrow.up") { moveProject(group.name, by: -1) }
                        Button("Move down", systemImage: "arrow.down") { moveProject(group.name, by: 1) }
                    }
                }
            }
    }

    private var listCore: some View {
        ScrollViewReader { proxy in
        listRows
        #if os(iOS)
        .modifier(StaysAtTop(proxy: proxy, top: topRow))
        #endif
        #if DEBUG
        // TMUX2_TEST_LISTSCROLL: to the bottom at 7 s, back to the top at
        // 10 s, for the bar's before/after captures.
        .task {
            guard ProcessInfo.processInfo.environment["TMUX2_TEST_LISTSCROLL"] != nil else { return }
            try? await Task.sleep(for: .seconds(7))
            if let last = groups.last?.agents.last { withAnimation { proxy.scrollTo(last.key, anchor: .bottom) } }
            try? await Task.sleep(for: .seconds(3))
            // A long animated jump in a lazy List lands short; step it.
            for _ in 0..<3 {
                if let first = groups.first?.agents.first { proxy.scrollTo(first.key, anchor: .top) }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        #endif
        }
    }

    /// The list's first row, as `ScrollViewReader` knows it, for StaysAtTop
    /// to put it back under the bar; nil when that row has no id (search
    /// hits, the daemon-less Recent section's header).
    private var topRow: String? {
        if let down = fleet.sources.first(where: { $0.state != .online }) { return down.sourceID }
        if actionProblem != nil { return Self.problemRow }
        if daemon != nil, !hits.isEmpty || searching { return nil }
        if daemon == nil, query.isEmpty, !recent.isEmpty, grouping != .recent { return nil }
        if grouping == .recent { return frozenRecent.first?.agent.key }
        return groups.first.map { Self.headerRow($0.name) }
    }

    private static let problemRow = "row:problem"
    private static func headerRow(_ name: String) -> String { "row:group:\(name)" }

    private var listRows: some View {
        #if DEBUG
        // TMUX2_TEST_CHURN "animtick": the list's body taken again, rows unchanged.
        let _ = ListChurn.shared.ticks
        #endif
        return List {
            HostStrip()
            if let actionProblem {
                Label(actionProblem, systemImage: "exclamationmark.triangle")
                    .font(.io(.footnote)).foregroundStyle(.red)
                    .onTapGesture { self.actionProblem = nil }
                    .id(Self.problemRow)
            }
            if daemon != nil, !hits.isEmpty || searching {
                Section {
                    if searching { ProgressView().frame(maxWidth: .infinity) }
                    ForEach(hits) { hit in
                        Button { openHit(hit) } label: { SearchHitRow(hit: hit) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("Conversations matching “\(searched)”").font(.io(.subheadline).weight(.semibold))
                        Spacer()
                        Button("Clear") { hits = []; searched = "" }.buttonStyle(.borderless)
                    }
                    .textCase(nil)
                }
            }
            if daemon == nil, query.isEmpty, !recent.isEmpty, grouping != .recent {
                Section {
                    if recentOpen {
                        ForEach(recent, id: \.agent.key) { row($0.agent, seen: $0.seen) }
                    }
                } header: {
                    GroupHeader(name: "Recent", agents: [], open: recentOpen) { recentOpen.toggle() }
                }
            }
            if grouping == .recent {
                Section {
                    ForEach(frozenRecent, id: \.agent.key) { row($0.agent, seen: $0.seen) }
                }
            } else {
                ForEach(groups, id: \.name) { group in
                    groupSection(group)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if os(iOS)
        .modifier(PullToRefresh(refreshing: refreshing) { refresh() })
        #endif
        #if os(macOS)
        // Up under the title bar too: the iPad's sidebar is one grey panel,
        // its bar included.
        .background(Theme.Palette.sidebar.ignoresSafeArea())
        // One line per row at the theme's height, as a tmux pane lists.
        .environment(\.defaultMinListRowHeight, Theme.Metrics.rowHeight)
        #else
        .background(wide ? Theme.Palette.sidebar : Theme.Palette.ground)
        #endif
        .overlay {
            if fleet.sources.isEmpty {
                ContentUnavailableView {
                    Label("No hosts", systemImage: "server.rack")
                } description: {
                    Text("Add a server running tmux2.")
                } actions: {
                    Button("Add host") { showHosts = true }
                }
            } else if groups.isEmpty && !query.isEmpty && hits.isEmpty {
                if daemon != nil {
                    ContentUnavailableView("No titles match", systemImage: "magnifyingglass",
                                           description: Text("Press Return to search the conversations."))
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
    }

    // Split for the type checker (as SessionView.body): the bar, then the
    // sheets and hooks, the modifiers in the same order.
    private var list: some View {
        listTestHooks(listFollows(listHooks(listBar)))
    }

    /// The list or graph with its title, search field and toolbar.
    private var listBar: some View {
        listOrGraph
        // The unfolded Duo's sidebar column is ~300 pt: four bar buttons
        // and a title do not fit, and a large title left an empty opaque
        // band over the first rows after a scroll back up. One inline row,
        // no text title there (the View menu says the grouping).
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .navigationTitle(listTitle)
        #endif
        // The field in the bottom toolbar, said outright: left to itself the
        // sidebar column gets a navigation-bar search drawer that hides
        // when scrolled. On the unfolded Duo the field was drawn at the
        // bottom anyway, so a pull to refresh opened an EMPTY drawer under
        // the bar that stayed over the first row until the next scroll.
        #if os(iOS)
        .searchable(text: $query, placement: .toolbar, prompt: "Search")
        #else
        // A square field over the list (the system's sidebar field is a
        // capsule); ⌘F focuses it, Escape clears it.
        .safeAreaInset(edge: .top, spacing: 0) {
            SidebarSearch(query: $query) { searchConversations() }
        }
        #endif
        .onSubmit(of: .search) { searchConversations() }
        .onChange(of: query) { if query.isEmpty { hits = []; searched = "" } }
        // iOS: our own pull (PullToRefresh on the List), not .refreshable:
        // on iOS 27 UIRefreshControl adds its 60 pt to the offset when the
        // refresh ends, and the list rested with its first row under the
        // bar. The Mac keeps the system one.
        #if os(macOS)
        .refreshable { await runRefresh() }
        #endif
        .onAppear { takeRecentOrder() }
        // The rows arrive after the view shows (launch, reconnect).
        .onChange(of: fleet.agents.isEmpty) { if recentOrder.isEmpty { takeRecentOrder() } }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                takeRecentOrder()
                Task { await Z3State.shared.refresh(daemon, force: true) }
            }
        }
        // z3's state.toml: when the daemon is up with rows, then every 30 s
        // while the list shows (the task ends when it goes off screen).
        .task(id: "\(daemon?.state == .online) \(fleet.agents.isEmpty)") {
            while !Task.isCancelled {
                await Z3State.shared.refresh(daemon)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        // One compact row: the grouping as the title, a dropdown (with the
        // graph, filters and hosts), at the left; New chat at the right.
        // The sidebar toggle lives on the detail pane's bar.
        .toolbar {
            ToolbarItem(placement: Self.titlePlacement) {
                Menu { titleMenu } label: {
                    HStack(spacing: 5) {
                        Text(listTitle)
                            .font(.role(Theme.pick(.h3, mac: .ui)).weight(.semibold))
                            .lineLimit(1)
                            .fixedSize()
                        // A refresh in progress: a spinner in the chevron's
                        // place, the same size, so the bar does not move.
                        ZStack {
                            if refreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: Theme.pick(12, mac: 9), weight: .bold))
                                    .foregroundStyle(Theme.Palette.muted)
                            }
                        }
                        .frame(width: Theme.pick(16, mac: 12), height: Theme.pick(16, mac: 12))
                    }
                    .foregroundStyle(Theme.Palette.heading)
                    .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityLabel("\(listTitle), change the view")
            }
            .sharedBackgroundVisibility(.hidden)
            if daemon != nil {
                ToolbarItem(placement: .primaryAction) { NotebookButton(showing: $notebook) }
            }
            if let source = fleet.sources.first(where: \.canSpawn) {
                ToolbarItem(placement: .primaryAction) {
                    Button("New chat", systemImage: "square.and.pencil") { fleet.composingNewAgent = true }
                        #if os(macOS)
                        // The iPad's bar shows the bare symbol in the primary
                        // blue; a filled glass disc is the Mac's own look.
                        .buttonStyle(.borderless)
                        .foregroundStyle(Theme.Palette.primary)
                        .font(.system(size: 13, weight: .medium))
                        #else
                        .buttonStyle(.glassProminent)
                        .tint(Theme.Palette.primary)
                        #endif
                        .disabled(source.state != .online)
                        .help("New chat (⌘N)")
                }
                // A plain icon on the Mac, no glass capsule.
                .sharedBackgroundVisibility(Theme.pick(.automatic, mac: .hidden))
            }
        }
    }

    /// The sheets and the shared grouping.
    private func listHooks(_ content: some View) -> some View {
        content
        #if os(iOS)
        .sheet(isPresented: $showHosts) { HostsView() }
        .fullScreenCover(item: $notebook) { NotebookScreen(tab: $0) }
        .sheet(isPresented: $pickingTerminal) { HostTerminalPicker() }
        #else
        .sheet(item: $notebook) { NotebookScreen(tab: $0).frame(minWidth: 520, minHeight: 600) }
        #endif
        .sheet(isPresented: Binding(get: { forking != nil }, set: { if !$0 { forking = nil } })) {
            if let forking { ForkSheet(agent: forking) }
        }
        .sheet(isPresented: Binding(get: { daemonFork != nil }, set: { if !$0 { daemonFork = nil } })) {
            if let daemonFork { ForkAgentSheet(agent: daemonFork, withPrompt: daemonForkPrompt) }
        }
        .confirmationDialog("End this session?",
                            isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }),
                            titleVisibility: .visible, presenting: ending) { agent in
            Button("End agent", role: .destructive) { end(agent) }
            Button("Cancel", role: .cancel) {}
        } message: { agent in
            Text("It is running in a terminal on \(agent.link ?? agent.serverName).")
        }
        .sheet(isPresented: Binding(get: { fact != nil }, set: { if !$0 { fact = nil } })) {
            if let fact, let daemon {
                FactSheet(fact: fact.kind, agent: fact.agent,
                          projects: Array(Set(fleet.agents.map(\.group))).sorted()) { value in
                    try await daemon.act(fact.agent, fact.kind == .rename ? "rename" : "project", value)
                }
            }
        }
        // The picker's grouping is shared with tmux: read it once, write it
        // only when the user changes it here.
        .onChange(of: Z3State.shared.list?.listGroup ?? daemon?.pickGroup, initial: true) {
            // z3's list_group when the Mac has state.toml, else the picker's.
            // Recent is the app's own and stays put.
            let shared = Z3State.shared.list?.listGroup ?? daemon?.pickGroup
            if grouping != .recent, let group = Roster.grouping(shared), group != grouping {
                adopting = true; grouping = group
            }
        }
        .onChange(of: grouping) {
            if grouping == .recent { takeRecentOrder() }
            if adopting { adopting = false; return }
            if let value = Roster.setting(grouping) { daemon?.setSetting("pick_group", value) }
        }
    }

    /// New chats, and the open agent followed to its new id.
    private func listFollows(_ content: some View) -> some View {
        content
        // New chat (NewChats): an empty conversation at once; the agent
        // starts on its first message and the draft becomes it in place.
        .onChange(of: fleet.composingNewAgent) {
            guard fleet.composingNewAgent else { return }
            fleet.composingNewAgent = false
            // Settings from the agent that is open (folder, node, model,
            // mode, project), else as last used.
            let from = open.flatMap { NewChats.isDraft($0) ? nil : $0 }
            if let source = fleet.sources.first(where: { $0.canSpawn && $0.name == from?.host }) ?? fleet.sources.first(where: \.canSpawn) {
                show(NewChats.shared.draft(host: source.name, from: from?.host == source.name ? from : nil))
            }
        }
        .onChange(of: NewChats.shared.started?.agent) {
            guard let started = NewChats.shared.started else { return }
            NewChats.shared.started = nil
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { openWhenListed(started.agent) }
        }
        .onChange(of: fleet.agents.map(\.key)) {
            if let id = pendingOpen, let agent = fleet.agents.first(where: { $0.id == id }) {
                pendingOpen = nil
                show(agent)
            }
            // The open agent moved to a new id (`/clear`): follow it.
            if let key = selected, open == nil, let daemon, let (host, ref) = Agent.parse(key: key), host == daemon.name {
                if let next = daemon.successor(of: ref) { selected = Agent.key(host: host, ref: next) }
            }
        }
    }

    /// The scripted checks (debug builds).
    private func listTestHooks(_ content: some View) -> some View {
        content
        #if DEBUG
        #if os(iOS)
        .task {
            guard let text = ProcessInfo.processInfo.environment["TMUX2_TEST_LISTCYCLE"], let seconds = Double(text) else { return }
            // Not this view's task: a rotation rebuilds the view and would
            // cancel it (every sleep then returns at once).
            guard !ListPullProbe.ran else { return }
            ListPullProbe.ran = true
            Task { @MainActor in await ListPullProbe.cycles(after: seconds) }
        }
        // TMUX2_TEST_CHURN: a "reorder" takes Recent's order again, as a refresh.
        .onChange(of: ListChurn.shared.retakes) { takeRecentOrder() }
        .onChange(of: ListChurn.shared.refreshes) { refresh() }
        .onChange(of: ListChurn.shared.spins) {
            refreshing = true
            Task { try? await Task.sleep(for: .milliseconds(450)); refreshing = false }
        }
        #endif
        .onChange(of: fleet.agents.count, initial: true) {
            if let open = ProcessInfo.processInfo.environment["TMUX2_TEST_OPEN"],
               selected == nil, path.isEmpty,
               // `<id part>` or `<id>@<link>` (`address`): one of two
               // nodes' copies of a session.
               let first = fleet.agents.first(where: { $0.address.contains(open) }) {
                show(first)
            }
        }
        // TMUX2_TEST_OPEN_THEN=<id part>:<seconds>: back out and open
        // another agent that long after the first (a switch mid-load).
        .task {
            guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_OPEN_THEN"],
                  let colon = spec.lastIndex(of: ":"), let seconds = Double(spec[spec.index(after: colon)...]) else { return }
            try? await Task.sleep(for: .seconds(seconds))
            if let next = fleet.agents.first(where: { $0.address.contains(spec[..<colon]) }) {
                if wide { selected = next.key } else { path = [next] }
            }
        }
        .task {
            // Scripted checks: a submitted search, the ended rows, the
            // unread filter, the open agent's info card, a user fact on it.
            let env = ProcessInfo.processInfo.environment
            guard let daemon else { return }
            while daemon.state != .online { try? await Task.sleep(for: .milliseconds(200)) }
            if env["TMUX2_TEST_ENDED"] != nil { daemon.includeEnded = true }
            if env["TMUX2_TEST_NEWCHAT"] != nil {
                // With TEST_OPEN, after the agent is open: it is the source.
                if env["TMUX2_TEST_OPEN"] != nil { try? await Task.sleep(for: .seconds(3)) }
                fleet.composingNewAgent = true
            }
            if env["TMUX2_TEST_UNREAD"] != nil { unreadOnly = true }
            // The list's Notes / Terms (NotebookViews).
            if let tab = env["TMUX2_TEST_LISTNOTEBOOK"] { notebook = NotebookScreen.Tab(rawValue: tab) ?? .notes }
            if env["TMUX2_TEST_LISTTERMINAL"] != nil { pickingTerminal = true }
            if let text = env["TMUX2_TEST_FILTER"] { query = text }
            if let text = env["TMUX2_TEST_SEARCH"] {
                query = text
                searchConversations()
            }
            try? await Task.sleep(for: .seconds(1.5))
            if env["TMUX2_TEST_INFO"] != nil, let open { infoKey = open.key }
            if let spec = env["TMUX2_TEST_ACT"], let open {
                let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
                if parts[0] == "resume" { resume(open) } else { act(open, parts[0], parts.count > 1 ? parts[1] : nil) }
            }
        }
        .task {
            // `spawn` in this folder once the source is up, as the New
            // agent sheet would.
            guard let cwd = ProcessInfo.processInfo.environment["TMUX2_TEST_SPAWN"],
                  let source = fleet.sources.first(where: \.canSpawn) else { return }
            while source.state != .online { try? await Task.sleep(for: .milliseconds(200)) }
            if let id = try? await source.spawn(SpawnOptions(cwd: cwd, model: "fable", permissionMode: "acceptEdits")) {
                openWhenListed(id)
            }
        }
        #endif
    }

    private var open: Agent? {
        // Folded, the open chat is the pushed one; the split selects it.
        if !wide, let pushed = path.last { return pushed }
        return selected.flatMap { key in fleet.agents.first { $0.key == key } ?? NewChats.agent(key: key) }
    }
}

/// Long press a row: a copy of the agent, with the first thing to tell it.
private struct ForkSheet: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    let agent: Agent

    @State private var name = ""
    @State private var prompt = ""
    @State private var problem: String?
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField("Prompt", text: $prompt, axis: .vertical)
                    .lineLimit(4...12)
                    .focused($typing)
                TextField(agent.title, text: $name)
                if let problem {
                    Text(problem).foregroundStyle(.red).font(.io(.footnote))
                }
            }
            .navigationTitle("Fork \(agent.title)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fork") { fork() }
                }
            }
            .onAppear { typing = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func fork() {
        Task {
            do {
                guard let link = fleet.source(for: agent) else { throw LinkError.notConnected }
                try await link.fork(agent, name: name, prompt: prompt)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// A host that is not up says so: a dead link must not look like an empty
/// list.
private struct HostStrip: View {
    @Environment(Fleet.self) private var fleet

    /// A list kept from before the drop says how old it is.
    private func staleText(_ source: any AgentSource) -> String {
        guard let daemon = source as? any DaemonSource, let at = daemon.freshAt, !daemon.agents.isEmpty else {
            return "Reconnecting on its own."
        }
        return "Reconnecting on its own. The list below is from \(at.formatted(date: .omitted, time: .shortened)), dimmed until then."
    }

    var body: some View {
        ForEach(fleet.sources.filter { $0.state != .online }, id: \.sourceID) { link in
            switch link.state {
            case .failed(let why):
                Button { link.connect() } label: {
                    Label("\(link.name): \(why) Tap to retry.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.io(.footnote))
                }
            case .notRunning(let command):
                // Retried on its own; the text says what to start.
                VStack(alignment: .leading, spacing: 4) {
                    Label("agenthubd is not running", systemImage: "bolt.horizontal.circle")
                        .font(.io(.footnote).weight(.semibold))
                    Text("Start it with").font(.io(.caption)).foregroundStyle(.secondary)
                    Text(command).font(.code(.caption)).textSelection(.enabled)
                    Text(staleText(link)).font(.io(.caption2)).foregroundStyle(.secondary)
                }
                .foregroundStyle(.orange)
            case .connecting:
                Label("Connecting to \(link.name)", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .font(.io(.footnote))
            default:
                Label("\(link.name) offline", systemImage: "wifi.slash")
                    .foregroundStyle(.secondary)
                    .font(.io(.footnote))
            }
        }
    }
}

/// A group's line: tap to fold it, with what its agents are doing still in
/// sight when folded. T3's section header: 13 pt medium in the tertiary
/// colour, sentence case, then a hairline rule to the edge; our state
/// tallies sit before the chevron.
private struct GroupHeader: View {
    let name: String
    let agents: [Agent]
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.Space.sm + 1) {
                Text(name)
                    .font(.role(.ui).weight(.medium))
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
                    .layoutPriority(1)
                // z3's header: the row count, then needing you and working.
                if !agents.isEmpty {
                    Text("\(agents.count)").font(.role(.meta)).tabularDigits().foregroundStyle(Theme.Palette.faint)
                }
                Rectangle().fill(Theme.Palette.border).frame(minWidth: 12, maxHeight: 1)
                tally(agents.filter(ListOrder.needs).count, Theme.Palette.needsInput)
                tally(agents.filter { !$0.isEnded && $0.status == "working" }.count, Theme.Palette.working)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Palette.faint)
                    .rotationEffect(.degrees(open ? 0 : -90))
            }
            .textCase(nil)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(open ? "open" : "folded")")
    }

    @ViewBuilder
    private func tally(_ total: Int, _ color: Color) -> some View {
        if total > 0 {
            HStack(spacing: 3) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text("\(total)").font(.role(.meta)).tabularDigits().foregroundStyle(Theme.Palette.muted)
            }
        }
    }
}

#if os(macOS)
/// Opens the split's sidebar at `width` when it came up at its least (the
/// split's own choice with nothing saved); a width the owner dragged to
/// and the split restored is left alone.
private struct SidebarOpening: NSViewRepresentable {
    let width: CGFloat
    let least: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            var up: NSView? = view
            while let next = up, !(next is NSSplitView) { up = next.superview }
            guard let split = up as? NSSplitView, let first = split.arrangedSubviews.first,
                  abs(first.frame.width - least) < 1 else { return }
            split.setPosition(width, ofDividerAt: 0)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// The Mac's search field: a near-square box at the list's top.
private struct SidebarSearch: View {
    @Binding var query: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.Palette.faint)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .font(.role(.ui))
                .foregroundStyle(Theme.Palette.text)
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand { query = ""; focused = false }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.Palette.faint)
                        .frame(width: 14, height: 14)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .frame(height: 22)
        .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.chip))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip)
            .stroke(focused ? Theme.Palette.accent.opacity(0.6) : Theme.Palette.border, lineWidth: 1))
        .padding(.horizontal, Theme.Space.sm)
        .padding(.top, 2)
        .padding(.bottom, Theme.Space.xs)
        .background(Theme.Palette.sidebar)
        .background {
            Button("Search") { focused = true }
                .keyboardShortcut("f")
                .hidden()
        }
    }
}
#endif

/// One agent, as T3's thread row: the title (one line, two at most) with
/// its age on the right; under it the machine when it is not this one,
/// what the agent asks for or why it is out of reach, and the harness's
/// mark at the bottom right. The state is the leading dot's colour (it
/// pulses while working); the full state is in the chat's header, the
/// slug in Info.
struct AgentRow: View {
    @Environment(Fleet.self) private var fleet
    let agent: Agent
    /// When it was last opened; the row shows that in place of activity.
    var seen: Date?
    /// What the row adds beyond its group's header.
    var shows: Shows = [.otherMachine]

    struct Shows: OptionSet {
        let rawValue: Int
        /// The project: in views not grouped by it.
        static let project = Shows(rawValue: 1)
        /// The machine, always (Recent).
        static let machine = Shows(rawValue: 2)
        /// The machine when it is not this one (a linked node, another host).
        static let otherMachine = Shows(rawValue: 4)
    }

    private var when: Date? {
        seen ?? (agent.ended_ms ?? agent.last_active_ms).map { Date(ms: $0) }
    }

    var body: some View {
        if Theme.Metrics.oneLineRows { line } else { twoLines }
    }

    /// The Mac's row: everything on one line. Dot, title, the facts its
    /// header does not say, a short coloured tag for what it asks or why it
    /// is out of reach, then the age and the harness's mark at the right.
    private var line: some View {
        HStack(spacing: Theme.Space.sm) {
            StateDot(color: color, unread: agent.unread, pulsing: agent.status == "working" && !agent.isEnded)
            Text(agent.title)
                .font(.role(.rowTitle).weight(agent.unread ? .semibold : .regular))
                .foregroundStyle(Theme.Palette.heading)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if !facts.isEmpty {
                // Whole or not at all: a cut fact is a stray ellipsis.
                ViewThatFits(in: .horizontal) {
                    Text(facts.joined(separator: " · "))
                        .font(.role(.meta))
                        .foregroundStyle(Theme.Palette.faint)
                        .lineLimit(1)
                        .fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            if let tag {
                Text(tag.text)
                    .font(.role(.small).weight(.medium))
                    .foregroundStyle(tag.tint)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(tag.tint.opacity(0.14), in: .rect(cornerRadius: Theme.Radius.chip))
                    .fixedSize()
                    .help(tag.help)
            }
            Spacer(minLength: 0)
            if Drafts.shared.has(agent.key) {
                Image(systemName: "pencil")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.Palette.link)
                    .accessibilityLabel("draft")
            }
            if let when {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(Self.ago(when, now: context.date))
                        .font(.role(.meta))
                        .tabularDigits()
                        .foregroundStyle(Theme.Palette.faint)
                }
                .fixedSize()
            }
            HarnessMark(kind: agent.harnessID, side: 11)
        }
        .frame(minHeight: Theme.Metrics.rowHeight)
        .opacity(agent.isEnded || agent.isArchived ? 0.55 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateWord)
    }

    /// The one-line row's tag: a word or two, coloured as the state.
    private var tag: (text: String, tint: Color, help: String)? {
        if agent.isLinkDown {
            return ("link down", Theme.Palette.danger, linkDownText)
        }
        if let request = agent.request {
            return request.isPermission
                ? (request.label, Theme.Palette.warning, "Waiting for your approval")
                : ("Question", Theme.Palette.input, request.label)
        }
        if agent.status == "needs_input", !agent.isEnded {
            let why = agent.waiting_for ?? "Needs input"
            return ("input", Theme.Palette.needsInput, why)
        }
        return nil
    }

    private var twoLines: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            StateDot(color: color, unread: agent.unread, pulsing: agent.status == "working" && !agent.isEnded)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                    Text(agent.title)
                        .font(.role(.rowTitle).weight(agent.unread ? .semibold : .medium))
                        .foregroundStyle(Theme.Palette.heading)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if Drafts.shared.has(agent.key) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.Palette.link)
                            .accessibilityLabel("draft")
                    }
                    if let when {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(Self.ago(when, now: context.date))
                                .font(.role(.meta))
                                .tabularDigits()
                                .foregroundStyle(Theme.Palette.faint)
                        }
                        .fixedSize()
                    }
                    // A row of one line keeps the mark beside its age.
                    if detail == nil {
                        HarnessMark(kind: agent.harnessID)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    }
                }
                if let detail {
                    HStack(alignment: .center, spacing: Theme.Space.sm) {
                        detail
                            .font(.role(.meta))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HarnessMark(kind: agent.harnessID)
                    }
                }
            }
        }
        .opacity(agent.isEnded || agent.isArchived ? 0.55 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateWord)
    }

    /// The row's second line: the node out of reach, what it asks, or
    /// that it waits; then what the group's header does not say (the
    /// project, the machine).
    private var detail: Text? {
        let extra = facts.isEmpty ? nil : Text(facts.joined(separator: " · ")).foregroundStyle(Theme.Palette.faint)
        guard let state = stateNote else { return extra }
        return extra.map { Text("\(state)\(Text("  ·  ").foregroundStyle(Theme.Palette.faint))\($0)") } ?? state
    }

    private var stateNote: Text? {
        if agent.isLinkDown {
            return Text("\(Image(systemName: "bolt.horizontal.circle")) \(linkDownText)")
                .fontWeight(.semibold).foregroundStyle(Theme.Palette.danger)
        }
        if let request = agent.request {
            return Text("\(Image(systemName: request.isPermission ? "exclamationmark.shield" : "questionmark.bubble")) \(request.label)")
                .fontWeight(.medium)
                .foregroundStyle(request.isPermission ? Theme.Palette.warning : Theme.Palette.input)
        }
        if agent.status == "needs_input", !agent.isEnded {
            return Text("\(Image(systemName: "hand.raised")) \(agent.waiting_for ?? "Needs input")")
                .fontWeight(.medium).foregroundStyle(Theme.Palette.needsInput)
        }
        if agent.isCompacting, !agent.isEnded {
            return Text("Compacting…").foregroundStyle(.secondary)
        }
        return nil
    }

    private var facts: [String] {
        var parts: [String] = []
        if shows.contains(.project) { parts.append(agent.group) }
        if shows.contains(.machine) {
            parts.append(agent.link ?? agent.serverName)
        } else if shows.contains(.otherMachine) {
            if let link = agent.link { parts.append(link) } else if fleet.sources.count > 1 { parts.append(agent.host) }
        }
        if let from = agent.forked_from {
            // PROTOCOL.md "Fork": the source by its title when it is listed.
            let source = fleet.agents.first { $0.id == from.agent && (from.node == nil || $0.node == from.node) }
            parts.append("fork of \(source?.title ?? String(from.agent.split(separator: ":").last?.prefix(8) ?? ""))")
        }
        return parts
    }

    /// For VoiceOver, which cannot see the dot's colour.
    private var stateWord: String {
        if agent.isEnded { return "Ended" }
        return switch agent.status {
        case "needs_input": "Needs input"
        case "working": "Working"
        case "waiting": "Idle"
        default: agent.statusLabel
        }
    }

    /// `now`, `5m`, `3h`, `2d`, `6w`.
    static func ago(_ date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        case ..<(86400 * 14): return "\(Int(seconds / 86400))d"
        default: return "\(Int(seconds / (86400 * 7)))w"
        }
    }

    private var linkDownText: String {
        guard let since = agent.link_down_since else { return "link down" }
        let ago = Date(ms: since).formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        return "link down since \(ago)"
    }

    private var color: Color {
        if agent.isEnded { return Theme.Palette.ended }
        return switch agent.status {
        case "needs_input": Theme.Palette.needsInput
        case "working": Theme.Palette.working
        case "waiting": Theme.Palette.idle
        default: Theme.Palette.ended
        }
    }
}

/// The row's state: a dot in the state's colour, ringed when unread, and
/// breathing while the agent works.
struct StateDot: View {
    let color: Color
    let unread: Bool
    let pulsing: Bool
    @State private var phase = false

    var body: some View {
        let ring = Theme.pick(12, mac: 10) as CGFloat
        ZStack {
            if unread {
                Circle().stroke(Theme.Palette.link, lineWidth: 1.5).frame(width: ring, height: ring)
            }
            Circle().fill(color).frame(width: Theme.pick(7, mac: 6), height: Theme.pick(7, mac: 6))
                .opacity(pulsing && phase ? 0.35 : 1)
        }
        .frame(width: ring, height: ring)
        .onAppear {
            guard pulsing else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { phase = true }
        }
        .accessibilityLabel(unread ? "unread" : "")
    }
}

/// Which program runs the agent, as T3 Code's thread row shows it: the
/// maker's mark at 14 pt, at 60% (`ProviderInstanceIcon`). Vectors in
/// HarnessArt.swift.
struct HarnessMark: View {
    @Environment(\.colorScheme) private var scheme
    let kind: String?
    var side: CGFloat = 14

    var body: some View {
        mark
            .frame(width: side, height: side)
            .opacity(0.6)
            .help(name)
            .accessibilityLabel(name)
    }

    @ViewBuilder private var mark: some View {
        let dark = scheme == .dark
        switch kind {
        case "claude":
            HarnessArt.claude.fill(Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255))
        case "opencode":
            ZStack {
                HarnessArt.openCodeInner.fill(dark ? Color(white: 0x4B / 255) : Color(white: 0xCF / 255))
                HarnessArt.openCodeOuter.fill(dark ? Color(white: 0xF1 / 255) : Color(white: 0x21 / 255),
                                              style: FillStyle(eoFill: true))
            }
        case "antigravity":
            // z3 draws Antigravity as ▲; here the same triangle in Google blue.
            Image(systemName: "triangle.fill").font(.system(size: side * 0.72, weight: .bold))
                .foregroundStyle(Color(red: 0x42 / 255, green: 0x85 / 255, blue: 0xF4 / 255))
        case "codex":
            // T3 draws Codex with the OpenAI knot.
            HarnessArt.openAI.fill(dark ? Color(white: 0xE5 / 255) : Color(white: 0x17 / 255),
                                   style: FillStyle(eoFill: true))
        default:
            Image(systemName: "cpu").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.Palette.muted)
        }
    }

    private var name: String {
        switch kind {
        case "claude": "Claude Code"
        case "opencode": "OpenCode"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        default: kind ?? "Agent"
        }
    }
}

// MARK: Graph (Views/Graph)

extension AgentsView {
    /// The agents the graph shows: the list's filters (ended ones only with
    /// "Ended and archived" on, the search words), archived never.
    fileprivate var graphAgents: [Agent] {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TMUX2_TEST_GRAPH"] == "fake" { return GraphFakeAgents.make() }
        #endif
        let ended = daemon?.includeEnded ?? false
        return fleet.agents.filter { agent in
            !agent.isArchived && (ended || !agent.isEnded) && Roster.matches(agent, query)
        }
    }

    fileprivate var listTitle: String { graphMode && !wide ? "Graph" : grouping.rawValue }

    /// The title's dropdown: the groupings, the graph, filters, font, hosts.
    @ViewBuilder fileprivate var titleMenu: some View {
        Picker("View", selection: $grouping) {
            ForEach(Grouping.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.inline)
        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(refreshing)
        #if os(iOS)
        // A shell on one of the hosts, in its home folder (ShellViews).
        Button("Terminal…", systemImage: "apple.terminal") { pickingTerminal = true }
            .disabled(fleet.hosts.isEmpty)
        #endif
        Button(graphMode ? "List" : "Graph", systemImage: graphMode ? "list.bullet" : "circle.hexagongrid") {
            withAnimation(.snappy) {
                graphMode.toggle()
                if graphMode && wide { selected = nil }
            }
        }
        .keyboardShortcut("g", modifiers: [.command, .shift])
        if let daemon {
            Divider()
            Toggle("Unread only", isOn: $unreadOnly)
            Toggle("Ended and archived", isOn: Binding(get: { daemon.includeEnded },
                                                       set: { daemon.includeEnded = $0 }))
        }
        Divider()
        Picker("Font", selection: $typeface) {
            ForEach(Typeface.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.menu)
        SkipPermissionsToggle()
        #if os(iOS)
        Button("Hosts…", systemImage: "server.rack") { showHosts = true }
        #endif
    }

    /// The list's title menu: the bar's leading edge on iOS; on the Mac in
    /// the sidebar's own part of the title bar, beside New chat, as the
    /// iPad's sidebar bar has it (`.navigation` there lands in the detail's).
    #if os(iOS)
    private static let titlePlacement = ToolbarItemPlacement.navigation
    #else
    private static let titlePlacement = ToolbarItemPlacement.automatic
    #endif

    /// At the detail pane's leading edge: hide the list, or bring it back.
    #if os(iOS)
    private static let leadingPlacement = ToolbarItemPlacement.topBarLeading
    #else
    private static let leadingPlacement = ToolbarItemPlacement.navigation
    #endif

    @ToolbarContentBuilder fileprivate var sidebarToggle: some ToolbarContent {
        ToolbarItem(placement: Self.leadingPlacement) {
            Button(columns == .detailOnly ? "Show list" : "Hide list", systemImage: "sidebar.leading") {
                withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
            }
            .help(columns == .detailOnly ? "Show the list" : "Hide the list")
        }
        .sharedBackgroundVisibility(Theme.pick(.automatic, mac: .hidden))
    }

    /// The chat, pinchable into the graph centred on its agent.
    fileprivate func sessionHost(_ agent: Agent) -> some View {
        SessionView(agent: agent)
            .graphPinchOut($chatPinch) {
                AgentGraphView(agents: graphAgents, open: { _ in }, exit: {}, wide: wide)
            } begin: {
                GraphModel.shared.focus(agent, engine: .shared, animate: false)
            } enter: {
                enterGraphFromChat()
            }
            #if DEBUG
            .task {
                // Scripted: hold the chat's pinch at a scale, or finish it.
                guard let value = ProcessInfo.processInfo.environment["TMUX2_TEST_CHATPINCH"] else { return }
                try? await Task.sleep(for: .seconds(3))
                GraphModel.shared.focus(agent, engine: .shared, animate: false)
                if value == "enter" { enterGraphFromChat() } else if let scale = Double(value) { chatPinch.scale = scale }
            }
            #endif
    }

    /// The chat's pinch finished: the graph, centred on the agent it left.
    private func enterGraphFromChat() {
        graphMode = true
        if wide {
            selected = nil
        } else {
            var plain = Transaction()
            plain.disablesAnimations = true
            withTransaction(plain) { path = [] }
        }
    }

    fileprivate var listOrGraph: some View {
        // The graph is reached by pinch or the title's dropdown; this button
        // only takes the graph away again.
        listOrGraphCore.toolbar { if graphMode { graphToggle } }
    }

    /// The graph, or the list with the graph behind it while a pinch on
    /// the list is in progress: the list shrinks and fades under the
    /// fingers, the graph comes up; released far enough, the graph stays.
    /// Wide (Mac, unfolded): the graph fills the detail pane beside the
    /// list until an agent opens there.
    fileprivate var wideGraph: Bool { wide && graphMode && open == nil }

    fileprivate var graphView: some View {
        AgentGraphView(agents: graphAgents, open: { show($0) },
                       exit: { withAnimation(.snappy) { graphMode = false } }, wide: wide)
            .transition(.opacity.combined(with: .scale(scale: 1.15)))
            #if os(iOS)
            // A small title: a large one would sit over the graph.
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }

    @ViewBuilder private var listOrGraphCore: some View {
        if graphMode && !wide {
            graphView
        } else {
            ZStack {
                if graphPinch.active && !wide {
                    AgentGraphView(agents: graphAgents, open: { _ in }, exit: {}, wide: wide)
                        .opacity(graphPinch.progress)
                        .scaleEffect(1.25 - 0.25 * graphPinch.progress)
                        .allowsHitTesting(false)
                }
                listCore
                    .scaleEffect(graphPinch.scale, anchor: graphPinch.anchor)
                    .opacity(1 - 0.9 * graphPinch.progress)
                    .scrollDisabled(graphPinch.scale < GraphPinch.lockScroll)
                    .simultaneousGesture(graphPinch.gesture(binding: $graphPinch, begin: {
                        GraphModel.shared.focus(nil, engine: .shared, animate: false)
                    }) {
                        graphMode = true
                        if wide { selected = nil }
                    })
            }
            #if DEBUG
            .task {
                let env = ProcessInfo.processInfo.environment
                if let text = env["TMUX2_TEST_PINCH"], let scale = Double(text) {
                    try? await Task.sleep(for: .seconds(2))
                    graphPinch.scale = scale
                } else if let n = env["TMUX2_TEST_OPENFAKE"].flatMap(Int.init) {
                    // A fake agent's chat (TMUX2_TEST_GRAPH=fake), for the chat pinch.
                    try? await Task.sleep(for: .seconds(1))
                    show(GraphFakeAgents.make()[n])
                } else if env["TMUX2_TEST_GRAPH"] != nil {
                    graphMode = true
                }
            }
            #endif
        }
    }

    fileprivate var graphToggle: some View {
        // Wide, with an agent open over the graph: back to the graph.
        let showsGraph = graphMode && (!wide || open == nil)
        return Button(showsGraph ? "List" : "Graph", systemImage: showsGraph ? "list.bullet" : "circle.hexagongrid") {
            withAnimation(.snappy) {
                if wide && graphMode && open != nil {
                    selected = nil
                } else {
                    graphMode.toggle()
                    if graphMode && wide { selected = nil }
                }
            }
        }
        .help(showsGraph ? "Hide the graph" : "Show every agent as a graph")
    }
}

#if os(iOS)
/// A list resting at its top stays at its top when its rows change. On iOS
/// 27 the list keeps a visible row where it was when rows move, grow or are
/// refetched, also at the top: a refresh's re-sorted Recent pushed the first
/// row up under the bar (phone, 27.2.1; the 26.0 simulator does not). The
/// rule: the top is the anchor for size changes, and a list the user left
/// at rest at the top is put back there, at once, when it moves without
/// the user (no touch, no deceleration, no scroll animation). A list the
/// user left anywhere else is never moved.
struct StaysAtTop: ViewModifier {
    /// Moves the list: List does not act on a `scrollPosition` binding
    /// (26.0 simulator: set, nothing moved), it does on `scrollTo`.
    let proxy: ScrollViewProxy
    /// The first row's id (every row id here is a String: a typed id
    /// must match the ForEach's); nil, nothing is moved.
    let top: String?
    /// At rest at the top, last the user left it.
    @State private var pinned = true
    @State private var phase: ScrollPhase = .idle
    @State private var drift: CGFloat = 0

    private var level: Int {
        #if DEBUG
        return ListChurn.shared.fix
        #else
        return 2
        #endif
    }

    /// A scripted scroll (PullDriver) stands in for a finger.
    private var touched: Bool {
        #if DEBUG
        if PullDriver.shared.active || PullDriver.shared.moving { return true }
        #endif
        return phase != .idle
    }

    func body(content: Content) -> some View {
        content
            .defaultScrollAnchor(level >= 1 ? .top : nil, for: .sizeChanges)
            .onScrollPhaseChange { _, new, context in
                phase = new
                if new == .idle {
                    pinned = Self.drift(context.geometry) <= 0.5
                } else if new == .interacting {
                    pinned = false
                }
            }
            #if DEBUG
            // A scripted scroll ends with no phase change: settled is idle.
            .onChange(of: PullDriver.shared.moving) { pinned = !PullDriver.shared.moving && abs(drift) <= 0.5 }
            #endif
            .onScrollGeometryChange(for: CGFloat.self, of: Self.drift) { _, drift in
                self.drift = drift
                guard level >= 2, pinned, !touched, abs(drift) > 0.5, let top else { return }
                #if DEBUG
                ListChurn.shared.corrections += 1
                #endif
                // Not inside the scroll view's own callback: there it is
                // dropped (26.0 simulator).
                Task { @MainActor in
                    guard pinned, !touched else { return }
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) { proxy.scrollTo(top, anchor: .top) }
                }
            }
    }

    /// How far the content sits from its top: 0 at the top, more when
    /// scrolled down, less while pulled past it.
    static func drift(_ geo: ScrollGeometry) -> CGFloat {
        geo.contentOffset.y + geo.contentInsets.top
    }
}

/// Pull to refresh that never touches the scroll view's insets. iOS 27's
/// UIRefreshControl (what `.refreshable` installs) adds its 60 pt height to
/// the content offset when a refresh ends unless the list sits at the
/// spinner's hold position, so under our compact bar the list came to rest
/// with its first row hidden. Here the pull is read from the scroll
/// geometry: past `threshold` above the resting top while the finger is
/// down arms it (a tick), letting go fires `action`. Nothing is inserted
/// into the list; the rows rubber-band and come back by the system's own
/// bounce. The pull's gauge is an overlay in the gap the pull opens; the
/// spinner while refreshing is the title's (AgentsView's bar).
struct PullToRefresh: ViewModifier {
    let refreshing: Bool
    let action: () -> Void
    static let threshold: CGFloat = 70

    /// How far above the resting top the content is pulled, in points.
    @State private var pull: CGFloat = 0
    @State private var dragging = false
    @State private var armed = false
    /// Let go armed: the refresh waits until the bounce has brought the
    /// rows back to the top. Rows reordered or refetched while the list is
    /// still moving made the collection view re-anchor and rest 110 pt
    /// down (phone, iOS 27.2.1).
    @State private var pending = false

    private var driving: Bool {
        #if DEBUG
        if PullDriver.shared.active { return true }
        #endif
        return dragging
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                -(geo.contentOffset.y + geo.contentInsets.top)
            } action: { _, new in
                pull = new
                if driving, !refreshing {
                    if new >= Self.threshold { armed = true } else if new < Self.threshold - 20 { armed = false }
                }
                if pending, !driving, new <= 0.5 { fire() }
            }
            // Back at the top never reported (a geometry that did not
            // change): fire anyway.
            .task(id: pending) {
                guard pending else { return }
                try? await Task.sleep(for: .seconds(1.5))
                if pending { fire() }
            }
            .onScrollPhaseChange { old, new in
                dragging = new == .interacting
                if old == .interacting, new != .interacting { release() }
            }
            #if DEBUG
            .onChange(of: PullDriver.shared.active) { if !PullDriver.shared.active { release() } }
            .onChange(of: refreshing, initial: true) { PullDriver.shared.refreshing = refreshing }
            #endif
            .sensoryFeedback(.impact(weight: .light), trigger: armed) { !$0 && $1 }
            .overlay(alignment: .top) {
                // Fills to the threshold as the gap opens; nothing when idle.
                let shown = (driving || pending) && !refreshing && pull > 12
                Circle()
                    .trim(from: 0, to: min(pull / Self.threshold, 1))
                    .stroke(armed ? Theme.Palette.primary : Theme.Palette.muted,
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 20, height: 20)
                    .offset(y: max(0, (pull - 20) / 2))
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(false)
            }
    }

    private func release() {
        let go = armed && !refreshing
        armed = false
        guard go else { return }
        pending = true
        if pull <= 0.5 { fire() }
    }

    private func fire() {
        pending = false
        guard !refreshing else { return }
        #if DEBUG
        PullDriver.shared.fired += 1
        #endif
        action()
    }
}
#endif

#if DEBUG && os(iOS)
import UIKit

/// The scripted pull (ListPullProbe): stands in for the finger being down,
/// which a programmatic contentOffset cannot set; PullToRefresh reads it as
/// it reads the scroll phase.
@MainActor @Observable final class PullDriver {
    static let shared = PullDriver()
    var active = false
    /// A scripted scroll is under way (the finger or its fling, for
    /// StaysAtTop); set back once it has settled.
    var moving = false
    /// Refreshes the pull fired, and whether one is running (for the log).
    var fired = 0
    var refreshing = false
}

@MainActor enum ListPullProbe {
    static func scroll(in view: UIView) -> UICollectionView? {
        // The list column: the leftmost collection view on screen (a
        // rotation leaves the stack's list behind, hidden).
        var found: [UICollectionView] = []
        func walk(_ v: UIView) {
            if v.isHidden || v.alpha < 0.01 { return }
            if let c = v as? UICollectionView, c.window != nil, c.bounds.height > 100,
               c.convert(c.bounds, to: nil).intersects(c.window!.bounds) { found.append(c) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found.min { $0.convert(CGPoint.zero, to: nil).x < $1.convert(CGPoint.zero, to: nil).x }
    }

    // TMUX2_TEST_LISTCYCLE=<seconds>: that long after launch, the plan in
    // TMUX2_TEST_CYCLES (default pull,scroll,pull,scroll; `pullN,scrollN`
    // repeats) runs. "pull": the content dragged past the top as a finger
    // would (contentOffset, PullDriver standing in for the touch), let go,
    // the system bounce back to the top, our refresh firing. "scroll": down
    // 400 pt and back. At rest after each, `measure` logs the geometry and
    // PASS/FAIL (first row top >= bar bottom) ("cycle:" lines, also
    // Documents/listcycle.log).
    static var logURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "listcycle.log")
    }

    static func say(_ line: String) {
        print("cycle: " + line)
        guard let url = logURL else { return }
        let text = String(format: "%.2f ", Date().timeIntervalSince1970) + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    /// The top scroll-edge pocket over the list (iOS 26), as "y..y alpha".
    static func pocket(over list: UIScrollView) -> String {
        let frame = list.convert(list.bounds, to: nil)
        var out: [String] = []
        func walk(_ v: UIView) {
            if ["_UIScrollPocket", "ScrollEdgeEffectView"].contains(String(describing: type(of: v))) {
                let f = v.convert(v.bounds, to: nil)
                if f.midX > frame.minX, f.midX < frame.maxX, f.minY < frame.midY {
                    out.append("\(Int(f.minY))..\(Int(f.maxY)) a\(String(format: "%.2f", v.alpha)) h\(v.isHidden ? 1 : 0)")
                }
            }
            v.subviews.forEach(walk)
        }
        if let window = list.window { walk(window) }
        return out.isEmpty ? "none" : out.joined(separator: ",")
    }

    /// Every view in the pocket and the refresh control, with what makes
    /// it visible: frame in the window, alpha, hidden, background.
    static func dumpTop(_ list: UIScrollView, _ step: String) {
        func walk(_ v: UIView, _ depth: Int, _ path: String) {
            let f = v.convert(v.bounds, to: nil)
            let bg = v.backgroundColor.map { String(format: "bg%.2f", $0.cgColor.alpha) } ?? "-"
            say("\(step) dump \(String(repeating: ".", count: depth))\(type(of: v)) \(Int(f.minY))..\(Int(f.maxY)) x\(Int(f.minX))-\(Int(f.maxX)) "
                + "a\(String(format: "%.2f", v.alpha)) h\(v.isHidden ? 1 : 0) \(bg) layerOp\(String(format: "%.2f", v.layer.opacity)) filters\(v.layer.filters?.count ?? 0)")
            if depth < 6 { v.subviews.forEach { walk($0, depth + 1, path) } }
        }
        if let control = list.refreshControl { walk(control, 0, "") }
        let frame = list.convert(list.bounds, to: nil)
        func find(_ v: UIView) {
            if ["_UIScrollPocket", "ScrollEdgeEffectView"].contains(String(describing: type(of: v))) {
                let f = v.convert(v.bounds, to: nil)
                if f.midX > frame.minX, f.midX < frame.maxX { walk(v, 0, "") }
            }
            v.subviews.forEach(find)
        }
        if let window = list.window { find(window) }
    }

    /// The window as drawn, to Documents/snap-<name>.png.
    static func snap(_ name: String) {
        guard let window = window(), let folder = logURL?.deletingLastPathComponent() else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        try? image.pngData()?.write(to: folder.appending(path: "snap-\(name).png"))
    }

    static func window() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        if let key = windows.first(where: \.isKeyWindow) { return key }
        // Not key (screen off, app behind): say why, measure anyway.
        say("no key window: scenes \(scenes.map { "\($0.activationState.rawValue) \(Int($0.coordinateSpace.bounds.width))x\(Int($0.coordinateSpace.bounds.height)) h\($0.traitCollection.horizontalSizeClass.rawValue)" })")
        return windows.first { $0.windowLevel == .normal && !$0.isHidden }
    }

    static func measure(_ step: String, full: Bool = true) {
        guard let window = window(), let list = scroll(in: window) else { say("\(step): no list"); return }
        let listFrame = list.convert(list.bounds, to: nil)
        var bars: [UINavigationBar] = []
        func walkBars(_ v: UIView) { if let b = v as? UINavigationBar { bars.append(b) }; v.subviews.forEach(walkBars) }
        walkBars(window)
        let bar = bars.filter { !$0.isHidden && $0.window != nil }
            .min { abs($0.convert(CGPoint.zero, to: nil).x - listFrame.minX) < abs($1.convert(CGPoint.zero, to: nil).x - listFrame.minX) }
        let barFrame = bar.map { $0.convert($0.bounds, to: nil) } ?? .zero
        // Rows: cells sorted by their top, the strip (item 0) left out.
        let cells = list.visibleCells.map { ($0, $0.convert($0.bounds, to: nil)) }
            .filter { $0.1.height > 1 }.sorted { $0.1.minY < $1.1.minY }
        let rows = cells.prefix(3).map { "\(Int($0.1.minY))..\(Int($0.1.maxY))" }.joined(separator: " ")
        // The first agent row: the first cell whose top is at or below the
        // list's content top (offset + inset), as a user would see it.
        let i = list.adjustedContentInset, s = list.safeAreaInsets
        let refresh = list.refreshControl.map { "refresh \($0.isRefreshing ? "on" : "off") \(Int($0.convert($0.bounds, to: nil).minY))..\(Int($0.convert($0.bounds, to: nil).maxY)) a\($0.alpha)" } ?? "refresh none"
        say("\(step): offset \(list.contentOffset.y) adjInset \(i.top)/\(i.bottom) contentInset \(list.contentInset.top) "
            + "safe \(s.top)/\(s.bottom) listFrame \(Int(listFrame.minY))..\(Int(listFrame.maxY)) x\(Int(listFrame.minX))-\(Int(listFrame.maxX)) "
            + "bar \(Int(barFrame.minY))..\(Int(barFrame.maxY)) rows \(rows) \(refresh) pocket \(pocket(over: list))")
        if step.hasSuffix("rest") || step == "start" {
            let firstTop = cells.first?.1.minY ?? -1
            // And at the very top: a row that only happens to line up with
            // the bar is not the first one.
            let ok = firstTop >= barFrame.maxY - 0.5 && abs(list.contentOffset.y + i.top) < 0.5
            say("verdict \(step): \(ok ? "PASS" : "FAIL") offset \(list.contentOffset.y) adjInset \(i.top) "
                + "bar bottom \(barFrame.maxY) first row top \(firstTop) window \(Int(window.bounds.width))x\(Int(window.bounds.height))")
        }
        if !full { return }
        // Opaque things over the list's top 140 pt that are not the list's
        // own content: what covers the first rows.
        let probe = CGRect(x: listFrame.minX + 20, y: barFrame.maxY + 2, width: listFrame.width - 40, height: 100)
        var found: [String] = []
        func walk(_ v: UIView, depth: Int) {
            if v.isHidden || v.alpha < 0.01 || v is UICollectionViewCell { return }
            let f = v.convert(v.bounds, to: nil)
            if f.intersects(probe), f.width < window.bounds.width * 0.9 || f.height < 300, v !== list,
               (v.backgroundColor.map { $0.cgColor.alpha > 0.05 } ?? false) || v.layer.contents != nil
                || String(describing: type(of: v)).contains("Effect") || String(describing: type(of: v)).contains("Pocket")
                || String(describing: type(of: v)).contains("Background") {
                found.append("\(type(of: v)) \(Int(f.minY))..\(Int(f.maxY)) x\(Int(f.minX))-\(Int(f.maxX))")
            }
            if depth < 40 { v.subviews.forEach { walk($0, depth: depth + 1) } }
        }
        walk(window, depth: 0)
        say("\(step): over-top: " + (found.isEmpty ? "none" : found.joined(separator: " | ")))
        // The view hit at the first row's place, just under the bar.
        let point = CGPoint(x: listFrame.midX, y: barFrame.maxY + 12)
        if let hit = window.hitTest(point, with: nil) {
            var chain: [String] = []
            var v: UIView? = hit
            while let cur = v, chain.count < 6 { chain.append("\(type(of: cur))"); v = cur.superview }
            say("\(step): hit@\(Int(point.y)): " + chain.joined(separator: " < "))
        }
    }

    /// TMUX2_TEST_UIKITANIM: the scripted bounce and the way back up as
    /// UIKit's `setContentOffset(animated:)`, as the runs before Nov 19
    /// did. Not what a finger does: that animation goes on from wherever
    /// the list is put meanwhile, and any List update while it runs from
    /// past the top puts the list at the top, so it ended ~100 pt down
    /// (26.0 simulator, 27.2.1 phone: "fired at -82, rested at +17.7").
    static let uikitAnimation = ProcessInfo.processInfo.environment["TMUX2_TEST_UIKITANIM"] != nil

    /// Back to the top as a finger's bounce or a fling into the top does:
    /// each frame a step toward the top as it is now, so the list ends
    /// there whatever moves it on the way.
    static func springBack(_ list: UIScrollView) async {
        for _ in 0..<90 {
            let top = -list.adjustedContentInset.top
            let off = list.contentOffset.y
            // Offsets round to the pixel: the last point is a step of its own.
            let next = top + (off - top) * 0.78
            if abs(next - top) < 1 { list.contentOffset.y = top; return }
            list.contentOffset.y = next
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// One run per launch: a rotation rebuilds the view (stack to split) and
    /// starts the hook again.
    static var ran = false

    static func cycles(after seconds: Double) async {
        if let url = logURL { try? FileManager.default.removeItem(at: url) }
        // TMUX2_TEST_LANDSCAPE: the scene turned (an iPhone's regular-width
        // split, as the unfolded Duo), from inside the app.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_LANDSCAPE"] != nil,
           let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { say("rotate: \($0)") }
        }
        // TMUX2_TEST_REGULAR: regular width AND height on an iPhone, the
        // unfolded Duo's traits (669x951 pt, iPhone idiom).
        if ProcessInfo.processInfo.environment["TMUX2_TEST_REGULAR"] != nil {
            for window in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
                window.traitOverrides.horizontalSizeClass = .regular
                window.traitOverrides.verticalSizeClass = .regular
            }
        }
        try? await Task.sleep(for: .seconds(seconds))
        // On the phone: the app must be in front with the list on screen
        // (unlocked); else say what is there and stop, to be run later.
        for i in 0..<4 {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let key = scene?.windows.first(where: \.isKeyWindow)
            if scene?.activationState == .foregroundActive, let key, scroll(in: key) != nil { break }
            say("waiting: scene \(scene?.activationState.rawValue ?? -1) key \(key != nil) "
                + "size \(Int(scene?.coordinateSpace.bounds.width ?? 0))x\(Int(scene?.coordinateSpace.bounds.height ?? 0)) "
                + "h\(scene?.traitCollection.horizontalSizeClass.rawValue ?? -1) v\(scene?.traitCollection.verticalSizeClass.rawValue ?? -1)")
            if i == 3 { say("not in front: done"); return }
            try? await Task.sleep(for: .seconds(1))
        }
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            say("scene \(Int(scene.coordinateSpace.bounds.width))x\(Int(scene.coordinateSpace.bounds.height)) "
                + "h\(scene.traitCollection.horizontalSizeClass.rawValue) v\(scene.traitCollection.verticalSizeClass.rawValue) "
                + "ios \(UIDevice.current.systemVersion) scale \(scene.traitCollection.displayScale)")
        }
        measure("start")
        if let w = window(), let list = scroll(in: w) { dumpTop(list, "start") }
        say("grouping \(UserDefaults.standard.string(forKey: "grouping") ?? "default")")
        say("rest 0 start")
        try? await Task.sleep(for: .seconds(0.5))
        // `pull10,scroll10` = pull,scroll ten times over.
        var plan: [String] = []
        let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_CYCLES"] ?? "pull,scroll,pull,scroll"
        let parts = spec.split(separator: ",").map(String.init)
        if let times = parts.first.flatMap({ Int($0.drop { !$0.isNumber }) }), parts.allSatisfy({ $0.hasSuffix("\(times)") }) {
            let kinds = parts.map { String($0.prefix { !$0.isNumber }) }
            for _ in 0..<times { plan += kinds }
        } else {
            plan = parts
        }
        for (n, kind) in plan.enumerated() {
            guard let window = window(), let list = scroll(in: window) else { say("no list"); return }
            switch kind {
            case "pull":
                // As a finger: the content dragged down past the top beyond
                // the threshold, let go, the bounce back to the top.
                let top = -list.adjustedContentInset.top
                let fired = PullDriver.shared.fired
                PullDriver.shared.moving = true
                PullDriver.shared.active = true
                for step in 1...10 {
                    list.contentOffset.y = top - CGFloat(step) * 11
                    try? await Task.sleep(for: .milliseconds(16))
                }
                if n == 0 { snap("pulled") }
                PullDriver.shared.active = false
                if uikitAnimation {
                    list.setContentOffset(CGPoint(x: 0, y: top), animated: true)
                } else {
                    Task { @MainActor in await springBack(list) }
                }
                // Fires once the bounce is back at the top.
                var waited = 0
                var bounce: [String] = []
                while PullDriver.shared.fired == fired, waited < 40 {
                    try? await Task.sleep(for: .milliseconds(25)); waited += 1
                    bounce.append(String(format: "%.1f", list.contentOffset.y))
                }
                // Back at the top: the fling is over, as the phase going idle.
                PullDriver.shared.moving = false
                say("\(n) bounce: \(bounce.joined(separator: " "))")
                say("\(n) pull: fired \(PullDriver.shared.fired > fired) after \(waited * 25)ms at offset \(list.contentOffset.y) "
                    + "refreshing \(PullDriver.shared.refreshing) insets top \(list.adjustedContentInset.top) "
                    + "refreshControl \(list.refreshControl == nil ? "none" : "SOME")")
                if n == 0 { snap("refreshing") }
                var during: [String] = []
                for _ in 0..<40 where PullDriver.shared.refreshing {
                    try? await Task.sleep(for: .milliseconds(25))
                    during.append(String(format: "%.1f%@", list.contentOffset.y, PullDriver.shared.refreshing ? "" : "!"))
                }
                say("\(n) during: \(during.joined(separator: " "))")
                say("\(n) pull: refresh over at offset \(list.contentOffset.y)")
            case "refresh", "spin":
                // At rest, no pull: the whole refresh, or only its spinner
                // in the bar; traced.
                let before = list.contentOffset.y
                if kind == "refresh" { ListChurn.shared.refreshes += 1 } else { ListChurn.shared.spins += 1 }
                var trace: [String] = []
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(25))
                    trace.append(String(format: "%.1f", list.contentOffset.y))
                }
                say("\(n) \(kind): \(before) -> \(trace.joined(separator: " "))")
            case "scroll":
                let top = -list.adjustedContentInset.top
                PullDriver.shared.moving = true
                list.setContentOffset(CGPoint(x: 0, y: top + 400), animated: true)
                try? await Task.sleep(for: .milliseconds(650))
                measure("\(n) scrolled", full: false)
                if uikitAnimation {
                    list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: true)
                    try? await Task.sleep(for: .milliseconds(650))
                } else {
                    await springBack(list)
                }
                PullDriver.shared.moving = false
            case "animnone", "animgrow", "animspin", "animtick":
                // A scroll animation with an update 60 ms into it: rows that
                // change, the bar's spinner, or nothing. It must land 300 pt
                // down, where it was sent.
                let top = -list.adjustedContentInset.top
                // TMUX2_TEST_ANIMBACK: from 110 pt past the top back to it (a
                // pull's bounce), instead of down.
                let back = ProcessInfo.processInfo.environment["TMUX2_TEST_ANIMBACK"] != nil
                PullDriver.shared.moving = true
                if back {
                    list.contentOffset.y = top - 110
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let target = back ? top : top + 300
                list.setContentOffset(CGPoint(x: 0, y: target), animated: true)
                var trace: [String] = []
                for step in 0..<28 {
                    try? await Task.sleep(for: .milliseconds(20))
                    if step == 2 {
                        switch kind {
                        case "animgrow": _ = ListChurn.shared.apply("grow")
                        case "animspin": ListChurn.shared.spins += 1
                        case "animtick": ListChurn.shared.ticks += 1
                        default: break
                        }
                        trace.append("|")
                    }
                    trace.append(String(format: "%.0f", list.contentOffset.y))
                }
                say("\(n) \(kind): target \(target) landed \(list.contentOffset.y) \(abs(list.contentOffset.y - target) < 1 ? "OK" : "OFF") \(trace.joined(separator: " "))")
                list.setContentOffset(CGPoint(x: 0, y: top), animated: false)
                try? await Task.sleep(for: .milliseconds(200))
                PullDriver.shared.moving = false
                continue
            case "home":
                // Back at the top at once, so one failure does not carry
                // into the next step.
                PullDriver.shared.moving = true
                list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
                try? await Task.sleep(for: .milliseconds(100))
                PullDriver.shared.moving = false
                try? await Task.sleep(for: .milliseconds(50))
                continue
            case "down", "up":
                // Left scrolled down (the rule must not move it), or back.
                let top = -list.adjustedContentInset.top
                PullDriver.shared.moving = true
                list.setContentOffset(CGPoint(x: 0, y: kind == "down" ? top + 300 : top), animated: true)
                try? await Task.sleep(for: .milliseconds(650))
                PullDriver.shared.moving = false
                say("\(n) \(kind): offset \(list.contentOffset.y)")
                continue
            default:
                // TMUX2_TEST_CHURN: the rows change while the list rests;
                // the first frames after it traced (offset, content height,
                // the topmost cell's item and its top in the content).
                guard ListChurn.on else { break }
                func frame() -> String {
                    let top = list.indexPathsForVisibleItems.compactMap { path in
                        list.layoutAttributesForItem(at: path).map { (path, $0.frame) }
                    }.filter { $0.1.height > 1 }.min { $0.1.minY < $1.1.minY }
                    return "\(String(format: "%.1f", list.contentOffset.y))/\(Int(list.contentSize.height))"
                        + "/\(top.map { "\($0.0.section).\($0.0.item)@\(Int($0.1.minY))" } ?? "-")"
                }
                let corrections = ListChurn.shared.corrections
                let before = frame()
                if kind == "nudge" {
                    // What iOS 27 did on a data change: the content moved
                    // with no touch. The rule must put it back.
                    list.contentOffset.y += 40
                    say("\(n) nudge: +40")
                } else {
                    say("\(n) \(ListChurn.shared.apply(kind))")
                }
                if kind.hasPrefix("fix") { try? await Task.sleep(for: .milliseconds(100)); continue }
                var trace: [String] = []
                for _ in 0..<8 {
                    try? await Task.sleep(for: .milliseconds(16))
                    trace.append(frame())
                }
                say("\(n) trace: \(before) -> \(trace.joined(separator: " ")) corrections +\(ListChurn.shared.corrections - corrections) fix \(ListChurn.shared.fix)")
            }
            try? await Task.sleep(for: .milliseconds(kind == "scroll" ? 850 : 500))
            measure("\(n) \(kind) rest", full: false)
        }
        say("done: \(plan.count) cycles")
    }
}
#endif
