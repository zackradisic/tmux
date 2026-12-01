import Citadel
import Foundation
import NIOCore
import NIOSSH
import Observation

/// Shell commands on a host, over the phone's own ssh access (the key and
/// the hosts it already uses for the daemon, `SSHLine`). No daemon op: each
/// command is an ssh exec on one kept connection, run under the user's
/// login shell (`$SHELL -lc`) so PATH is the one they type with. Whoever
/// holds this phone's key could already do the same.
///
/// Not a pty: no vim or top. That needs a pty request on the channel
/// (Citadel's `withPTY`), a terminal emulator view (VT parser, grid,
/// key input) and resize events; see the round's report.
struct ShellRoute: Hashable {
    var host: Host
    var jumps: [Host]
    /// Where it runs, for the confirmation ("laptop", "boat-x").
    var machine: String

    /// The agent's machine: its daemon's host when the agent is on that
    /// node, else a saved host named like the agent's link (or at its
    /// address). nil with the reason when the phone has no ssh of its own
    /// to that node (it is reached only through the daemon's links).
    @MainActor static func of(_ agent: Agent, in fleet: Fleet) -> (route: ShellRoute?, problem: String?) {
        let jumps = { (host: Host) in host.jump.flatMap { name in fleet.hosts.first { $0.name == name } }.map { [$0] } ?? [] }
        guard let link = agent.link, !link.isEmpty else {
            guard let host = fleet.hosts.first(where: { $0.name == agent.host }) else {
                return (nil, "No ssh host for \(agent.host)")
            }
            return (ShellRoute(host: host, jumps: jumps(host), machine: host.name), nil)
        }
        let want = link.lowercased()
        if let host = fleet.hosts.first(where: { $0.name.lowercased() == want || $0.address.lowercased() == want }) {
            return (ShellRoute(host: host, jumps: jumps(host), machine: link), nil)
        }
        return (nil, "No direct route to \(link): the phone reaches it only through the daemon's link. "
                + "Add it under Hosts (name \(link)) to run commands there.")
    }

    @MainActor static func of(_ host: Host, in fleet: Fleet) -> ShellRoute {
        let jumps = host.jump.flatMap { name in fleet.hosts.first { $0.name == name } }.map { [$0] } ?? []
        return ShellRoute(host: host, jumps: jumps, machine: host.name)
    }
}

/// One command and what it printed.
@MainActor @Observable
final class ShellRun: Identifiable {
    let id = UUID()
    let command: String
    let cwd: String
    let started = Date()
    fileprivate(set) var output = ""
    fileprivate(set) var exitCode: Int?
    fileprivate(set) var failure: String?
    fileprivate(set) var ended: Date?
    var running: Bool { ended == nil }
    var duration: TimeInterval { (ended ?? Date()).timeIntervalSince(started) }
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    init(command: String, cwd: String) {
        self.command = command
        self.cwd = cwd
    }

    func stop() { task?.cancel() }
}

/// A terminal's state on one machine: the connection, the folder (kept
/// across commands, so `cd` works), the commands run and their history.
@MainActor @Observable
final class ShellSession {
    let route: ShellRoute
    private(set) var cwd: String
    private(set) var runs: [ShellRun] = []
    private(set) var history: [String] = []
    @ObservationIgnored private var client: SSHClient?
    @ObservationIgnored private var connecting: Task<SSHClient, Error>?

    init(route: ShellRoute, cwd: String?) {
        self.route = route
        self.cwd = (cwd?.isEmpty == false ? cwd! : "~")
    }

    var busy: Bool { runs.last?.running == true }

    /// Run `command` in `cwd`; the run fills in as output arrives.
    @discardableResult
    func run(_ command: String) -> ShellRun {
        let run = ShellRun(command: command, cwd: cwd)
        runs.append(run)
        if history.last != command { history.append(command) }
        run.task = Task { await self.execute(run) }
        return run
    }

    func clear() { runs.removeAll { !$0.running } }

    private func execute(_ run: ShellRun) async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TMUX2_TEST_SHELL"] == "fake" {
            await fake(run)
            return
        }
        #endif
        do {
            let client = try await connect()
            let stream = try await client.executeCommandStream(Self.wrap(run.command, in: run.cwd))
            var tail = OutputFilter()
            do {
                for try await chunk in stream {
                    switch chunk {
                    case .stdout(let buffer): run.output += tail.feed(String(buffer: buffer))
                    case .stderr(let buffer): run.output += Ansi.strip(String(buffer: buffer))
                    }
                    if Task.isCancelled { break }
                }
                run.exitCode = Task.isCancelled ? nil : 0
            } catch let failed as SSHClient.CommandFailed {
                run.exitCode = failed.exitCode
            }
            run.output += tail.finish()
            if let folder = tail.cwd { cwd = folder }
            if Task.isCancelled { run.failure = "Stopped" }
        } catch {
            run.failure = Task.isCancelled ? "Stopped" : LinkError.describe(error)
            dropConnection()
        }
        if Task.isCancelled { dropConnection() }   // the channel's process goes with it
        run.ended = Date()
    }

    /// `cd` to the folder (home for "~"), run the command in the login
    /// shell, then print the folder it ended in behind a marker the filter
    /// takes off, so the next command starts there.
    nonisolated static func wrap(_ command: String, in cwd: String) -> String {
        let go = cwd == "~" || cwd.isEmpty ? "cd" : (cwd.hasPrefix("~/") ? "cd ~/\(quote(String(cwd.dropFirst(2))))" : "cd \(quote(cwd))")
        let script = "export TERM=dumb NO_COLOR=1 PAGER=cat GIT_PAGER=cat; \(go) || exit 1\n\(command)\n__z3=$?; printf '\\n\(OutputFilter.marker)%s\\n' \"$PWD\"; exit $__z3"
        return "exec \"${SHELL:-/bin/sh}\" -lc \(quote(script)) </dev/null"
    }

    nonisolated static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func connect() async throws -> SSHClient {
        if let client, client.isConnected { return client }
        if let connecting { return try await connecting.value }
        let route = route
        let task = Task.detached { () throws -> SSHClient in
            let key = try Keys.signingKey()
            let settings = { (h: Host) in
                SSHClientSettings(host: h.address, port: h.port,
                                  authenticationMethod: { .ed25519(username: h.user, privateKey: key) },
                                  hostKeyValidator: .custom(TrustOnFirstUse(host: "\(h.address):\(h.port)")))
            }
            var client = try await SSHClient.connect(to: settings(route.jumps.first ?? route.host))
            for next in route.jumps.dropFirst() + (route.jumps.isEmpty ? [] : [route.host]) {
                client = try await client.jump(to: settings(next))
            }
            return client
        }
        connecting = task
        defer { connecting = nil }
        let made = try await task.value
        client = made
        return made
    }

    private func dropConnection() {
        let old = client
        client = nil
        Task.detached { try? await old?.close() }
    }

    func close() { runs.forEach { $0.stop() }; dropConnection() }

    #if DEBUG
    /// TMUX2_TEST_SHELL=fake: canned output for screenshots, nothing run.
    private func fake(_ run: ShellRun) async {
        let cmd = run.command.trimmingCharacters(in: .whitespacesAndNewlines)
        func say(_ text: String) { run.output += text }
        if cmd.hasPrefix("cd ") {
            let to = String(cmd.dropFirst(3))
            cwd = to.hasPrefix("/") ? to : (cwd as NSString).appendingPathComponent(to)
            run.exitCode = 0
        } else if cmd == "pwd" { say(cwd + "\n"); run.exitCode = 0 }
        else if cmd == "false" { run.exitCode = 1 }
        else if cmd.hasPrefix("sleep") {
            say("building…\n")
            try? await Task.sleep(for: .seconds(4))
            if Task.isCancelled { run.failure = "Stopped" } else { say("done\n"); run.exitCode = 0 }
        } else if cmd.hasPrefix("ls") {
            say(Ansi.strip("\u{1B}[1;34mSources\u{1B}[0m\nPackage.swift\nREADME.md\n\u{1B}[1;34mTests\u{1B}[0m\n")); run.exitCode = 0
        } else if cmd.hasPrefix("echo ") { say(String(cmd.dropFirst(5)) + "\n"); run.exitCode = 0 }
        else {
            for n in 1...6 { say("[\(n)/6] \(cmd.split(separator: " ").first ?? "") step \(n)\n"); try? await Task.sleep(for: .milliseconds(150)) }
            run.exitCode = 0
        }
        run.ended = Date()
    }
    #endif
}

/// Takes the folder marker off the end of stdout (it may arrive split
/// across chunks: the last line is held until the next newline) and strips
/// ANSI escapes.
struct OutputFilter {
    static let marker = "\u{1E}Z3CWD="
    private var held = ""
    private(set) var cwd: String?

    mutating func feed(_ text: String) -> String {
        held += text
        guard let lastNewline = held.lastIndex(of: "\n") else { return "" }
        let ready = String(held[...lastNewline])
        held = String(held[held.index(after: lastNewline)...])
        return take(ready)
    }

    mutating func finish() -> String {
        let rest = take(held)
        held = ""
        return rest
    }

    private mutating func take(_ text: String) -> String {
        guard let at = text.range(of: Self.marker) else { return Ansi.strip(text) }
        let after = text[at.upperBound...]
        cwd = String(after.prefix { $0 != "\n" })
        var before = String(text[..<at.lowerBound])
        // The newline printed ahead of the marker (output that ended without one keeps its text).
        if before.hasSuffix("\n") { before.removeLast() }
        return Ansi.strip(before.isEmpty ? "" : before + "\n")
    }
}

enum Ansi {
    /// CSI and OSC sequences and lone ESC pairs; carriage returns that
    /// redraw a line (progress bars) keep only the last state.
    static func strip(_ text: String) -> String {
        guard text.contains("\u{1B}") || text.contains("\r") else { return text }
        var s = text.replacingOccurrences(of: #"\u001B\][^\u0007\u001B]*(\u0007|\u001B\\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\u001B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\u001B[@-Z\\-_]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        return s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "\r", omittingEmptySubsequences: false).last.map(String.init) ?? "" }
            .joined(separator: "\n")
    }
}

/// Which code blocks are shell commands, and the commands in them.
enum ShellBlock {
    static let languages: Set<String> = ["bash", "sh", "zsh", "shell", "console", "shell-session", "sh-session", "fish", "terminal"]
    /// First words that make an unlabelled one-to-three-line block a command.
    static let commands: Set<String> = [
        "ls", "cd", "pwd", "cat", "echo", "git", "gh", "cargo", "make", "npm", "npx", "pnpm", "yarn", "bun", "node",
        "python", "python3", "pip", "pip3", "uv", "go", "swift", "xcodebuild", "xcrun", "brew", "curl", "wget", "ssh",
        "scp", "rsync", "grep", "rg", "find", "fd", "mkdir", "cp", "mv", "tail", "head", "less", "docker", "kubectl",
        "agenthub", "sudo", "systemctl", "journalctl", "tar", "chmod", "export", "source", "./", "bash", "sh", "zsh",
        "open", "which", "env", "sed", "awk", "jq", "nvidia-smi", "htop", "top", "ps", "kill", "pkill", "du", "df",
    ]

    /// The command to run, or nil when the block is not a shell command.
    /// Labelled bash/sh/zsh/shell/console: always. Unlabelled: 1-3 lines,
    /// each starting with `$ ` or with a known command word. Lines with a
    /// `$ ` prompt are the commands (a console block's other lines are its
    /// output); the prompt is taken off.
    static func command(_ code: String, language: String) -> String? {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        let prompted = nonEmpty.filter { $0.hasPrefix("$ ") || $0.hasPrefix("% ") }
        if languages.contains(language) {
            if !prompted.isEmpty { return prompted.map { String($0.dropFirst(2)) }.joined(separator: "\n") }
            return code.trimmingCharacters(in: .newlines)
        }
        guard language.isEmpty, nonEmpty.count <= 3 else { return nil }
        if prompted.count == nonEmpty.count { return prompted.map { String($0.dropFirst(2)) }.joined(separator: "\n") }
        let plain = nonEmpty.allSatisfy { line in
            let word = line.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
            return commands.contains(word) || word.hasPrefix("./")
        }
        return plain ? code.trimmingCharacters(in: .newlines) : nil
    }
}
