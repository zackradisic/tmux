// The media route chooser (MediaRoute.swift): direct to a file's own node,
// else relayed, with the failure remembered for a while.
//   ios/tests/run.sh                   the checks, with fake daemons
//   route bench <agent> <node> <path> <direct command> <relay command>
//       the same file both ways over real bridges (`ssh host agenthub
//       link`, `~/.local/bin/agenthub link`): time to the first video frame
//       through the app's range loader, then a whole-file read four 4 MB
//       chunks in flight, as MediaFiles does, with MB/s.
import AVFoundation
import Foundation

nonisolated(unsafe) var failures = 0

func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

// Stand-ins for what DaemonClient.swift uses from the rest of the app.
enum TranscriptPage {
    static let first = 40
    static let older = 100
}

struct AttachLimits {
    init() {}
    init(hello: [String: Any]?) {}
}

@MainActor final class Drafts {
    static let shared = Drafts()
    func adopt(from old: String, to new: String) {}
}

@MainActor final class TranscriptCache {
    static let shared = TranscriptCache()
    func adopt(from old: String, to new: String) {}
}

/// A daemon in a box: answers `hello` as `node` and `file` with "direct",
/// or refuses the connection, or never says anything.
final class FakeLine: LineTransport, @unchecked Sendable {
    enum Mode { case ok(String), refuse, silent, opError(String) }
    let mode: Mode
    nonisolated(unsafe) static var sent: [[String: Any]] = []
    private var onLine: (@MainActor (String) -> Void)?
    private var onClose: (@MainActor () -> Void)?
    private(set) var closed = false

    init(_ mode: Mode) { self.mode = mode }

    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) {
        self.onLine = onLine
        self.onClose = onClose
        if case .refuse = mode {
            DispatchQueue.main.async { MainActor.assumeIsolated { onClose() } }
        }
    }

    func send(_ data: Data) {
        guard let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        Self.sent.append(map)
        let id = map["id"] as? Int ?? 0
        var reply: [String: Any] = ["id": id]
        let hello = map["op"] as? String == "hello"
        switch mode {
        case .refuse, .silent:
            return
        case .ok(let node):
            reply["result"] = hello ? ["node": node]
                : ["data": Data("direct".utf8).base64EncodedString(), "size": 6, "eof": true] as [String: Any]
        case .opError(let text):
            if hello { reply["result"] = ["node": "N1"] } else { reply["error"] = text }
        }
        let line = String(data: try! JSONSerialization.data(withJSONObject: reply), encoding: .utf8)!
        let deliver = onLine
        DispatchQueue.main.async { MainActor.assumeIsolated { deliver?(line) } }
    }

    func close() {
        guard !closed else { return }
        closed = true
        let done = onClose
        DispatchQueue.main.async { MainActor.assumeIsolated { done?() } }
    }
}

/// A clock the tests move.
@MainActor final class Clock {
    var at = Date(timeIntervalSince1970: 1_000_000)
}

@MainActor func fresh(_ dials: @escaping (String, String?) -> [DirectDial]) -> (MediaRoutes, Clock) {
    let routes = MediaRoutes()
    let clock = Clock()
    routes.now = { clock.at }
    routes.connectTimeout = 0.5
    routes.dials = dials
    return (routes, clock)
}

@MainActor func ask(_ routes: MediaRoutes, node: String = "N1", relays: inout Int) async -> (String, MediaVia)? {
    var count = 0
    let result = try? await routes.call(node: node, link: "homemac",
                                        body: ["op": "file", "agent": "claude:a", "node": node, "path": "/x"],
                                        label: "File", seconds: 2, via: "mac") { body in
        count += 1
        return ["data": Data("relayed".utf8).base64EncodedString()] as [String: Any]
    }
    relays += count
    guard let (reply, via) = result, let map = reply as? [String: Any], let b64 = map["data"] as? String,
          let data = Data(base64Encoded: b64) else { return nil }
    return (String(decoding: data, as: UTF8.self), via)
}

@MainActor func checks() async {
    // Direct works: the node's own daemon answers, the relay is not asked,
    // and the request no longer names a node.
    do {
        FakeLine.sent = []
        let (routes, _) = fresh { _, _ in [DirectDial(key: "home", name: "homemac") { FakeLine(.ok("N1")) }] }
        var relays = 0
        let got = await ask(routes, relays: &relays)
        expect("direct: served by the node", got?.0 == "direct" && got?.1 == .direct("homemac"), "\(String(describing: got))")
        expect("direct: relay not asked", relays == 0)
        let file = FakeLine.sent.first { $0["op"] as? String == "file" }
        expect("direct: no node in the request", file != nil && file?["node"] == nil && file?["agent"] as? String == "claude:a")
        _ = await ask(routes, relays: &relays)
        expect("direct: the connection is reused", routes.dialCount == 1, "\(routes.dialCount) dials")
        expect("direct: own node is never dialed", await {
            var r = 0
            let before = routes.dialCount
            _ = try? await routes.call(node: nil, link: nil, body: ["op": "file"], label: "f", seconds: 1, via: "mac") { _ in
                r += 1
                return nil
            }
            return r == 1 && routes.dialCount == before
        }())
    }

    // Refused: falls back at once, remembers, tries again after `forget`.
    do {
        let (routes, clock) = fresh { _, _ in [DirectDial(key: "home", name: "homemac") { FakeLine(.refuse) }] }
        var relays = 0
        let first = await ask(routes, relays: &relays)
        expect("refused: relayed", first?.0 == "relayed" && first?.1 == .relayed("mac"))
        _ = await ask(routes, relays: &relays)
        expect("refused: not dialed again within the memory", routes.dialCount == 1, "\(routes.dialCount) dials")
        clock.at += routes.forget + 1
        _ = await ask(routes, relays: &relays)
        expect("refused: dialed again after the memory expires", routes.dialCount == 2, "\(routes.dialCount) dials")
        expect("refused: every request answered by the relay", relays == 3)
    }

    // Silent host (no route): relayed after the connect timeout, not later.
    do {
        let (routes, _) = fresh { _, _ in [DirectDial(key: "home", name: "homemac") { FakeLine(.silent) }] }
        var relays = 0
        let t0 = Date()
        let got = await ask(routes, relays: &relays)
        let took = Date().timeIntervalSince(t0)
        expect("silent: relayed within the connect timeout", got?.0 == "relayed" && took < 1.5, String(format: "%.2f s", took))
    }

    // Another node answered: not trusted, and that host is not tried for
    // this node again even after the memory expires.
    do {
        let (routes, clock) = fresh { _, _ in [DirectDial(key: "home", name: "homemac") { FakeLine(.ok("OTHER")) }] }
        var relays = 0
        let got = await ask(routes, relays: &relays)
        expect("mismatch: relayed", got?.0 == "relayed" && got?.1 == .relayed("mac"))
        clock.at += routes.forget + 1
        _ = await ask(routes, relays: &relays)
        expect("mismatch: that host is skipped for this node", routes.dialCount == 1, "\(routes.dialCount) dials")
        expect("mismatch: both relayed", relays == 2)
    }

    // Several hosts: the one that is the node wins, the wrong one is closed.
    do {
        let (routes, _) = fresh { _, _ in
            [DirectDial(key: "a", name: "a") { FakeLine(.ok("OTHER")) },
             DirectDial(key: "b", name: "homemac") { FakeLine(.ok("N1")) }]
        }
        var relays = 0
        let got = await ask(routes, relays: &relays)
        expect("race: the matching host serves", got?.1 == .direct("homemac") && relays == 0, "\(String(describing: got))")
    }

    // An op error that is not about the file: relayed and remembered; one
    // about the file: relayed, not remembered.
    do {
        let (routes, _) = fresh { _, _ in [DirectDial(key: "h", name: "homemac") { FakeLine(.opError("forbidden: no")) }] }
        var relays = 0
        let got = await ask(routes, relays: &relays)
        expect("op error: relayed", got?.0 == "relayed")
        expect("op error: remembered", routes.current(node: "N1") == nil)
        expect("aboutTheFile", MediaRoutes.aboutTheFile(DaemonFailure.remote("not_found: /x"))
            && !MediaRoutes.aboutTheFile(DaemonFailure.remote("forbidden: x"))
            && !MediaRoutes.aboutTheFile(DaemonFailure.timedOut("File")))
    }

    // Idle connections close.
    do {
        let (routes, clock) = fresh { _, _ in [DirectDial(key: "home", name: "homemac") { FakeLine(.ok("N1")) }] }
        var relays = 0
        _ = await ask(routes, relays: &relays)
        expect("idle: open after use", routes.current(node: "N1") == "homemac")
        clock.at += routes.idle + 1
        routes.sweepNow()
        expect("idle: closed after the idle time", routes.current(node: "N1") == nil)
        _ = await ask(routes, relays: &relays)
        expect("idle: dialed again on the next read", routes.dialCount == 2 && relays == 0)
    }
}

/// A child process's stdin and stdout as a line transport (the app's
/// SSHLine, with the ssh done by the child).
final class ProcessLine: LineTransport, @unchecked Sendable {
    let process = Process()
    let input = Pipe()
    let output = Pipe()

    init(_ command: String) {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) {
        try! process.run()
        let handle = output.fileHandleForReading
        Thread.detachNewThread {
            var pending = LineBuffer()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                let lines = pending.append(chunk)
                if !lines.isEmpty {
                    DispatchQueue.main.async { MainActor.assumeIsolated { lines.forEach(onLine) } }
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { onClose() } }
        }
    }

    func send(_ data: Data) {
        var line = data
        line.append(10)
        input.fileHandleForWriting.write(line)
    }

    func close() { if process.isRunning { process.terminate() } }
}

/// The same file, direct and relayed, through `MediaRoutes` and the app's
/// range loader.
@MainActor func bench(_ args: [String]) async {
    let (agent, node, path, directCommand, relayCommand) = (args[0], args[1], args[2], args[3], args[4])
    let relay = DaemonClient(ProcessLine(relayCommand))
    relay.compress = true
    relay.start()
    _ = try! await relay.hello()
    for mode in ["direct", "relayed", "direct-refused"] {
        let routes = MediaRoutes()
        routes.dials = { _, _ in
            switch mode {
            case "direct": [DirectDial(key: "d", name: "homemac") { ProcessLine(directCommand) }]
            case "direct-refused": [DirectDial(key: "d", name: "homemac") { ProcessLine("ssh -o BatchMode=yes -o ConnectTimeout=3 nobody@100.92.81.34 true") }]
            default: []
            }
        }
        let call: @MainActor ([String: Any], Double) async throws -> ([String: Any], MediaVia) = { body, seconds in
            let (reply, via) = try await routes.call(node: node, link: "homemac", body: body, label: "file", seconds: seconds,
                                                     via: "laptop") { body in
                try await relay.request(body, label: "file", seconds: seconds)
            }
            return (reply as! [String: Any], via)
        }
        let t0 = Date()
        func ms() -> String { String(format: "%6.0f ms", Date().timeIntervalSince(t0) * 1000) }
        do {
            let (stat, via) = try await call(["op": "file_stat", "agent": agent, "node": node, "path": path], 30)
            let size = (stat["size"] as! NSNumber).int64Value
            let real = stat["path"] as! String
            print("[\(mode)] \(ms()) file_stat \(via.label) \(size) bytes")
            // First frame through the app's loader.
            let cache = URL(fileURLWithPath: NSTemporaryDirectory() + "z3route-\(mode)")
            try? FileManager.default.removeItem(at: cache)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let file = try SparseFile(final: cache.appendingPathComponent("v.mp4"), size: size)
            let loader = RangeLoader(file: file, mime: stat["mime"] as? String ?? "video/mp4") { @MainActor offset, length in
                let (reply, _) = try await call(["op": "file", "agent": agent, "node": node, "path": real,
                                                 "offset": offset, "len": length], 120)
                return reply["data"] as? Data ?? Data(base64Encoded: reply["data"] as? String ?? "") ?? Data()
            }
            let f0 = Date()
            let item = AVPlayerItem(asset: loader.asset(name: "v.mp4"))
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.play()
            while Date().timeIntervalSince(f0) < 120 {
                let now = output.itemTime(forHostTime: CACurrentMediaTime())
                if output.hasNewPixelBuffer(forItemTime: now), output.pixelBufferAndDisplayTime(forItemTime: now) != nil {
                    print("[\(mode)] first frame \(String(format: "%.2f", Date().timeIntervalSince(f0))) s after file_stat (\(loader.fetched) bytes)")
                    break
                }
                if item.status == .failed { print("[\(mode)] player failed \(item.error.map { "\($0)" } ?? "")"); break }
                try await Task.sleep(for: .milliseconds(5))
            }
            player.pause()
            loader.cancelAll()
            try? FileManager.default.removeItem(at: cache)
            // Whole file, four chunks in flight.
            let chunk: Int64 = 4 * 1024 * 1024
            let w0 = Date()
            var next: Int64 = 0
            var got: Int64 = 0
            var vias: Set<String> = []
            var window: [Task<(Int, String), Error>] = []
            func add() {
                guard next < size else { return }
                let offset = next
                next += chunk
                let body: [String: Any] = ["op": "file", "agent": agent, "node": node, "path": real, "offset": offset, "len": chunk]
                nonisolated(unsafe) let request = body
                window.append(Task { @MainActor in
                    let (reply, via) = try await call(request, 120)
                    let data = reply["data"] as? Data ?? Data(base64Encoded: reply["data"] as? String ?? "") ?? Data()
                    return (data.count, via.label)
                })
            }
            for _ in 0..<4 { add() }
            while !window.isEmpty {
                let (count, via) = try await window.removeFirst().value
                got += Int64(count)
                vias.insert(via)
                add()
            }
            let secs = Date().timeIntervalSince(w0)
            print("[\(mode)] whole file \(got) bytes in \(String(format: "%.1f", secs)) s = \(String(format: "%.1f", Double(got) / secs / 1e6)) MB/s via \(vias.sorted())")
        } catch {
            print("[\(mode)] \(ms()) error \(error)")
        }
        routes.closeAll()
    }
    relay.close()
}

let args = Array(CommandLine.arguments.dropFirst())
setvbuf(stdout, nil, _IOLBF, 0)
if args.first == "bench" {
    Task { @MainActor in
        await bench(Array(args.dropFirst()))
        exit(0)
    }
} else {
    Task { @MainActor in
        await checks()
        print(failures == 0 ? "route: all ok" : "route: \(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
dispatchMain()
