import SwiftUI

// Shell commands from the phone (Net/Shell.swift): a Run button on a chat's
// shell code blocks (one confirmation sheet, then live output), and a
// terminal screen from a chat's bar (its agent's machine and folder) or the
// agent list's menu (a host, its home folder).

extension EnvironmentValues {
    /// A shell code block's Run (MarkdownView): asks for the confirmation sheet.
    @Entry var shellRun: ShellRunAction? = nil
}

struct ShellRunAction {
    let run: @MainActor (String) -> Void
}

/// The terminals opened this run, by agent or host, so a terminal reopened
/// keeps its folder, history and scrollback.
@MainActor
enum ShellSessions {
    private static var open: [String: ShellSession] = [:]

    static func session(_ key: String, route: ShellRoute, cwd: String?) -> ShellSession {
        if let known = open[key], known.route == route { return known }
        let made = ShellSession(route: route, cwd: cwd)
        open[key] = made
        return made
    }
}

/// The chat's side: Run on a code block opens the confirmation; the bar's
/// Terminal button opens the terminal on the agent's machine and folder.
struct ChatShell: ViewModifier {
    let agent: Agent
    @Binding var terminalOpen: Bool
    /// Fills the composer (never sends).
    let prefill: @MainActor (String) -> Void
    @Environment(Fleet.self) private var fleet
    @State private var pending: PendingRun?

    struct PendingRun: Identifiable { let id = UUID(); let command: String }

    func body(content: Content) -> some View {
        let found = ShellRoute.of(agent, in: fleet)
        return content
            .environment(\.shellRun, ShellRunAction { command in pending = PendingRun(command: command) })
            .sheet(item: $pending) { run in
                RunSheet(command: run.command, route: found.route, problem: found.problem,
                         cwd: agent.cwd ?? "~", prefill: prefill)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $terminalOpen) { terminal(found) }
            #else
            .sheet(isPresented: $terminalOpen) { terminal(found).frame(minWidth: 600, minHeight: 500) }
            #endif
            #if DEBUG
            .task {
                // TMUX2_TEST_RUN=<command>: the confirmation; TMUX2_TEST_TERMINAL=<commands;…>: the terminal.
                let env = ProcessInfo.processInfo.environment
                try? await Task.sleep(for: .seconds(2.5))
                if let command = env["TMUX2_TEST_RUN"] { pending = PendingRun(command: command) }
                if env["TMUX2_TEST_TERMINAL"] != nil { terminalOpen = true }
            }
            #endif
    }

    @ViewBuilder private func terminal(_ found: (route: ShellRoute?, problem: String?)) -> some View {
        if let route = found.route {
            TerminalView(session: ShellSessions.session("agent " + agent.key, route: route, cwd: agent.cwd), prefill: prefill)
        } else {
            NavigationStack {
                Notice(symbol: "point.3.connected.trianglepath.dotted", title: "No terminal here", detail: found.problem ?? "")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { terminalOpen = false } } }
            }
        }
    }
}

/// The one confirmation before anything runs: the exact command (editable),
/// the machine and the folder; then the output as it comes.
struct RunSheet: View {
    @State var command: String
    let route: ShellRoute?
    let problem: String?
    let cwd: String
    let prefill: @MainActor (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var session: ShellSession?
    @State private var run: ShellRun?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                if let run {
                    RunOutput(run: run)
                } else {
                    confirm
                }
            }
            .padding(Theme.Space.gutter)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.Palette.ground)
            .navigationTitle(run == nil ? "Run command?" : "Command")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbar }
        }
        .interactiveDismissDisabled(run?.running == true)
        #if DEBUG
        .task {
            // TMUX2_TEST_RUN_GO: press Run (scripted screenshots with TMUX2_TEST_SHELL=fake).
            if ProcessInfo.processInfo.environment["TMUX2_TEST_RUN_GO"] != nil {
                try? await Task.sleep(for: .seconds(1)); start()
            }
        }
        #endif
    }

    private var confirm: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.io(.subheadline)).foregroundStyle(Theme.Palette.danger)
            }
            TextEditor(text: $command)
                .font(.code(.body))
                .scrollContentBackground(.hidden)
                .padding(Theme.Space.sm)
                .background(Theme.Palette.codeGround, in: .rect(cornerRadius: Theme.Radius.small))
                .frame(minHeight: 90, maxHeight: 220)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Grid(alignment: .leading, horizontalSpacing: Theme.Space.md, verticalSpacing: Theme.Space.xs) {
                GridRow { Text("Machine").foregroundStyle(Theme.Palette.muted); Text(route.map { "\($0.machine) (\($0.host.user)@\($0.host.address))" } ?? "none") }
                GridRow { Text("Folder").foregroundStyle(Theme.Palette.muted); Text((cwd as NSString).abbreviatingWithTildeInPath).font(.code(.subheadline)) }
            }
            .font(.io(.subheadline))
            Text("Runs over this phone's ssh, in your login shell, as a plain command (no terminal: nothing interactive).")
                .font(.io(.caption)).foregroundStyle(Theme.Palette.faint)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(run == nil ? "Cancel" : "Done") { run?.stop(); dismiss() }
        }
        if run == nil {
            ToolbarItem(placement: .confirmationAction) {
                Button("Run", systemImage: "play.fill") { start() }
                    .disabled(route == nil || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else if let run {
            ToolbarItemGroup(placement: .primaryAction) {
                if run.running {
                    Button("Stop", systemImage: "stop.fill") { run.stop() }
                } else {
                    Menu {
                        Button("Copy output", systemImage: "doc.on.doc") { Clip.copy(Self.transcript(run)) }
                        Button("Send output to agent", systemImage: "arrow.up.message") {
                            prefill(Self.transcript(run)); dismiss()
                        }
                        Button("Run again", systemImage: "arrow.clockwise") { self.run = nil }
                    } label: { Label("Output", systemImage: "ellipsis.circle") }
                }
            }
        }
    }

    private func start() {
        guard let route else { return }
        let session = ShellSession(route: route, cwd: cwd)
        self.session = session
        run = session.run(command)
    }

    /// For the composer and the clipboard: the command, its output, how it ended.
    static func transcript(_ run: ShellRun) -> String {
        var out = "$ \(run.command)\n\(run.output)"
        if !out.hasSuffix("\n") { out += "\n" }
        out += run.failure.map { "(\($0))" } ?? "(exit \(run.exitCode ?? -1))"
        return "```console\n\(out)\n```"
    }
}

/// A run's output, live: the command, what it printed, and how it ended.
struct RunOutput: View {
    let run: ShellRun

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("$ " + run.command).font(.code(.subheadline)).foregroundStyle(Theme.Palette.muted).textSelection(.enabled)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(run.output.isEmpty && run.running ? " " : run.output)
                        .font(.code(.footnote))
                        .foregroundStyle(Theme.Palette.codeText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Space.sm)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Theme.Palette.codeGround, in: .rect(cornerRadius: Theme.Radius.small))
                .onChange(of: run.output) { proxy.scrollTo("end", anchor: .bottom) }
            }
            RunStatus(run: run)
        }
    }
}

struct RunStatus: View {
    let run: ShellRun

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HStack(spacing: Theme.Space.sm) {
                if run.running {
                    ProgressView().controlSize(.small)
                    Text("running")
                } else if let failure = run.failure {
                    Image(systemName: "stop.circle").foregroundStyle(Theme.Palette.warning)
                    Text(failure)
                } else {
                    Image(systemName: run.exitCode == 0 ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(run.exitCode == 0 ? Color.green : Theme.Palette.danger)
                    Text("exit \(run.exitCode ?? -1)")
                }
                Text("· " + Self.format(run.duration)).tabularDigits()
            }
            .font(.io(.caption))
            .foregroundStyle(Theme.Palette.muted)
        }
    }

    static func format(_ t: TimeInterval) -> String {
        t < 10 ? String(format: "%.1f s", t) : t < 120 ? "\(Int(t)) s" : "\(Int(t) / 60) m \(Int(t) % 60) s"
    }
}

/// A command line on one machine: scrollback of commands and their output,
/// the folder carried from one command to the next (`cd` works), history,
/// Stop. Not a pty.
struct TerminalView: View {
    let session: ShellSession
    var prefill: (@MainActor (String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var line = ""
    @State private var back = 0
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                            ForEach(session.runs) { run in entry(run) }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .padding(Theme.Space.md)
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: session.runs.last?.output) { proxy.scrollTo("end", anchor: .bottom) }
                    .onChange(of: session.runs.count) { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay {
                    if session.runs.isEmpty {
                        Text("Commands run on \(session.route.machine) in your login shell, one at a time. "
                             + "cd carries over; vim, top and other full-screen programs do not work here.")
                            .font(.io(.footnote)).foregroundStyle(Theme.Palette.faint).multilineTextAlignment(.center).padding(Theme.Space.section)
                    }
                }
                prompt
            }
            .background(Theme.Palette.codeGround)
            .navigationTitle(session.route.machine)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(session.route.machine).font(.io(.headline))
                        Text((session.cwd as NSString).abbreviatingWithTildeInPath).font(.code(.caption)).foregroundStyle(Theme.Palette.muted)
                            .lineLimit(1).truncationMode(.head)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Clear", systemImage: "trash") { session.clear() }
                        if let last = session.runs.last, !last.running {
                            Button("Copy last output", systemImage: "doc.on.doc") { Clip.copy(RunSheet.transcript(last)) }
                            if let prefill {
                                Button("Send last output to agent", systemImage: "arrow.up.message") {
                                    prefill(RunSheet.transcript(last)); dismiss()
                                }
                            }
                        }
                    } label: { Label("More", systemImage: "ellipsis.circle") }
                }
            }
        }
        #if DEBUG
        .task {
            // TMUX2_TEST_TERMINAL=<cmd;cmd>: run these one after another.
            guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_TERMINAL"], session.runs.isEmpty else { return }
            for cmd in spec.split(separator: ";").map(String.init) where !cmd.isEmpty {
                try? await Task.sleep(for: .milliseconds(600))
                let run = session.run(cmd)
                while run.running && !cmd.hasPrefix("sleep") { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
        #endif
    }

    private func entry(_ run: ShellRun) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text((run.cwd as NSString).lastPathComponent + " $").foregroundStyle(Theme.Palette.link)
                Text(run.command).foregroundStyle(Theme.Palette.heading)
            }
            .font(.code(.footnote))
            if !run.output.isEmpty {
                Text(run.output.hasSuffix("\n") ? String(run.output.dropLast()) : run.output)
                    .font(.code(.footnote)).foregroundStyle(Theme.Palette.codeText)
            }
            if run.running {
                HStack {
                    RunStatus(run: run)
                    Button("Stop", systemImage: "stop.fill") { run.stop() }.font(.io(.caption)).buttonStyle(.bordered)
                }
            } else if run.exitCode != 0 || run.failure != nil {
                RunStatus(run: run)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var prompt: some View {
        HStack(spacing: Theme.Space.sm) {
            Menu {
                ForEach(Array(session.history.suffix(20).reversed()), id: \.self) { cmd in
                    Button(cmd) { line = cmd }
                }
            } label: { Image(systemName: "clock.arrow.circlepath") }
            .disabled(session.history.isEmpty)
            Button { older() } label: { Image(systemName: "chevron.up") }.disabled(session.history.isEmpty)
            TextField("command", text: $line, axis: .vertical)
                .lineLimit(1...5)
                .font(.code(.body))
                .focused($focused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
                .onSubmit { submit() }
                .submitLabel(.go)
            if session.busy {
                Button("Stop", systemImage: "stop.fill") { session.runs.last?.stop() }.labelStyle(.iconOnly)
            } else {
                Button("Run", systemImage: "return") { submit() }.labelStyle(.iconOnly)
                    .disabled(line.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Theme.Space.md)
        .background(Theme.Palette.ground)
    }

    /// Up: step back through history.
    private func older() {
        let h = session.history
        guard !h.isEmpty else { return }
        back = min(back + 1, h.count)
        line = h[h.count - back]
    }

    private func submit() {
        let cmd = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, !session.busy else { return }
        session.run(cmd)
        line = ""
        back = 0
        focused = true
    }
}

/// The agent list's Terminal: pick a host (home folder).
struct HostTerminalPicker: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Host?

    var body: some View {
        NavigationStack {
            List(fleet.hosts) { host in
                Button { chosen = host } label: {
                    VStack(alignment: .leading) {
                        Text(host.name).font(.io(.headline)).foregroundStyle(Theme.Palette.heading)
                        Text("\(host.user)@\(host.address)" + (host.jump.map { " via \($0)" } ?? ""))
                            .font(.io(.caption)).foregroundStyle(Theme.Palette.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Terminal on…")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(iOS)
        .fullScreenCover(item: $chosen) { host in terminal(host) }
        #else
        .sheet(item: $chosen) { host in terminal(host).frame(minWidth: 600, minHeight: 500) }
        #endif
        #if DEBUG
        .task {
            if ProcessInfo.processInfo.environment["TMUX2_TEST_TERMINAL"] != nil, let first = fleet.hosts.first {
                try? await Task.sleep(for: .seconds(1)); chosen = first
            }
        }
        #endif
    }

    private func terminal(_ host: Host) -> some View {
        TerminalView(session: ShellSessions.session("host " + host.id.uuidString, route: ShellRoute.of(host, in: fleet), cwd: "~"))
    }
}

enum Clip {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
