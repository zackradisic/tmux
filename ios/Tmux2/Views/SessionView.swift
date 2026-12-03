#if os(iOS)
import PhotosUI
#endif
import SwiftUI

private struct Source: Hashable {
    var path: String?
    var online: Bool
}

struct SessionView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif
    let agent: Agent

    @State private var items: [Item] = []
    @State private var capture = ""
    @State private var draft = ""
    /// The composer was emptied by a send: its draft stays stored until
    /// the send goes through.
    @State private var sendingClears = false
    @State private var draftLoaded = false
    /// The caret, so dictated text goes where it is (`VoiceButton`).
    @State private var selection: TextSelection?
    @State private var problem: String?
    @State private var loaded = false
    @FocusState private var typing: Bool
    #if os(iOS)
    @State private var picks: [PhotosPickerItem] = []
    #endif
    /// Files going out with the next message, shown above the text.
    @State private var photos: [OutgoingFile] = []
    /// Videos being compressed for the composer.
    @State private var preparing: [Preparing] = []
    /// The send under way: its upload share, and the task Cancel stops.
    @State private var uploading: Double?
    @State private var sendTask: Task<Void, Never>?
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var stopping = false
    /// Stop asked on an Antigravity agent with subagents running: how many
    /// (its cancel stops them all, so it is confirmed first).
    @State private var stopAll: Int?
    @State private var testsRan = false
    /// Messages sent from here until the transcript shows them, each with
    /// where it is (`Delivery`).
    @State private var outbox: [Outgoing] = []
    /// The status line under the queue (z3's `say`): what the last send,
    /// steer or queue change did; it fades after a few seconds.
    @State private var note: String?
    @State private var noteTask: Task<Void, Never>?
    /// A queued message being edited in the composer: its qid, its file
    /// count, and the draft that was there before.
    @State private var queueEditing: QueueEdit?
    /// "+N more" opened.
    @State private var queueExpanded = false
    /// Steered or deleted here, hidden until the row's next `queue` drops it.
    @State private var queueGone: Set<String> = []
    /// The last delete, for Undo (a few seconds).
    @State private var queueUndo: (QueuedMessage, Date)?
    @State private var oldest: String?
    @State private var more = false
    @State private var settled = false
    @State private var paging = false
    /// Ticks the header's "Working 1m 05s" while the agent works.
    @State private var now = Date.now
    /// The working line's list, opened or closed here; nil = as last left
    /// in this chat (`TaskListMemory`).
    @State private var tasksOpen: Bool?
    /// Pictures and videos the transcript names, read through the daemon.
    @State private var media: MediaFiles?

    private var row: Agent { fleet.current(agent) }
    /// A new chat not started yet (NewChats): its settings in place of a
    /// transcript, started by the first send.
    private var isDraft: Bool { NewChats.isDraft(agent) }
    @State private var starting = false
    @State private var startProblem: String?
    /// The composer's height (ComposerSize), the handle's live drag, and the
    /// view's height that "half the screen" is measured from.
    /// Showing the cached tail while the daemon's answer is on its way.
    @State private var refreshing = false
    @State private var boxSize = ComposerSize.one
    @State private var boxDrag: CGFloat = 0
    @State private var viewHeight: CGFloat = 700
    /// Notes / Terms over the chat (NotebookViews), from the bar's button.
    @State private var notebook: NotebookScreen.Tab?
    /// The terminal on this agent's machine and folder (ShellViews).
    @State private var terminalOpen = false
    /// The fork sheet (ForkViews): the whole chat, or from a message.
    @State private var forking: ForkRequest?
    /// The model of the latest reply: `/model` can change it mid-session.
    private var model: String? { items.last { $0.model != nil }?.model }
    private var link: (any AgentSource)? { fleet.source(for: agent) }

    // `body` is split in pieces the type checker solves one at a time: as
    // one chain of ~50 modifiers it took ~20 s to type-check. Same
    // modifiers in the same order: feed, then each group in turn.
    var body: some View {
        draftHooks(mediaHooks(chrome(framed(feed.environment(\.answerableQuestion, answerableQuestion)))))
            .modifier(ChatNotebook(agent: row, showing: $notebook,
                                   fork: row.canForkAtMessage && !isDraft ? { at in forking = ForkRequest(at: at) } : nil))
            .modifier(ChatFork(agent: row, request: $forking))
            .modifier(ChatShell(agent: row, terminalOpen: $terminalOpen, prefill: { text in
                draft = draft.isEmpty ? text : draft + "\n\n" + text
            }))
    }

    /// The card above the composer answers the pending question.
    private var answerableQuestion: Bool {
        guard let request = row.request, !request.isPermission, let link else { return false }
        return link.canAnswer(row)
    }

    /// The transcript's scroll view.
    private var feed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: opening at the bottom needs the real height, and a
                // lazy stack's guess jumps past its rows to an empty screen.
                // Its length is held down by loading pages as you scroll up.
                VStack(alignment: .leading, spacing: 0) {
                    if more {
                        ProgressView().frame(maxWidth: .infinity).padding(.bottom, Theme.Space.lg).id("top")
                    }
                    let turns = Turn.split(items)
                    ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                        // The last turn stays open while the agent works or
                        // waits on the user; any turn with a call still
                        // running stays open.
                        TurnView(turn: turn, live: turn.running || index == turns.count - 1
                                 && (working || !row.isEnded && row.status == "needs_input"))
                            .id(turn.id)
                    }
                    if isDraft && items.isEmpty {
                        if let startProblem {
                            startFailed(startProblem)
                        } else if starting {
                            ProgressView("Starting…").frame(maxWidth: .infinity).padding(.top, Theme.Space.section)
                        } else {
                            NewChatHero(agent: agent, source: link as? any DaemonSource)
                        }
                    }
                    if items.isEmpty && !capture.isEmpty {
                        Text(capture).font(.role(.code)).textSelection(.enabled)
                    }
                }
                // T3's feed: 16 pt gutters on a phone, 20 split; the
                // column centred and capped on a wide window.
                .padding(.horizontal, regular ? Theme.Space.xl : Theme.Space.gutter)
                .padding(.top, Theme.Space.md)
                .environment(\.agentNames, Item.agentNames(items))
                .frame(maxWidth: Theme.Measure.chat)
                .frame(maxWidth: .infinity)
                Color.clear.frame(height: 1).id("end")
            }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y < 400 } action: { _, near in
                if near { earlier(proxy) }
            }
            .onChange(of: loaded) { settle(proxy) }
        }
    }

    /// The loading notice over the feed, the banner, and the composer below it.
    private func framed(_ content: some View) -> some View {
        content
        .overlay {
            if !loaded && !(isDraft && link?.state == .online) {
                switch link?.state {
                case .failed(let why): Notice(symbol: "wifi.slash", title: "Can't connect", detail: why)
                case .offline: Notice(symbol: "wifi.slash", title: "You are offline")
                case .notRunning(let command):
                    Notice(symbol: "bolt.horizontal.circle", title: "agenthubd is not running",
                           detail: "Start it with \(command). This reconnects on its own.")
                default: Notice(symbol: "", title: "Loading the conversation", spinning: true)
                }
            } else if items.isEmpty && capture.isEmpty && !isDraft {
                Notice(symbol: "text.bubble", title: "Nothing to show yet",
                       detail: "The conversation shows here once the agent writes to it.")
            }
        }
        .safeAreaInset(edge: .top) { banner }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: Theme.Space.sm) {
                tasks
                if let request = row.request, let link, link.canAnswer(row) {
                    RequestCard(request: request, inTerminal: row.owned == false, draft: $draft) { answer in
                        try await link.answer(row, answer)
                        if answer.decision == "deny" { draft = "" }
                    }
                    .id(request.id)
                }
                outgoing
                queueStrip
                noteLine
                if isDraft && !starting { NewChatControls(agent: agent) }
                attachments
                composer
            }
            .frame(maxWidth: Theme.Measure.composer)
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.Space.sm)
            // The feed scrolls up behind a solid ground: nothing shows
            // through under the composer, only a short fade above it.
            .background(alignment: .top) {
                VStack(spacing: 0) {
                    LinearGradient(colors: [Theme.Palette.ground.opacity(0), Theme.Palette.ground],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: Theme.Space.md)
                        .offset(y: -Theme.Space.md)
                        .padding(.bottom, -Theme.Space.md)
                    Theme.Palette.ground
                }
                .ignoresSafeArea()
            }
        }
    }

    /// The ground, the navigation bar and its toolbar.
    private func chrome(_ content: some View) -> some View {
        content
        .background(Theme.Palette.ground)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewHeight = $0 }
        .onAppear { boxSize = ComposerSize.of(agent.key) }
        .onChange(of: boxSize) { ComposerSize.set(boxSize, for: agent.key) }
        // What was steered or deleted here stays hidden until the row's
        // queue no longer lists it.
        .onChange(of: row.queue) {
            let live = Set((row.queue ?? []).map(\.qid))
            queueGone = queueGone.filter { live.contains($0) }
        }
        .confirmationDialog(stopAll.map { "Stopping also stops \($0) running subagent\($0 == 1 ? "" : "s")" } ?? "",
                            isPresented: Binding(get: { stopAll != nil }, set: { if !$0 { stopAll = nil } }),
                            titleVisibility: .visible) {
            Button("Stop everything", role: .destructive) { stop(force: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Antigravity cannot stop the turn alone. To redirect it and keep the subagents, send a message and hold Send for Steer.")
        }
        .navigationTitle(isDraft ? "New chat" : row.title)
        .navigationSubtitle(isDraft ? "" : stateLine)
        #if os(macOS)
        // One small line in the bar (title · state · node · model), not
        // the window's two-line title.
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .navigation) { headerLine }
                .sharedBackgroundVisibility(.hidden)
        }
        #endif
        // An opaque header: the conversation scrolls under it, not
        // through it (as the composer's ground below).
        #if os(iOS)
        // Resolved here, by the app's scheme, not by the bar: an iOS 26 bar
        // takes a light look over bright content (a picture under it), and
        // a dynamic colour then resolved to white in a dark app.
        .toolbarBackground(Theme.Palette.fixedGround(scheme), for: .navigationBar)
        .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        .toolbarColorScheme(scheme, for: .navigationBar)
        #else
        // The Mac's title bar spans both columns: a toolbar background
        // would paint the sidebar's top white (light) or chat-coloured
        // (dark). The chat's own ground covers its part of the bar instead,
        // so the conversation still scrolls under an opaque header.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .overlay(alignment: .top) {
            Color.clear.frame(height: 0)
                .background(Theme.Palette.ground.ignoresSafeArea(edges: .top))
                .allowsHitTesting(false)
        }
        #endif
        .scrollEdgeEffectStyle(.hard, for: .top)
        .task(id: working) {
            // The header's clock, once a second while the turn runs.
            while working, !Task.isCancelled {
                now = .now
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: row.harnessID) {
            // Another harness's models and modes come from `new_chat`.
            guard !row.isClaude, !isDraft, NewChats.shared.nodes[row.host] == nil,
                  let daemon = link as? any DaemonSource, daemon.state == .online, link?.canSet(row) == true else { return }
            await NewChats.shared.load(daemon)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                if fleet.daemon != nil {
                    NotebookButton(showing: $notebook)
                }
                Button("Terminal", systemImage: "apple.terminal") { terminalOpen = true }
                    .help("A terminal on this agent's machine, in its folder")
                if let link, link.canSet(row) || (row.canForkHere && !isDraft) {
                    settingsMenu(link)
                }
                if let link, link.canInterrupt(row) {
                    // Any agent: the daemon says why when it cannot.
                    Button("Stop", systemImage: "stop.circle") { stop() }
                        .help("Stop the running turn")
                        .disabled(stopping || link.state != .online)
                }
                if row.isClaude, row.remote != true, !row.isEnded {
                    Button("Open in Claude", systemImage: "arrow.up.forward.app") { openInClaude() }
                }
            }
            // Plain icons on the Mac, no glass capsule around them.
            .sharedBackgroundVisibility(Theme.pick(.automatic, mac: .hidden))
        }
    }

    /// The photo picker, the transcript's loading, and its pictures and videos.
    private func mediaHooks(_ content: some View) -> some View {
        content
        #if os(iOS)
        .onChange(of: picks) { attach() }
        .photosPicker(isPresented: $choosingPhotos, selection: $picks, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
        #endif
        // Runs again on every reconnect: the follow dies with the socket,
        // and a list served from cache opens before ssh is up.
        .task(id: Source(path: row.transcript_path, online: link?.state == .online)) {
            if link?.state == .online, !isDraft { await load() }
        }
        .onDisappear { link?.unfollow(row) }
        .environment(\.media, media)
        .onAppear { if media == nil { media = MediaFiles(agent: row, source: link as? any DaemonSource) } }
        // First paint from the cache: the last turns as they were, at once;
        // the daemon's answer replaces them when it comes.
        .onAppear {
            guard items.isEmpty, !isDraft else { return }
            if let cached = TranscriptCache.shared.items(row) {
                items = cached
                loaded = true
                refreshing = true
            }
            #if DEBUG
            if DaemonClient.tracing { DaemonClient.trace("open \(row.id) appear, cache \(items.count) items") }
            #endif
        }
        // `media_refs` once the transcript is here, and again a moment
        // after it grows (a turn's Read or `open` lands as a tool item).
        .task(id: loaded ? items.count : -1) {
            guard loaded, !isDraft else { return }
            try? await Task.sleep(for: .milliseconds(items.isEmpty ? 0 : 800))
            await media?.loadRefs()
        }
        .onChange(of: link?.state == .online) { media?.source = link as? any DaemonSource }
        #if os(iOS)
        .fullScreenCover(item: mediaShow) { show in
            if let media { MediaViewer(media: media, paths: show.paths, index: show.index) }
        }
        #else
        .sheet(item: mediaShow) { show in
            if let media {
                MediaViewer(media: media, paths: show.paths, index: show.index)
                    .frame(minWidth: 900, minHeight: 640)
            }
        }
        #endif
    }

    /// The draft per agent, and the scripted checks.
    private func draftHooks(_ content: some View) -> some View {
        content
        // The draft per agent (Drafts): back when the agent is opened again.
        .onAppear {
            guard !draftLoaded else { return }
            draftLoaded = true
            draft = Drafts.shared.text(row.key)
            // T3: a new chat opens with the keyboard up.
            if isDraft { typing = true }
            photos = Drafts.shared.attachments(row.key)
            selection = Drafts.shared.selections[row.key]
        }
        .onChange(of: draft) {
            if sendingClears { sendingClears = false; return }
            Drafts.shared.setText(draft, for: row.key)
        }
        .onChange(of: photos) {
            if sendingClears { return }
            Drafts.shared.setFiles(photos, for: row.key)
        }
        .onChange(of: selection) { Drafts.shared.selections[row.key] = selection }
        #if DEBUG
        // Scripted new chat: its settings, then the first message.
        .task {
            let env = ProcessInfo.processInfo.environment
            guard isDraft, env["TMUX2_TEST_NEWCHAT"] != nil else { return }
            var config = NewChats.shared.config(agent)
            if let cwd = env["TMUX2_TEST_NEWCHAT_CWD"] { config.cwd = cwd }
            if let model = env["TMUX2_TEST_NEWCHAT_MODEL"] { config.model = model }
            if let harness = env["TMUX2_TEST_NEWCHAT_HARNESS"] {
                config.harness = harness == HarnessChoice.claude ? nil : harness
            }
            if let node = env["TMUX2_TEST_NEWCHAT_NODE"] { config.node = node }
            NewChats.shared.set(config, for: agent)
            NewChats.shared.revalidate(agent)
            guard let text = env["TMUX2_TEST_SEND"] else { return }
            try? await Task.sleep(for: .seconds(3))
            draft = text
            send()
        }
        // Scripted checks without synthetic keys: a message to send, or a
        // Stop to press, once the transcript is up.
        .onChange(of: loaded) { runTestHooks() }
        #endif
    }


    #if DEBUG
    /// Scripted checks without synthetic keys: a message to send, or a
    /// Stop to press, once the transcript is up.
    private func runTestHooks() {
        guard loaded, !testsRan else { return }
        testsRan = true
        let env = ProcessInfo.processInfo.environment
        // The composer with text in it, at a size (0 one line, 1 five, 2 half).
        if let text = env["TMUX2_TEST_COMPOSER_TEXT"] {
            draft = text
            selection = TextSelection(insertionPoint: draft.endIndex)
            typing = true
            if let raw = Int(env["TMUX2_TEST_COMPOSER_SIZE"] ?? ""), let size = ComposerSize(rawValue: raw) { boxSize = size }
        }
        // Files for the composer, comma-separated paths.
        if let paths = env["TMUX2_TEST_ATTACH"] {
            let urls = paths.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
            for url in urls where ComposerVideo.isVideo(url) {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
                if (try? FileManager.default.copyItem(at: url, to: copy)) != nil {
                    addVideo(copy, name: url.lastPathComponent, temporary: true)
                }
            }
            add(urls.filter { !ComposerVideo.isVideo($0) }.compactMap(ComposerFiles.fromFile))
        }
        if let text = env["TMUX2_TEST_SEND"], env["TMUX2_TEST_NEWCHAT"] == nil {
            draft = text
            // After any video is ready.
            Task {
                while !preparing.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
                let start = Date()
                send(steer: env["TMUX2_TEST_STEER"] != nil && (link?.canSteer(row) ?? false))
                while sendTask != nil { try? await Task.sleep(for: .milliseconds(100)) }
                Self.testLog("[test] sent in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
            }
        }
        if env["TMUX2_TEST_STOP"] != nil, link?.canInterrupt(row) == true { stop() }
        // The viewer open on a path, as a tap on its link would.
        if let path = env["TMUX2_TEST_VIEW"] {
            let paths = (env["TMUX2_TEST_VIEW_ALL"] ?? path).split(separator: ",").map(String.init)
            Task { try? await Task.sleep(for: .seconds(1)); media?.open(paths, at: path) }
        }
        // A draft left in the composer, unsent.
        if let text = env["TMUX2_TEST_DRAFT"] { draft = text }
        if let decision = env["TMUX2_TEST_ANSWER"], let request = row.request, let link {
            Task { try? await link.answer(row, RequestAnswer(request: request.id, decision: decision)) }
        }
        // A question's answers as JSON, question text to labels.
        if let json = env["TMUX2_TEST_ANSWERS"], let request = row.request, let link,
           let answers = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) {
            Task {
                do {
                    try await link.answer(row, RequestAnswer(request: request.id, answers: answers))
                } catch {
                    problem = error.localizedDescription
                }
            }
        }
    }
    #endif
    #if DEBUG
    /// Scripted runs: stderr, and Documents/test.log (the simulator's
    /// stderr is not easy to reach).
    static func testLog(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
        // The Mac app is not sandboxed: its Documents is the owner's own.
        #if os(macOS)
        let url = URL(fileURLWithPath: "/tmp/z3-test.log")
        #else
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("test.log")
        #endif
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data((line + "\n").utf8)); try? handle.close()
        } else {
            try? Data((line + "\n").utf8).write(to: url)
        }
    }
    #endif

    private var mediaShow: Binding<MediaShow?> {
        Binding(get: { media?.show }, set: { media?.show = $0 })
    }

    /// A refused send says why even while the agent waits for an answer.
    @ViewBuilder private var banner: some View {
        VStack(spacing: 6) {
            reachBanner
            waitingBanner
            if refreshing, link?.state == .online {
                // Unobtrusive: the cached turns stay readable meanwhile.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Updating").font(.role(.small)).foregroundStyle(Theme.Palette.muted)
                }
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Theme.Palette.raised.opacity(0.9), in: Theme.pill)
                .transition(.opacity)
            }
            if let problem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Spacer()
                    // Never a dead end: load the conversation again.
                    Button("Try again") {
                        self.problem = nil
                        Task { await load() }
                    }
                    .buttonStyle(.borderless)
                    .fontWeight(.semibold)
                }
                .font(.io(.footnote))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
            }
        }
    }

    /// Why this conversation cannot be acted on now: the daemon is away,
    /// the agent's node is out of reach, or the agent ended.
    @ViewBuilder private var reachBanner: some View {
        if let link, link.state != .online, link is any DaemonSource {
            note("Not connected to agenthubd: this is what was loaded before. Reconnecting on its own.",
                 "bolt.horizontal.circle", Theme.Palette.warning)
        } else if row.isLinkDown {
            note("\(row.link ?? "Its node")'s link is down"
                 + (row.link_down_since.map { " since \(Date(ms: $0).formatted(date: .omitted, time: .shortened))" } ?? "")
                 + ": nothing can be sent until it is back.", "bolt.horizontal.circle", Theme.Palette.danger)
        } else if row.isEnded {
            HStack {
                note("Ended" + (row.reason.map { " (\($0))" } ?? "") + ". Its conversation is kept.",
                     "moon.zzz", Theme.Palette.muted)
                if row.isClaude || row.harnessID == HarnessChoice.opencode || row.harnessID == HarnessChoice.antigravity,
                   row.cwd != nil, let daemon = link as? any DaemonSource {
                    Button("Resume") { resume(daemon) }
                        .buttonStyle(.bordered)
                        .padding(.trailing)
                }
            }
        }
    }

    /// A banner under the title: a tinted strip, T3's warning/danger
    /// grounds.
    private func note(_ text: String, _ image: String, _ tint: Color) -> some View {
        Label(text, systemImage: image)
            .font(.role(.meta).weight(.medium))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(tint.opacity(0.10), in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Space.gutter)
    }

    /// The ended session again, owned, on the node that ran it.
    private func resume(_ daemon: any DaemonSource) {
        guard let cwd = row.cwd else { return }
        // Claude resumes by its session uuid; OpenCode by the full id.
        let claude = row.isClaude
        let uuid = claude ? row.id.split(separator: ":").last.map(String.init) ?? row.id : row.id
        Task {
            do {
                _ = try await daemon.spawn(SpawnOptions(cwd: cwd, resume: uuid, node: row.link ?? "",
                                                        harness: claude ? "" : row.harnessID))
                problem = nil
            } catch {
                problem = "Resume: \(error.localizedDescription)"
            }
        }
    }

    /// Sent messages not in the transcript yet, with their state (z3's
    /// pending blocks): "sending…", "sent", "queued", or red "not sent:
    /// why" with Retry, Edit and Discard.
    @ViewBuilder private var outgoing: some View {
        let pending = outbox.filter { out in
            out.state.failed || out.text.isEmpty
                || !items.contains { $0.kind == "user" && ($0.text ?? "").contains(out.text.prefix(80)) }
        }
        if !pending.isEmpty {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(pending) { out in
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(out.shown).lineLimit(1).foregroundStyle(.secondary)
                            Label(out.state.failed ? "not sent" : out.state.label, systemImage: out.state.symbol)
                                .foregroundStyle(out.state.failed ? .red : .secondary)
                        }
                        if case .failed(let why) = out.state {
                            Text(why).lineLimit(2).foregroundStyle(.red)
                            HStack(spacing: Theme.Space.md) {
                                Button("Retry") { retry(out) }
                                Button("Edit") { editFailed(out) }
                                Button("Discard", role: .destructive) { discard(out) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .font(.role(.small))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, Theme.Space.lg)
        }
    }

    /// The row's queue, less what was steered or deleted here a moment ago.
    private var queued: [QueuedMessage] { (row.queue ?? []).filter { !queueGone.contains($0.qid) } }

    /// The row's machine runs an agenthub too old to queue: its name.
    private var outdatedNode: String? {
        guard row.link != nil || row.remote == true else { return nil }
        guard SendRules.outdated(canSend: row.allows("send"), canQueue: row.allows("queue"), linkDown: row.isLinkDown) else { return nil }
        return row.link ?? row.host
    }

    /// z3's queue strips, above the composer: the outdated-daemon line, the
    /// paused line with Resume, each held message (steer, edit, move,
    /// delete), "+N more", and the banner while one is being edited.
    @ViewBuilder private var queueStrip: some View {
        let list = queued
        let plan = SendRules.plan(count: list.count, expanded: queueExpanded)
        if outdatedNode != nil || row.queue_paused == true || !list.isEmpty || queueEditing != nil {
            VStack(alignment: .leading, spacing: 0) {
                if let node = outdatedNode {
                    Label(SendWords.outdated(node), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.Palette.needsInput)
                        .padding(.vertical, Theme.Space.xs)
                }
                if row.queue_paused == true {
                    HStack(spacing: Theme.Space.sm) {
                        Text(SendWords.pausedLine).foregroundStyle(Theme.Palette.needsInput)
                        Button("Resume") { queueResume() }.buttonStyle(.borderless)
                        Spacer(minLength: 0)
                        Text(SendWords.pausedDetail).foregroundStyle(Theme.Palette.muted).lineLimit(1)
                    }
                    .padding(.vertical, Theme.Space.xs)
                }
                if !list.isEmpty {
                    HStack {
                        Text("\(list.count) queued").foregroundStyle(Theme.Palette.muted)
                        Spacer(minLength: 0)
                        if plan.more {
                            Button(queueExpanded ? "show fewer" : "+\(list.count - plan.shown) more") { queueExpanded.toggle() }
                                .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, Theme.Space.xs)
                    ForEach(Array(list.prefix(plan.shown))) { q in queueRow(q) }
                }
                if let edit = queueEditing {
                    HStack {
                        Text(SendWords.editing(files: edit.files) + " · Send saves").foregroundStyle(Theme.Palette.accent)
                        Spacer(minLength: 0)
                        Button("Cancel") { queueEditEnd(save: false) }.buttonStyle(.borderless)
                    }
                    .padding(.vertical, Theme.Space.xs)
                }
            }
            .font(.role(.small))
            .lineLimit(1)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
            .background(Theme.Palette.raised, in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Space.gutter)
        }
    }

    private func queueRow(_ q: QueuedMessage) -> some View {
        let all = row.queue ?? []
        let index = all.firstIndex { $0.qid == q.qid } ?? 0
        let ended = row.isEnded
        return HStack(spacing: Theme.Space.sm) {
            Text("↪").foregroundStyle(Theme.Palette.muted)
            Text(q.preview).foregroundStyle(Theme.Palette.text)
            Spacer(minLength: Theme.Space.xs)
            if let note = q.note(ended: ended, editing: queueEditing?.qid == q.qid) {
                Text(note).foregroundStyle(q.error != nil && !ended ? Theme.Palette.danger : Theme.Palette.muted)
            }
            if !ended {
                Button { queueSteer(q) } label: { Label("Steer", systemImage: "arrow.turn.left.up") }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Sends it now, into the running turn")
            }
            Menu {
                Button("Edit", systemImage: "pencil") { queueEditStart(q) }
                if SendRules.moveTarget(from: index, up: true, count: all.count) != nil {
                    Button("Move up", systemImage: "arrow.up") { queueMove(q, up: true) }
                }
                if SendRules.moveTarget(from: index, up: false, count: all.count) != nil {
                    Button("Move down", systemImage: "arrow.down") { queueMove(q, up: false) }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { queueDrop(q) }
            } label: {
                Image(systemName: "ellipsis.circle").contentShape(.rect)
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("Queued message actions")
        }
        .padding(.vertical, Theme.Space.xs)
    }

    /// The status line (z3's `say`), with Undo after a delete.
    @ViewBuilder private var noteLine: some View {
        if let note {
            HStack(spacing: Theme.Space.sm) {
                Text(note).foregroundStyle(note.hasPrefix("not sent") ? Theme.Palette.danger : Theme.Palette.muted)
                if note == SendWords.deleted, queueUndo != nil {
                    Button("Undo") { queueUndoDelete() }.buttonStyle(.borderless)
                }
            }
            .font(.role(.small))
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.gutter)
            .transition(.opacity)
        }
    }

    private func say(_ line: String) {
        note = line
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { note = nil }
        }
    }

    /// A queue op on the daemon; `hide` drops that strip at once (the
    /// row's next `queue` is the truth).
    private func queueCall(hide: String? = nil, _ op: @escaping (any DaemonSource) async throws -> Void) {
        guard let daemon = link as? any DaemonSource else { problem = "This host cannot queue messages"; return }
        if let hide { queueGone.insert(hide) }
        Task {
            do {
                try await op(daemon)
            } catch {
                if let hide { queueGone.remove(hide) }
                problem = error.localizedDescription
            }
        }
    }

    private func queueSteer(_ q: QueuedMessage) {
        guard !row.isEnded else { say(SendWords.endedSteer); return }
        let target = row
        queueCall(hide: q.qid) { try await $0.queueSteer(target, qid: q.qid) }
        say(SendWords.steering)
    }

    private func queueDrop(_ q: QueuedMessage) {
        if queueEditing?.qid == q.qid { queueEditEnd(save: false) }
        let target = row
        queueCall(hide: q.qid) { try await $0.queueDrop(target, qid: q.qid) }
        queueUndo = (q, .now)
        say(SendWords.deleted)
    }

    private func queueMove(_ q: QueuedMessage, up: Bool) {
        let all = row.queue ?? []
        guard let from = all.firstIndex(where: { $0.qid == q.qid }),
              let to = SendRules.moveTarget(from: from, up: up, count: all.count) else { return }
        let target = row
        queueCall { try await $0.queueMove(target, qid: q.qid, to: to) }
    }

    private func queueResume() {
        let target = row
        queueCall { try await $0.queueResume(target) }
        say(SendWords.resuming)
    }

    /// z3's `U`: the deleted message queued again, at the end (no op keeps
    /// its place; its files cannot come back).
    private func queueUndoDelete() {
        guard let (q, at) = queueUndo else { return }
        queueUndo = nil
        guard Date.now.timeIntervalSince(at) < 8 else { say("too late to undo the delete"); return }
        let target = row
        queueCall { daemon in
            _ = try await daemon.deliver(q.text, to: target, priority: "queue", msg: UUID().uuidString.lowercased())
        }
        say(q.files > 0 ? "queued again at the end (its files could not be restored)" : "queued again (at the end of the queue)")
    }

    /// The queued text in the composer, the draft kept aside; Send saves it.
    private func queueEditStart(_ q: QueuedMessage) {
        if queueEditing != nil { queueEditEnd(save: false) }
        queueEditing = QueueEdit(qid: q.qid, files: q.files, savedDraft: draft, savedPhotos: photos)
        draft = q.text
        photos = []
        typing = true
    }

    /// The edit ends: `save` sends `queue_edit` (or, when the message left
    /// the queue meanwhile, keeps the text as a draft to send); the draft
    /// from before comes back either way.
    private func queueEditEnd(save: Bool) {
        guard let edit = queueEditing else { return }
        let text = draft
        let still = (row.queue ?? []).contains { $0.qid == edit.qid }
        if save && !still {
            queueEditing = nil
            say(SendWords.leftQueue)
            return
        }
        if save {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                say("empty: Cancel keeps it, Delete on the strip removes it")
                return
            }
            let target = row
            queueCall { try await $0.queueEdit(target, qid: edit.qid, text: text) }
            say(SendWords.saving)
        } else {
            say("edit cancelled")
        }
        queueEditing = nil
        draft = edit.savedDraft
        photos = edit.savedPhotos
    }

    /// What the banner says: the daemon's `waiting_for` when it says more
    /// than that it waits ("input needed", "dialog open" only restate the
    /// state), else where to answer.
    private var waitingLine: String {
        let generic: Set<String> = ["input needed", "dialog open", "needs input", "waiting"]
        if let reason = row.waiting_for?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty,
           !generic.contains(reason.lowercased()) {
            return reason
        }
        return "Open in the terminal: answer it there"
    }

    /// Waiting with no request on the row: the prompt is only in the
    /// agent's terminal. A request is the card above the composer instead.
    @ViewBuilder private var waitingBanner: some View {
        if row.status == "needs_input", row.request == nil {
            Button { openInClaude() } label: {
                Label(waitingLine, systemImage: "hand.raised")
                    .font(.role(.meta).weight(.medium))
                    .foregroundStyle(Theme.Palette.needsInput)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .background(Theme.Palette.needsInput.opacity(0.10),
                                in: .rect(cornerRadius: Theme.Radius.card, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Theme.Space.gutter)
        } else if let problem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .font(.io(.footnote))
                .foregroundStyle(.red)
                .padding(.horizontal)
        }
    }

    /// The working line: one plain line with how long this turn has run,
    /// then "· 2 subagents ⌄" for what Claude Code lists under its prompt
    /// while it runs (subagents, background shells). Tapping the count
    /// opens that list under the line; closed by default, remembered per
    /// chat while the app runs.
    @ViewBuilder private var tasks: some View {
        let running = items.filter(\.isTask) + rowTasks
        if working || !running.isEmpty {
            let open = tasksOpen ?? TaskListMemory.isOpen(row)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.sm) {
                    if working {
                        ProgressView().controlSize(.mini)
                        if row.isCompacting, let since = row.activity?.since_ms {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text("Compacting… \(Self.clock(context.date.timeIntervalSince(Date(ms: since))))")
                                    .tabularDigits()
                            }
                        } else if let start = turnStart {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text("Working \(Self.clock(context.date.timeIntervalSince(start)))")
                                    .tabularDigits()
                            }
                        } else {
                            Text("Working")
                        }
                    }
                    if !running.isEmpty {
                        Button {
                            let next = !open
                            tasksOpen = next
                            if next { TaskListMemory.open.insert(row.key) } else { TaskListMemory.open.remove(row.key) }
                        } label: {
                            HStack(spacing: Theme.Space.xs) {
                                if working { Text("·") }
                                Text(Self.taskCount(running)).tabularDigits()
                                Image(systemName: "chevron.down")
                                    .imageScale(.small)
                                    .rotationEffect(.degrees(open ? 180 : 0))
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(open ? "Hides the list" : "Shows the list")
                    }
                    if working, !queued.isEmpty {
                        Text("·")
                        Label("\(queued.count) queued", systemImage: "list.number")
                    }
                }
                .font(.role(.meta).weight(.medium))
                .foregroundStyle(Theme.Palette.muted)
                .lineLimit(1)
                .frame(height: 20)
                if open {
                    ForEach(running) { task in
                        HStack(spacing: Theme.Space.sm) {
                            ProgressView().controlSize(.mini)
                            Text(task.type ?? task.name ?? "Task").font(.role(.meta).weight(.semibold))
                            Text(task.summary).font(.role(.meta)).foregroundStyle(Theme.Palette.muted)
                        }
                        .lineLimit(1)
                        .padding(.leading, Theme.Space.xs)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.gutter)
        }
    }

    /// Antigravity's subagents, from the row: they run detached, so no
    /// transcript call stays running while they work. Claude's come from
    /// the transcript alone.
    private var rowTasks: [Item] {
        guard row.harnessID == "antigravity" else { return [] }
        return (row.subagents ?? []).compactMap {
            Item(["key": "subagent:\($0.id)", "kind": "tool", "name": "Agent", "state": "running",
                  "input": ["description": $0.desc ?? "", "subagent_type": $0.type ?? "Subagent"]])
        }
    }

    /// "1 subagent", "2 subagents"; "tasks" once a background shell is
    /// among them.
    static func taskCount(_ running: [Item]) -> String {
        let agents = running.allSatisfy { $0.name == "Agent" || $0.name == "Task" }
        let noun = agents ? "subagent" : "task"
        return "\(running.count) \(noun)\(running.count == 1 ? "" : "s")"
    }


    /// Working, as the daemon says: it parks a turn that only waits on a
    /// background shell (`parked`) and marks a busy session that went
    /// quiet as stale (PROTOCOL.md, row fields), so no guess is made here.
    private var working: Bool {
        row.status == "working" && !row.isEnded
    }

    /// When the running turn began: the daemon's `turn_started_ms`, else
    /// its prompt's time.
    private var turnStart: Date? {
        row.turn_started_ms.map { Date(ms: $0) } ?? items.last { $0.kind == "user" }?.at
    }

    /// The header's second line: the state (with the turn's clock while it
    /// works), the machine, the model.
    /// A fork's source by its title when it is listed, else its short id.
    private var forkSource: String? {
        guard let from = row.forked_from else { return nil }
        if let source = fleet.agents.first(where: { $0.id == from.agent && (from.node == nil || $0.node == from.node) }) {
            return "“\(source.title)”"
        }
        return String(from.agent.split(separator: ":").last?.prefix(8) ?? "")
    }

    private var stateLine: String {
        var state: String
        if row.isEnded {
            state = "Ended"
        } else if let request = row.request {
            state = request.isPermission ? "Needs approval" : "Needs input"
        } else if row.status == "needs_input" {
            state = "Needs input"
        } else if working {
            state = turnStart.map { "Working \(Self.clock(now.timeIntervalSince($0)))" } ?? "Working"
        } else if row.parked == "shell" {
            state = "Idle · background shell"
        } else {
            state = "Idle"
        }
        if row.isLinkDown { state += " · link down" }
        if let from = forkSource { state += " · fork of \(from)" }
        return [state, row.link ?? row.serverName, model.map(Item.modelName)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    #if os(macOS)
    /// The Mac's header: one small line, the title then the state line.
    private var headerLine: some View {
        HStack(spacing: Theme.Space.sm) {
            Text(isDraft ? "New chat" : row.title)
                .font(.role(.ui).weight(.semibold))
                .foregroundStyle(Theme.Palette.heading)
                .lineLimit(1)
            if !isDraft {
                Text(stateLine)
                    .font(.role(.meta))
                    .tabularDigits()
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
            }
        }
        .textSelection(.enabled)
        .padding(.leading, Theme.Space.xs)
    }
    #endif

    /// T3's live format: 42s, then 1m 05s.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return String(format: "%dm %02ds", total / 60, total % 60) }
        return String(format: "%dh %02dm", total / 3600, total % 3600 / 60)
    }

    @ViewBuilder private var attachments: some View {
        if let uploading {
            HStack(spacing: Theme.Space.sm) {
                ProgressView(value: uploading)
                Text("Uploading \(Int(uploading * 100))%").font(.role(.small)).tabularDigits()
                    .foregroundStyle(Theme.Palette.muted)
                Button("Cancel") { sendTask?.cancel() }
                    .buttonStyle(.plain)
                    .font(.role(.small).weight(.semibold))
                    .foregroundStyle(Theme.Palette.link)
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, 6)
        }
        if !photos.isEmpty || !preparing.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(photos) { file in
                        FileThumb(file: file) { photos.removeAll { $0.id == file.id } }
                    }
                    ForEach(preparing) { item in
                        PreparingThumb(item: item) {
                            item.task?.cancel()
                            preparing.removeAll { $0.id == item.id }
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.lg)
                .padding(.top, 6)
            }
            .scrollIndicators(.hidden)
        }
    }

    /// Files can go with a message: through the daemon (`attach`), or the
    /// old host adapter's picture upload.
    private var canAttach: Bool {
        guard let link else { return false }
        return link is any DaemonSource || link.canUpload
    }

    /// A video into the composer: compressed first when over the
    /// daemon's 20 MB, with progress and Cancel.
    private func addVideo(_ url: URL, name: String, temporary: Bool) {
        guard photos.count + preparing.count < limits.maxFiles else { problem = "At most \(limits.maxFiles) files go with one message"; return }
        let item = Preparing(name: name)
        let id = item.id
        preparing.append(item)
        let task = Task {
            defer {
                preparing.removeAll { $0.id == id }
                if temporary { try? FileManager.default.removeItem(at: url) }
            }
            do {
                let started = Date()
                let file = try await ComposerVideo.prepare(url, name: name, limit: limits.maxFile) { share in
                    if let at = preparing.firstIndex(where: { $0.id == id }) { preparing[at].progress = share }
                }
                try Task.checkCancellation()
                #if DEBUG
                Self.testLog("[video] \(name) ready: \(file.data.count) bytes \(file.name) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
                #endif
                add([file])
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
                #if DEBUG
                Self.testLog("[video] \(name): \(error)")
                #endif
            }
        }
        if let at = preparing.firstIndex(where: { $0.id == id }) { preparing[at].task = task }
    }

    #if os(macOS)
    /// Finder files: videos through `addVideo`, the rest as they are.
    private func addURLs(_ urls: [URL]) {
        var rest: [URL] = []
        for url in urls {
            if ComposerVideo.isVideo(url) {
                let scoped = url.startAccessingSecurityScopedResource()
                // Copied out first: the importer's access ends with this call.
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
                let copied = (try? FileManager.default.copyItem(at: url, to: copy)) != nil
                if scoped { url.stopAccessingSecurityScopedResource() }
                if copied { addVideo(copy, name: url.lastPathComponent, temporary: true) } else { problem = "Could not read \(url.lastPathComponent)" }
            } else {
                rest.append(url)
            }
        }
        add(rest.compactMap(ComposerFiles.fromFile))
    }
    #endif

    /// The connected daemon's limits (the old ones without a daemon).
    private var limits: AttachLimits { (link as? any DaemonSource)?.attachLimits ?? AttachLimits() }

    private func add(_ files: [OutgoingFile]) {
        let room = limits.maxFiles - photos.count
        if files.count > room { problem = "At most \(limits.maxFiles) files go with one message" }
        var taken = files.prefix(max(0, room))
        if let big = taken.first(where: { $0.data.count > limits.maxFile }) {
            problem = "\(big.name) is \(AttachLimits.size(big.data.count)); the daemon takes at most \(AttachLimits.size(limits.maxFile)) per file"
            taken.removeAll { $0.data.count > limits.maxFile }
        }
        photos.append(contentsOf: taken)
        let total = photos.reduce(0) { $0 + $1.data.count }
        if total > limits.maxTotal {
            problem = "These files come to \(AttachLimits.size(total)); one message takes at most \(AttachLimits.size(limits.maxTotal)). Remove some before sending."
        }
    }

    /// T3's "+": pictures (the photo library on a phone, files on the Mac)
    /// or what the clipboard holds.
    private var attachMenu: some View {
        Menu {
            #if os(iOS)
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            #else
            Button("Choose Files…", systemImage: "doc") { choosingFiles = true }
            #endif
            Button("Paste", systemImage: "doc.on.clipboard") {
                let pasted = ComposerFiles.fromClipboard()
                if pasted.isEmpty { problem = "Nothing to attach on the clipboard" } else { add(pasted) }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: Theme.pick(regular ? 21 : 20, mac: 13)))
                .foregroundStyle(Theme.Palette.muted)
                .frame(width: Theme.pick(36, mac: 24), height: ComposerSize.control)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Attach")
    }

    /// iPad, the unfolded Duo and the Mac get T3's larger composer.
    private var regular: Bool {
        #if os(iOS)
        width == .regular
        #else
        true
        #endif
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// T3's composer: one rounded pill, attach, the field, the mic and the
    /// send button in a row, growing to four lines before it scrolls.
    private var composer: some View {
        HStack(alignment: .bottom, spacing: Theme.Space.xs) {
            #if os(iOS)
            if typing {
                Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(width: 36, height: ComposerSize.control)
            } else if canAttach {
                attachMenu
            }
            #else
            if canAttach { attachMenu }
            #endif
            TextField(sendBlocked ?? "Message", text: $draft, selection: $selection, axis: .vertical)
                .disabled(sendBlocked != nil)
                .focused($typing)
                // Never grows on its own: one line that scrolls with the
                // caret, or the size the handle was dragged to.
                .lineLimit(boxSize.lines(viewHeight: viewHeight), reservesSpace: true)
                .textFieldStyle(.plain)
                .type(.prose)
                .foregroundStyle(Theme.Palette.text)
                .padding(.vertical, Theme.pick(7, mac: 4))
                .frame(minHeight: boxDrag < 0 ? boxSize.height(viewHeight: viewHeight) - ComposerSize.bar + ComposerSize.control - boxDrag : nil,
                       alignment: .bottom)
                .padding(.leading, canAttach ? 0 : Theme.Space.sm)
                #if os(macOS)
                // Return sends; Shift-Return is a new line.
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        // Through the field editor, at the caret: setting
                        // `draft` here is overwritten by the editor's copy.
                        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                    } else if !trimmed.isEmpty || !photos.isEmpty {
                        // Option-Return steers the running turn.
                        send(steer: press.modifiers.contains(.option) && working && row.allows("send"))
                    }
                    return .handled
                }
                #endif
            VoiceButton(agent: row, draft: $draft, selection: $selection)
                .frame(minHeight: ComposerSize.control)
            sendButton
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, 2)
        .frame(minHeight: ComposerSize.bar)
        .background(Theme.Palette.composer, in: .rect(cornerRadius: composerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: composerRadius, style: .continuous)
            .stroke(Theme.Palette.border, lineWidth: 1))
        .overlay(alignment: .top) {
            if !draft.isEmpty || boxSize != .one {
                ComposerHandle(size: $boxSize, drag: $boxDrag, viewHeight: viewHeight)
                    .offset(y: -9)
            }
        }
        .shadow(color: .black.opacity(Theme.Metrics.composerShadow), radius: 14, y: 6)
        .padding(.horizontal, Theme.pick(10, mac: Theme.Space.gutter))
        .padding(.bottom, Theme.pick(Theme.Space.xs, mac: Theme.Space.sm))
        #if os(macOS)
        // Files from Finder: dropped on the composer, or picked.
        .dropDestination(for: URL.self) { urls, _ in
            guard canAttach else { return false }
            addURLs(urls)
            return true
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { addURLs(urls) }
        }
        // Edit > Paste with a picture or a copied file on the clipboard.
        .onPasteCommand(of: [.fileURL, .png, .tiff, .jpeg]) { _ in
            guard canAttach else { return }
            if let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
               !urls.isEmpty {
                addURLs(urls)
            } else {
                add(ComposerFiles.fromClipboard())
            }
        }
        #endif
    }

    /// A pill at one line, rounder corners once it is taller.
    private var composerRadius: CGFloat { Theme.pick(boxSize == .one ? ComposerSize.bar / 2 : 20, mac: Theme.Radius.composer) }

    /// The rows arrive after the view opens; lay them out, then jump.
    private func settle(_ proxy: ScrollViewProxy) {
        Task {
            await Task.yield()
            proxy.scrollTo("end", anchor: .bottom)
            try? await Task.sleep(for: .milliseconds(200))
            settled = true
            #if DEBUG
            if ProcessInfo.processInfo.environment["TMUX2_TEST_TOP"] != nil {
                proxy.scrollTo("top", anchor: .top)
            }
            // The turn whose reply contains this text, at the top.
            if let find = ProcessInfo.processInfo.environment["TMUX2_TEST_FIND"],
               let turn = Turn.split(items).last(where: { $0.work.contains { ($0.text ?? "").contains(find) } }) {
                proxy.scrollTo(turn.id, anchor: .top)
                try? await Task.sleep(for: .seconds(3))
                proxy.scrollTo(turn.id, anchor: .top)
            }
            #endif
        }
    }

    /// The page before the first row. Rows landing above would push the
    /// view to their top, so it goes back to the row that was first.
    private func earlier(_ proxy: ScrollViewProxy) {
        guard settled, more, !paging, let oldest, let link, link.hasTranscript(row) else { return }
        paging = true
        Task {
            defer { paging = false }
            guard let page = try? await link.earlier(row, before: oldest) else { return }
            let known = Set(items.map(\.key))
            let reading = items.first?.id
            items.insert(contentsOf: page.items.filter { !known.contains($0.key) }, at: 0)
            self.oldest = page.oldest
            more = page.more
            try? await Task.sleep(for: .milliseconds(60))
            if let reading { proxy.scrollTo(reading, anchor: .top) }
        }
    }

    private func load() async {
        defer { loaded = true; refreshing = false }
        guard let link else { return }
        #if DEBUG
        let started = Date()
        if DaemonClient.tracing { DaemonClient.trace("open \(row.id) load start") }
        defer { if DaemonClient.tracing { DaemonClient.trace(String(format: "open %@ load end %.3fs items %d problem %@", row.id, Date().timeIntervalSince(started), items.count, problem ?? "-")) } }
        #endif
        if link.hasTranscript(row) {
            do {
                let page = try await link.follow(row) { merge($0) }
                items = page.items
                oldest = page.oldest
                more = page.more
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        } else {
            // No native transcript for this kind yet: the pane's text.
            do {
                capture = try await link.capture(row)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func merge(_ changed: [Item]) {
        for item in changed {
            if let at = items.firstIndex(where: { $0.key == item.key }) {
                items[at] = item
            } else {
                items.append(item)
            }
        }
    }

    /// T3's send button: a filled circle. While the agent works: Stop when
    /// the draft is empty; else, as z3, a tap queues (held by the daemon
    /// until the turn ends, shown in the strips above) and holding offers
    /// Steer, which sends it now (Option-Return too).
    @ViewBuilder private var sendButton: some View {
        let running = working
        let steerable = running && row.allows("send") && queueEditing == nil
        let queues = row.allows("queue")
        if trimmed.isEmpty && photos.isEmpty && running && queueEditing == nil && (link?.canInterrupt(row) ?? false) {
            Button { stop() } label: { circle("stop.fill", fill: Theme.Palette.dangerGround, tint: Theme.Palette.danger) }
                .buttonStyle(.plain)
                .disabled(stopping)
                .accessibilityLabel("Stop the running turn")
                .help("Stop the running turn")
        } else if steerable {
            Menu {
                Button(queues ? "Queue: sent when the agent finishes" : "Send", systemImage: "list.number") { send() }
                Button("Steer now", systemImage: "arrow.turn.left.up") { send(steer: true) }
            } label: {
                circle(queues ? "list.number" : "arrow.up", fill: sendFill, tint: sendTint)
            } primaryAction: {
                send()
            }
            .menuIndicator(.hidden)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(sendDisabled)
            .accessibilityLabel(queues ? "Queue" : "Send")
            .accessibilityHint("Hold to steer the running turn instead")
            .help("Click to queue; hold (or Option-Return) to steer")
        } else {
            Button { send() } label: { circle(queueEditing != nil ? "checkmark" : "arrow.up", fill: sendFill, tint: sendTint) }
                .buttonStyle(.plain)
                .disabled(sendDisabled)
                .accessibilityLabel(queueEditing != nil ? "Save the queued message" : "Send")
        }
    }

    private var sendDisabled: Bool {
        (trimmed.isEmpty && photos.isEmpty) || sendBlocked != nil || !preparing.isEmpty
            || photos.reduce(0) { $0 + $1.data.count } > limits.maxTotal
    }
    private var sendFill: Color { sendDisabled ? Theme.Palette.text.opacity(0.12) : Theme.Palette.primary }
    private var sendTint: Color { sendDisabled ? Theme.Palette.text.opacity(0.38) : .white }

    /// 28 pt on a phone, 30 wider, in the composer's 34 pt row.
    private func circle(_ symbol: String, fill: Color, tint: Color) -> some View {
        let side: CGFloat = Theme.pick(regular ? 30 : 28, mac: 20)
        return Image(systemName: symbol)
            .font(.system(size: Theme.pick(regular ? 15 : 14, mac: 10), weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .background(fill, in: Theme.disc)
            .frame(width: Theme.pick(38, mac: 26), height: ComposerSize.control)
            .contentShape(.rect)
    }

    /// Model and permission mode of an agent this source started, in its
    /// harness's terms: Claude's names, or what the daemon's `new_chat`
    /// listed for that harness on its node (nothing listed, no section).
    private func settingsMenu(_ link: any AgentSource) -> some View {
        let harness = NewChats.shared.nodes[row.host]?
            .first { ($0.link ?? "") == (row.link ?? "") }?.harness(row.harnessID)
        let models: [(id: String, label: String)] = row.isClaude
            ? ["opus", "sonnet", "haiku", "fable"].map { ($0, $0.capitalized) }
            : (harness?.models ?? []).map { ($0.id, $0.label) }
        let modes = row.isClaude ? PermissionMode.allCases.map(\.rawValue) : harness?.modes ?? []
        // Effort: the levels the row's model takes (Codex, Antigravity).
        let current = harness?.models.first { $0.id == row.model }
        let efforts = current?.efforts ?? []
        let settable = link.canSet(row)
        return Menu("Settings", systemImage: "slider.horizontal.3") {
            if row.canForkHere, !isDraft {
                Section {
                    Button("Fork…", systemImage: "arrow.triangle.branch") { forking = ForkRequest(at: nil) }
                    Button("Fork with prompt…", systemImage: "arrow.triangle.branch") { forking = ForkRequest(at: nil, withPrompt: true) }
                }
            }
            if settable, !models.isEmpty {
                Section("Model") {
                    ForEach(models, id: \.id) { model in
                        choice(model.label, on: model.id == row.model) { change(link, model: model.id) }
                    }
                }
            }
            if settable, !efforts.isEmpty {
                Section("Effort") {
                    ForEach(efforts, id: \.self) { level in
                        choice(level == current?.defaultEffort ? "\(level) (default)" : level,
                               on: level == (row.effort ?? current?.defaultEffort)) {
                            change(link, effort: level)
                        }
                    }
                }
            }
            if settable, !modes.isEmpty {
                Section("Permission mode") {
                    ForEach(modes, id: \.self) { mode in
                        choice(row.isClaude ? PermissionMode(rawValue: mode)?.title ?? mode : PermissionMode.label(mode),
                               on: mode == row.currentMode) {
                            change(link, mode: mode)
                        }
                    }
                }
            }
            if !isDraft {
                Section {
                    Button("Copy ID", systemImage: "doc.on.doc") { row.copyAddress() }
                }
            }
        }
        .help("Model and permission mode")
    }

    /// A menu choice, checked when it is the row's current one.
    @ViewBuilder private func choice(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        if on {
            Button(title, systemImage: "checkmark", action: action)
        } else {
            Button(title, action: action)
        }
    }

    private func change(_ link: any AgentSource, model: String? = nil, mode: String? = nil, effort: String? = nil) {
        Task {
            do {
                try await link.set(row, model: model, permissionMode: mode, effort: effort)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Why the composer is off, as its placeholder: the row's `can`.
    private var sendBlocked: String? {
        guard let link else { return "Not connected" }
        if link.state != .online, link is any DaemonSource { return "Not connected to agenthubd" }
        if isDraft { return starting ? "Starting" : link is any DaemonSource ? nil : "New chats need agenthubd" }
        if row.isLinkDown { return "\(row.link ?? "Its node") is out of reach" }
        if row.isEnded { return "Ended: resume it to write to it" }
        if !link.canSend(row) { return "This agent cannot take messages here" }
        return nil
    }

    private func send(steer: Bool = false) {
        guard sendBlocked == nil else { return }
        if isDraft { startChat(); return }
        // Editing a queued message: Send saves it back in place.
        if queueEditing != nil { queueEditEnd(save: true); return }
        let total = photos.reduce(0) { $0 + $1.data.count }
        guard total <= limits.maxTotal else {
            problem = "These files come to \(AttachLimits.size(total)); one message takes at most \(AttachLimits.size(limits.maxTotal))."
            return
        }
        let text = draft
        let sending = photos
        let short = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !short.isEmpty || !sending.isEmpty else { return }
        let key = row.key
        sendingClears = true
        photos = []
        draft = ""
        boxSize = .one
        // Each message keeps its id: a retry under the same id is harmless.
        let msg = UUID().uuidString.lowercased()
        let busy = working
        if busy, let node = outdatedNode { say(SendWords.outdatedBusy(node)) }
        outbox.append(Outgoing(id: msg, text: short, files: sending, busy: busy, steer: steer))
        problem = nil
        deliver(msg, key: key, draftText: text)
    }

    /// The `send` for outbox entry `msg` (a first send or a retry), with
    /// z3's priority: queue where the row can, none for a steer.
    private func deliver(_ msg: String, key: String, draftText: String?) {
        guard let at = outbox.firstIndex(where: { $0.id == msg }) else { return }
        outbox[at].state = .sending
        let out = outbox[at]
        let priority = SendRules.priority(steer: out.steer, canQueue: row.allows("queue"), harness: row.harnessID)
        // A bar with Cancel while more than a picture's worth goes up.
        let big = out.files.reduce(0) { $0 + $1.data.count } > 1_000_000
        if big { uploading = 0 }
        say(out.files.isEmpty ? SendWords.sending : SendWords.uploading(out.files.count))
        let target = row
        sendTask = Task {
            defer { uploading = nil; sendTask = nil }
            do {
                guard let link else { throw LinkError.notConnected }
                if let daemon = link as? any DaemonSource {
                    // PROTOCOL.md "Attachments": uploaded, then named in `send`.
                    let receipt = try await daemon.deliver(out.text, files: out.files, to: target, priority: priority, msg: msg) { share in
                        if big { uploading = share }
                    }
                    if receipt.queued {
                        // Held by the daemon: the queue strip shows it now.
                        outbox.removeAll { $0.id == msg }
                        say(SendWords.queued)
                    } else {
                        mark(msg, Delivery.after(receipt.outcome, busy: out.busy))
                        say(SendWords.delivered)
                    }
                } else {
                    // The old host adapter: pictures as paths in the text.
                    var lines = out.text.isEmpty ? [] : [out.text]
                    for photo in out.files where photo.isImage {
                        lines.append("Image: \(try await link.upload(photo.data))")
                    }
                    try await link.send(lines.joined(separator: "\n"), to: target, steer: out.steer)
                    mark(msg, out.busy ? .queued : .sent)
                    say(SendWords.delivered)
                }
                // Sent: the stored draft goes, unless a new one was begun.
                if let draftText, Drafts.shared.text(key) == draftText { Drafts.shared.clear(key) }
                sendingClears = false
            } catch is CancellationError {
                // Cancelled upload: everything back in the composer.
                outbox.removeAll { $0.id == msg }
                Drafts.shared.setText(out.text, for: key)
                Drafts.shared.setFiles(out.files, for: key)
                draft = out.text
                photos = out.files
                sendingClears = false
                problem = "Upload cancelled; the files are back in the composer"
            } catch {
                // z3: the block stays, red, with retry / edit / discard.
                mark(msg, .failed(error.localizedDescription))
                sendingClears = false
                say(SendWords.notSent(error.localizedDescription))
                #if DEBUG
                Self.testLog("[send] failed: \(error)")
                #endif
            }
        }
    }

    /// A failed block's actions (z3: r retry · e edit · x discard).
    private func retry(_ out: Outgoing) {
        deliver(out.id, key: row.key, draftText: nil)
    }

    private func editFailed(_ out: Outgoing) {
        outbox.removeAll { $0.id == out.id }
        draft = draft.isEmpty ? out.text : draft + "\n\n" + out.text
        photos += out.files
        typing = true
    }

    private func discard(_ out: Outgoing) {
        outbox.removeAll { $0.id == out.id }
        if Drafts.shared.text(row.key) == out.text { Drafts.shared.clear(row.key) }
    }

    /// The first send of a new chat: `spawn` with its settings, then the
    /// message to the agent it made; the view becomes that agent's (in
    /// place: AgentsView swaps it without an animation). A failed start
    /// keeps the prompt in the composer with the reason and a retry.
    private func startChat() {
        guard let daemon = link as? any DaemonSource else { return }
        let text = draft
        let sending = photos
        let config = NewChats.shared.config(agent)
        let key = row.key
        let total = sending.reduce(0) { $0 + $1.data.count }
        guard total <= limits.maxTotal else { return }
        starting = true
        startProblem = nil
        sendingClears = true
        draft = ""
        boxSize = .one
        photos = []
        let msg = UUID().uuidString.lowercased()
        let short = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !short.isEmpty { outbox.append(Outgoing(id: msg, text: short)) }
        let big = total > 1_000_000
        sendTask = Task {
            defer { sendTask = nil; uploading = nil }
            let id: String
            do {
                // `harness` only to a daemon that offers harnesses (an
                // older one knows Claude alone, and the flat list).
                let offers = NewChats.shared.node(config)?.harnesses != nil
                id = try await daemon.spawn(SpawnOptions(cwd: config.cwd, model: config.model, permissionMode: config.mode,
                                                         node: config.node, project: config.project,
                                                         harness: offers ? (config.harness ?? HarnessChoice.claude) : ""))
                guard !id.isEmpty else { throw SourceError.unsupported("Starting a chat") }
            } catch {
                outbox.removeAll { $0.id == msg }
                Drafts.shared.setText(text, for: key)
                Drafts.shared.setFiles(sending, for: key)
                draft = text
                photos = sending
                sendingClears = false
                starting = false
                startProblem = error.localizedDescription
                return
            }
            NewChats.shared.remember(config)
            let started = Agent(id: id, host: agent.host)
            if big { uploading = 0 }
            do {
                _ = try await daemon.deliver(text, files: sending, to: started, priority: nil, msg: msg) { share in
                    if big { uploading = share }
                }
            } catch {
                // The agent is up; the message waits in its own composer.
                Drafts.shared.setText(text, for: started.key)
                Drafts.shared.setFiles(sending, for: started.key)
            }
            Drafts.shared.clear(key)
            sendingClears = false
            NewChats.shared.finished(agent)
            NewChats.shared.started = (key, id, agent.host)
        }
    }

    /// T3's ThreadCreationFailedCard: why, the prompt is kept, try again.
    private func startFailed(_ why: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label("Could not start the chat", systemImage: "exclamationmark.triangle")
                .font(.role(.ui).weight(.semibold))
                .foregroundStyle(Theme.Palette.danger)
            Text(why).font(.role(.small)).foregroundStyle(Theme.Palette.text).textSelection(.enabled)
            Text("Your message is still in the composer.").font(.role(.small)).foregroundStyle(Theme.Palette.muted)
            HStack {
                Button("Try again") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(sendBlocked != nil)
                Button("Change settings") { startProblem = nil }
                    .buttonStyle(.bordered)
            }
            .font(.role(.small))
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.dangerGround, in: .rect(cornerRadius: Theme.Radius.card))
        .padding(.top, Theme.Space.section)
    }

    private func mark(_ msg: String, _ state: Delivery) {
        if let at = outbox.firstIndex(where: { $0.id == msg }) { outbox[at].state = state }
    }

    private func stop(force: Bool = false) {
        guard let link else { return }
        // Antigravity's cancel stops every subagent: never without asking.
        let kids = row.subagents?.count ?? 0
        if !force, row.harnessID == HarnessChoice.antigravity, kids > 0 {
            stopAll = kids
            return
        }
        stopping = true
        Task {
            defer { stopping = false }
            do {
                try await link.interrupt(row, force: force)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    #if os(iOS)
    /// Picked photos, shrunk (ComposerFiles).
    private func attach() {
        let chosen = picks
        guard !chosen.isEmpty else { return }
        picks = []
        Task {
            for (index, pick) in chosen.enumerated() {
                if pick.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let movie = try? await pick.loadTransferable(type: PickedMovie.self) else {
                        problem = "Could not read that video"
                        continue
                    }
                    addVideo(movie.url, name: movie.name.isEmpty ? "video.mov" : movie.name, temporary: true)
                    continue
                }
                guard let data = try? await pick.loadTransferable(type: Data.self),
                      let file = ComposerFiles.prepare(data, name: "photo-\(index + 1).jpg", type: .image) else {
                    problem = "Could not read that photo"
                    continue
                }
                add([file])
            }
        }
    }
    #endif

    private func openInClaude() {
        Task {
            guard let id = try? await link?.remoteSession(of: row),
                  let url = URL(string: "https://claude.ai/code/\(id)") else {
                problem = "Remote Control is off for this session"
                return
            }
            openURL(url)
        }
    }
}

/// A message sent from this view, by the id it went under (`msg`).
/// Which chats have the working line's subagent list open, while the app
/// runs.
/// By `Agent.key`.
@MainActor enum TaskListMemory {
    static var open: Set<String> = []

    static func isOpen(_ agent: Agent) -> Bool {
        #if DEBUG
        // TMUX2_TEST_TASKS_OPEN=<agent id>: that chat's list starts open.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_TASKS_OPEN"] == agent.id { return true }
        #endif
        return open.contains(agent.key)
    }
}

/// A queued message being edited in the composer.
struct QueueEdit {
    var qid: String
    /// Its attachment count (they stay: `queue_edit` changes the text).
    var files: Int
    var savedDraft: String
    var savedPhotos: [OutgoingFile]
}

struct Outgoing: Identifiable {
    var id: String
    var text: String
    /// Kept for a retry (or an edit) of a message that did not go.
    var files: [OutgoingFile] = []
    /// The agent worked when it was sent: delivered means "queued" then.
    var busy = false
    var steer = false
    var state = Delivery.sending

    /// What the block shows: the text, else the files it carries.
    var shown: String {
        if !text.isEmpty { return text }
        return "\(files.count) file\(files.count == 1 ? "" : "s")"
    }
}
