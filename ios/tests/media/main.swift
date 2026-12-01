// Media transfer: LineBuffer, DaemonClient.parse's off-main decode, the
// sparse cache and the range loader (MediaStream.swift).
//   ios/tests/run.sh                       the checks, no network
//   media bench <bridge command> <agent> <node|-> <path> [cache dir]
//       plays a video through the same loader the app uses, over a real
//       bridge (`~/.local/bin/agenthub link`, or `ssh host agenthub link`),
//       and prints the time to the first decoded frame and the bytes it took.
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

    func close() { process.terminate() }
}

func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("z3media-test-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@MainActor func checks() async {
    // LineBuffer: lines split anywhere, a long one in many pieces.
    var buffer = LineBuffer()
    var lines = buffer.append(Array("{\"a\":1}\n{\"b\"".utf8))
    expect("lines: one whole, one pending", lines == ["{\"a\":1}"])
    lines = buffer.append(Array(":2}\n\n{\"c\":3}\n".utf8))
    expect("lines: the rest, an empty line kept", lines == ["{\"b\":2}", "", "{\"c\":3}"], "\(lines)")
    let long = String(repeating: "x", count: 3_000_000)
    let bytes = Array("\(long)\nend\n".utf8)
    var got: [String] = []
    var at = 0
    let start = Date()
    while at < bytes.count {
        let end = min(bytes.count, at + 32 * 1024)
        got += buffer.append(bytes[at..<end])
        at = end
    }
    expect("lines: 3 MB in 32 KB pieces", got == [long, "end"])
    expect("lines: linear, not quadratic", Date().timeIntervalSince(start) < 0.5, "\(Date().timeIntervalSince(start)) s")

    // parse: a long base64 `data` result comes back as Data.
    let payload = Data((0..<200_000).map { UInt8($0 % 251) })
    let line = String(decoding: try! JSONSerialization.data(withJSONObject: ["id": 4, "result": ["data": payload.base64EncodedString(), "len": payload.count]]), as: UTF8.self)
    let parsed = DaemonClient.parse(line)
    expect("parse: data decoded off the main actor", ((parsed?["result"] as? [String: Any])?["data"] as? Data) == payload)
    let small = DaemonClient.parse("{\"id\":5,\"result\":{\"data\":\"aGk=\"}}")
    expect("parse: a short data field stays text", ((small?["result"] as? [String: Any])?["data"] as? String) == "aGk=")

    // The client keeps order when a long line is parsed off the main actor.
    final class Feed: LineTransport, @unchecked Sendable {
        var onLine: (@MainActor (String) -> Void)?
        func start(onLine: @escaping @MainActor (String) -> Void, onClose: @escaping @MainActor () -> Void) { self.onLine = onLine }
        func send(_ data: Data) {}
        func close() {}
    }
    let feed = Feed()
    let client = DaemonClient(feed)
    var events: [String] = []
    client.onEvent = { name, _ in events.append(name) }
    client.start()
    let big = String(decoding: try! JSONSerialization.data(withJSONObject: ["event": "big", "pad": String(repeating: "y", count: 400_000)]), as: UTF8.self)
    feed.onLine?("{\"event\":\"first\"}")
    feed.onLine?(big)
    feed.onLine?("{\"event\":\"after\"}")
    for _ in 0..<200 where events.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
    expect("client: order kept around a long line", events == ["first", "big", "after"], "\(events)")

    // SparseFile + RangeLoader over a local "remote" file.
    let dir = tempDir()
    let source = dir.appendingPathComponent("remote.bin")
    let size = 3 * 1024 * 1024 + 12345
    let content = Data((0..<size).map { UInt8(($0 * 7) % 253) })
    try! content.write(to: source)
    let final = dir.appendingPathComponent("cached.bin")
    let file = try! SparseFile(final: final, size: Int64(size))
    final class Count: @unchecked Sendable { var asks: [Range<Int64>] = []; let lock = NSLock() }
    let count = Count()
    let loader = RangeLoader(file: file, mime: "video/mp4") { offset, length in
        count.lock.withLock { count.asks.append(offset..<offset + Int64(length)) }
        let h = try FileHandle(forReadingFrom: source)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: length) ?? Data()
    }
    _ = loader
    // The tail first (an MP4 index at the end), then the head.
    try! file.write(content.subdata(in: (size - 12345 - 64 * 1024)..<size), block: file.blocks(Int64(size - 12345 - 64 * 1024)..<Int64(size)).lowerBound)
    expect("sparse: the tail is here", file.has(file.blocks - 1) && file.has(file.blocks - 2) && !file.has(0))
    expect("sparse: read back the tail", (try? file.read(Int64(size - 100)..<Int64(size))) == content.subdata(in: (size - 100)..<size))
    // A second open finds what the first fetched (the map).
    let again = try! SparseFile(final: final, size: Int64(size))
    expect("sparse: the map survives", again.has(again.blocks - 1) && !again.has(0) && abs(again.fraction - 2.0 / Double(again.blocks)) < 1e-9)
    // Fill the rest: the copy becomes the cached file and the map goes.
    for b in 0..<(again.blocks - 2) {
        let r = again.range(ofBlocks: b..<b + 1)
        try! again.write(content.subdata(in: Int(r.lowerBound)..<Int(r.upperBound)), block: b)
    }
    expect("sparse: complete moves to the cache entry", FileManager.default.fileExists(atPath: final.path)
        && !FileManager.default.fileExists(atPath: again.part.path) && !FileManager.default.fileExists(atPath: again.map.path))
    expect("sparse: the cached file is the remote file", (try? Data(contentsOf: final)) == content)
    let done = try! SparseFile(final: final, size: Int64(size))
    expect("sparse: a finished file needs nothing", done.complete && (try? done.read(0..<10)) == content.prefix(10))
    try? FileManager.default.removeItem(at: dir)
}

/// Time to the first decoded frame through the app's loader over a bridge.
@MainActor func bench(_ args: [String]) async {
    let (command, agent, node, path) = (args[0], args[1], args[2] == "-" ? nil : args[2], args[3])
    if let ahead = ProcessInfo.processInfo.environment["BENCH_AHEAD"].flatMap(Int.init) { RangeLoader.ahead = ahead }
    let cache = URL(fileURLWithPath: args.count > 4 ? args[4] : NSTemporaryDirectory() + "z3bench")
    try? FileManager.default.removeItem(at: cache)
    try! FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let t0 = Date()
    func ms() -> String { String(format: "%6.0f ms", Date().timeIntervalSince(t0) * 1000) }
    let client = DaemonClient(ProcessLine(command))
    client.compress = true
    client.start()
    var base: [String: Any] = ["agent": agent]
    if let node { base["node"] = node }
    do {
        _ = try await client.hello()
        print("\(ms()) hello")
        var body = base
        body["op"] = "file_stat"
        body["path"] = path
        let stat = try await client.request(body, label: "stat", seconds: 30) as! [String: Any]
        let size = (stat["size"] as! NSNumber).int64Value
        let real = stat["path"] as! String
        print("\(ms()) file_stat \(size) bytes \(stat["mime"] ?? "")")
        let file = try SparseFile(final: cache.appendingPathComponent("video.mp4"), size: size)
        let loader = RangeLoader(file: file, mime: stat["mime"] as? String ?? "video/mp4") { @MainActor offset, length in
            var body: [String: Any] = ["agent": agent]
            if let node { body["node"] = node }
            body["op"] = "file"
            body["path"] = real
            body["offset"] = offset
            body["len"] = length
            nonisolated(unsafe) let request = body
            let reply = try await client.request(request, label: "file", seconds: 120) as! [String: Any]
            return reply["data"] as? Data ?? Data(base64Encoded: reply["data"] as? String ?? "") ?? Data()
        }
        loader.log = { line in print(String(format: "%6.0f ms   ", Date().timeIntervalSince(t0) * 1000) + line) }
        let item = AVPlayerItem(asset: loader.asset(name: (real as NSString).lastPathComponent))
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        var ready = false
        while Date().timeIntervalSince(t0) < 300 {
            if !ready, item.status == .readyToPlay {
                ready = true
                print("\(ms()) ready to play (fetched \(loader.fetched) bytes)")
            }
            if item.status == .failed {
                print("\(ms()) FAILED \(item.error?.localizedDescription ?? "?")")
                exit(1)
            }
            let now = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: now), output.pixelBufferAndDisplayTime(forItemTime: now) != nil {
                print("\(ms()) FIRST FRAME at item time \(String(format: "%.2f", now.seconds)) s, fetched \(loader.fetched) bytes (\(String(format: "%.1f", Double(loader.fetched) / Double(size) * 100))% of the file)")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Keep playing a little: does it stall?
        let playFor = Double(ProcessInfo.processInfo.environment["BENCH_PLAY"] ?? "8") ?? 8
        let started = player.currentTime().seconds
        let wall = Date()
        try await Task.sleep(for: .seconds(playFor))
        print("\(ms()) played \(String(format: "%.1f", player.currentTime().seconds - started)) s of video in \(String(format: "%.1f", Date().timeIntervalSince(wall))) s; fetched \(loader.fetched) bytes; rate \(player.rate)")
        player.pause()
        loader.cancelAll()
        client.close()
    } catch {
        print("\(ms()) error \(error)")
        exit(1)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "bench" {
    Task { @MainActor in
        await bench(Array(args.dropFirst()))
        exit(0)
    }
} else {
    Task { @MainActor in
        await checks()
        print(failures == 0 ? "media: all ok" : "media: \(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
dispatchMain()
