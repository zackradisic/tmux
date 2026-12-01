import AVFoundation
import CryptoKit
import Foundation
import ImageIO

/// What `file_stat` said about a path (PROTOCOL.md "Files"): resolved on
/// the agent's own node.
struct FileStat: Equatable, Sendable {
    var path: String
    var size: Int64
    var mtime: Int64
    var mime: String
    var kind: String
}

enum MediaState: Equatable {
    case unknown, checking, missing
    /// `permission_denied`: macOS keeps the daemon out of Desktop,
    /// Documents and Downloads until the owner allows it.
    case denied
    case failed(String)
    case found(FileStat)
    /// Not under the agent's folder, and its transcript or a search found
    /// several files it could be: the owner picks (`file_stat` candidates).
    case ambiguous([String])

    var stat: FileStat? { if case .found(let stat) = self { stat } else { nil } }
}

/// The viewer's contents: the media paths of one message and which is shown.
struct MediaShow: Identifiable {
    let id = UUID()
    var paths: [String]
    var index: Int
}

enum MediaError: LocalizedError {
    case missing, noDaemon, bad(String)
    var errorDescription: String? {
        switch self {
        case .missing: "Not found"
        case .noDaemon: "Not connected"
        case .bad(let why): why
        }
    }
}

final class ImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// The files one agent's transcript names, read through its daemon: stat
/// on first sight, bytes in 4 MB `file` chunks into a disk cache keyed by
/// node, resolved path, mtime and size (a changed file is a new entry),
/// and small decoded thumbnails in memory. Full-size bitmaps are never
/// kept here; the viewer decodes what it shows.
@MainActor @Observable
final class MediaFiles {
    /// Pictures larger than this wait for a tap ("Load 34 MB").
    static let autoCap: Int64 = 10 * 1024 * 1024
    static let chunk = 4 * 1024 * 1024

    let agent: Agent
    @ObservationIgnored weak var source: (any DaemonSource)?
    private(set) var states: [String: MediaState] = [:]
    /// Download progress, 0...1, of files being fetched.
    private(set) var progress: [String: Double] = [:]
    /// Paths the user asked to load past the size cap.
    var allowed: Set<String> = []
    var show: MediaShow?

    @ObservationIgnored private var stats: [String: Task<MediaState, Never>] = [:]
    @ObservationIgnored private var fetches: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private let thumbs = NSCache<NSString, ImageBox>()

    init(agent: Agent, source: (any DaemonSource)?) {
        self.agent = agent
        self.source = source
    }

    func state(_ path: String) -> MediaState { states[path] ?? .unknown }

    /// A picture or video the agent read, opened or made, from `media_refs`
    /// (PROTOCOL.md "Files"): `item` is the tool call's key.
    struct Ref: Equatable {
        var path: String
        var resolved: String
        var exists: Bool
        var kind: String
        var source: String
        var item: String
    }
    private(set) var refs: [Ref] = []
    @ObservationIgnored private var refsLoading = false

    /// `media_refs`, newest first; an older daemon without it leaves none.
    func loadRefs() async {
        guard let source, !refsLoading else { return }
        refsLoading = true
        defer { refsLoading = false }
        guard let reply = try? await source.call(op("media_refs", ["limit": 100]),
                                                 label: "Pictures", seconds: 20) as? [String: Any],
              let rows = reply["refs"] as? [[String: Any]] else { return }
        let next = rows.compactMap { row -> Ref? in
            guard let item = row["item"] as? String, let resolved = row["resolved"] as? String else { return nil }
            return Ref(path: row["path"] as? String ?? resolved, resolved: resolved,
                       exists: row["exists"] as? Bool ?? true, kind: row["kind"] as? String ?? "",
                       source: row["source"] as? String ?? "", item: item)
        }
        if next != refs { refs = next }
    }

    /// One of `ambiguous`'s candidates, picked by the owner, stands for the path.
    func choose(_ path: String, _ candidate: String) {
        states[path] = .checking
        Task {
            let result = await loadStat(candidate)
            states[path] = result
            stats[path] = nil
            retries += 1
        }
    }

    func open(_ paths: [String], at path: String) {
        show = MediaShow(paths: paths.isEmpty ? [path] : paths, index: max(0, paths.firstIndex(of: path) ?? 0))
    }

    /// `file_stat`, once per path (a failure is retried on the next ask).
    @discardableResult func stat(_ path: String) async -> MediaState {
        if case .found = state(path) { return state(path) }
        if state(path) == .missing { return .missing }
        if let task = stats[path] { return await task.value }
        let task = Task { await self.loadStat(path) }
        stats[path] = task
        let result = await task.value
        if case .failed = result { stats[path] = nil }
        return result
    }

    /// Look again (after the owner grants the daemon access, say).
    func retry(_ path: String) {
        stats[path] = nil
        states[path] = .unknown
        retries += 1
    }

    /// Bumped by `retry`, so a view waiting on a path loads again.
    private(set) var retries = 0

    /// A per-agent op on this agent: its id and node, then `fields`.
    private func op(_ name: String, _ fields: [String: Any]) -> [String: Any] {
        agent.ref.body(name).merging(fields) { _, new in new }
    }

    /// Where the agent's files are: its node's link name, else the daemon's.
    var hostName: String { agent.link ?? source?.name ?? "its host" }

    /// The `attachment` op's request for a `@att/…` or `@img/…` key
    /// (files sent with a user message), else nil.
    private func attachmentRequest(_ key: String, offset: Int64, length: Int) -> [String: Any]? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var body = op("attachment", ["offset": offset, "length": length])
        if parts.first == "@att", parts.count >= 3 {
            body["attachment"] = parts[1]
        } else if parts.first == "@img", parts.count >= 4, let index = Int(parts[2]) {
            body["item"] = parts[1]
            body["index"] = index
        } else {
            return nil
        }
        return body
    }

    private func loadStat(_ path: String) async -> MediaState {
        if state(path) == .unknown { states[path] = .checking }
        let result: MediaState
        do {
            guard let source else { throw MediaError.noDaemon }
            if let body = attachmentRequest(path, offset: 0, length: 1) {
                let reply = try await source.call(body, label: "File", seconds: 20) as? [String: Any]
                guard let reply else { throw MediaError.bad("No answer") }
                let mime = reply["mime"] as? String ?? ""
                let found = MediaState.found(FileStat(path: path, size: (reply["bytes"] as? NSNumber)?.int64Value ?? 0,
                                                      mtime: 0, mime: mime,
                                                      kind: mime.hasPrefix("image/") ? "image" : mime.hasPrefix("video/") ? "video" : "other"))
                states[path] = found
                return found
            }
            let reply = try await routed(path, op("file_stat", ["path": path]), label: "File", seconds: 20)
                as? [String: Any]
            guard let reply else { throw MediaError.bad("No answer") }
            if reply["exists"] as? Bool == false {
                let candidates = reply["candidates"] as? [String] ?? []
                result = candidates.isEmpty ? .missing : .ambiguous(candidates)
            } else {
                result = .found(FileStat(path: reply["path"] as? String ?? path,
                                         size: (reply["size"] as? NSNumber)?.int64Value ?? 0,
                                         mtime: (reply["mtime_ms"] as? NSNumber)?.int64Value ?? 0,
                                         mime: reply["mime"] as? String ?? "",
                                         kind: reply["kind"] as? String ?? ""))
            }
        } catch {
            let text = error.localizedDescription
            result = text.contains("not_found") || text.hasPrefix("gone") || text.contains("no such attachment") ? .missing
                : text.contains("permission_denied") ? .denied : .failed(Self.short(text))
        }
        states[path] = result
        return result
    }

    /// "permission_denied: …" reads as "Permission denied".
    static func short(_ text: String) -> String {
        let code = text.split(separator: ":").first.map(String.init) ?? text
        if code.contains("_"), !code.contains(" ") {
            let words = code.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
        if text.contains("unknown op") || text.contains("unknown_op") { return "This daemon cannot read files yet" }
        return text
    }

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("z3media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func cacheURL(_ stat: FileStat) -> URL {
        let key = "\(agent.host)\t\(agent.node ?? "")\t\(stat.path)\t\(stat.mtime)\t\(stat.size)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = (stat.path as NSString).pathExtension
        return Self.folder.appendingPathComponent(ext.isEmpty ? hash : "\(hash).\(ext)")
    }

    /// The file on disk if it is already here.
    func local(_ path: String) -> URL? {
        guard let stat = state(path).stat else { return nil }
        let url = cacheURL(stat)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The whole file in the cache, fetched in chunks with progress.
    /// Cancelling (`cancel`) leaves nothing behind.
    func fetch(_ path: String) async throws -> URL {
        if let task = fetches[path] { return try await task.value }
        guard let stat = await stat(path).stat else {
            if case .failed(let why) = state(path) { throw MediaError.bad(why) }
            throw MediaError.missing
        }
        let dest = cacheURL(stat)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        let task = Task { try await self.download(path, stat, to: dest) }
        fetches[path] = task
        do {
            let url = try await task.value
            fetches[path] = nil
            return url
        } catch {
            fetches[path] = nil
            progress[path] = nil
            if error.localizedDescription.contains("permission_denied") { states[path] = .denied }
            throw error
        }
    }

    func cancel(_ path: String) {
        fetches[path]?.cancel()
        fetches[path] = nil
        progress[path] = nil
    }

    var downloading: Set<String> { Set(progress.keys) }

    /// One ranged read: the bytes, the file's size as the reply gives it,
    /// and whether it reached the end. A `file` reply's `data` arrives
    /// decoded already (`DaemonClient.parse`, off the main actor).
    private func piece(_ path: String, _ stat: FileStat, offset: Int64, length: Int, label: String) async throws
        -> (data: Data, size: Int64, done: Bool) {
        guard let source else { throw MediaError.noDaemon }
        let reply: [String: Any]?
        if let body = attachmentRequest(path, offset: offset, length: length) {
            // Attachments live with the relay's store copy: always relayed.
            reply = try await source.call(body, label: label, seconds: 90) as? [String: Any]
        } else {
            reply = try await routed(path, op("file", ["path": stat.path, "offset": offset, "len": length]),
                                     label: label, seconds: 90) as? [String: Any]
        }
        guard let reply, let data = reply["data"] as? Data ?? (reply["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw MediaError.bad("Bad reply")
        }
        let size = (reply["size"] as? NSNumber ?? reply["bytes"] as? NSNumber)?.int64Value ?? stat.size
        let done = (reply["eof"] as? Bool) ?? (reply["more"] as? Bool).map { !$0 } ?? true
        noteBytes(path, data.count)
        return (data, size, done)
    }

    // MARK: Route

    /// How a path's bytes are coming (direct from its node, or relayed)
    /// and the rate over the last few seconds, for the viewer.
    struct Route: Equatable {
        var via: MediaVia
        /// Bytes a second, once there are some.
        var rate: Double?
    }
    private(set) var routes: [String: Route] = [:]
    @ObservationIgnored private var samples: [String: [(at: Date, bytes: Int)]] = [:]

    /// A `file` or `file_stat` request about this agent's file: to the
    /// agent's own node directly when the app can reach it
    /// (`MediaRoutes`), else through the daemon the app is connected to.
    private func routed(_ path: String, _ body: [String: Any], label: String, seconds: Double) async throws -> Any? {
        guard let source else { throw MediaError.noDaemon }
        // The relay's own rows: that daemon reads the file itself.
        let node = agent.node.flatMap { $0.isEmpty || $0 == source.node ? nil : $0 }
        let (reply, came) = try await MediaRoutes.shared.call(
            node: node, link: agent.link, body: body, label: label, seconds: seconds,
            via: source.name) { body in
            try await source.call(body, label: label, seconds: seconds)
        }
        let via = node == nil ? MediaVia.direct(source.name) : came
        if routes[path]?.via != via { routes[path] = Route(via: via, rate: routes[path]?.rate) }
        return reply
    }

    private func noteBytes(_ path: String, _ count: Int) {
        let now = Date()
        var list = (samples[path] ?? []).filter { now.timeIntervalSince($0.at) < 4 }
        list.append((now, count))
        samples[path] = list
        guard list.count >= 2, let first = list.first else { return }
        let span = now.timeIntervalSince(first.at)
        guard span > 0.2 else { return }
        // The first sample's bytes arrived before the window began.
        let rate = Double(list.dropFirst().reduce(0) { $0 + $1.bytes }) / span
        if var route = routes[path] {
            route.rate = rate
            routes[path] = route
        }
    }

    /// Requests in flight for a whole-file fetch: a chunk's round trip
    /// overlaps the transfer of the one before.
    static let depth = 3

    private func download(_ path: String, _ stat: FileStat, to dest: URL) async throws -> URL {
        let temp = Self.folder.appendingPathComponent("part-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        defer { try? handle.close() }
        progress[path] = 0
        do {
            if stat.size > Int64(Self.chunk), attachmentRequest(path, offset: 0, length: 1) == nil {
                // Known size: chunks in parallel, written where they go.
                let chunk = Int64(Self.chunk)
                var next: Int64 = 0
                var got: Int64 = 0
                try await withThrowingTaskGroup(of: (Int64, Data, Int64).self) { group in
                    func add() {
                        guard next < stat.size else { return }
                        let offset = next
                        next += chunk
                        group.addTask { @MainActor in
                            let r = try await self.piece(path, stat, offset: offset, length: Self.chunk, label: "File")
                            return (offset, r.data, r.size)
                        }
                    }
                    for _ in 0..<Self.depth { add() }
                    while let (offset, data, size) = try await group.next() {
                        try Task.checkCancellation()
                        guard size == stat.size else { throw MediaError.bad("The file changed on its host") }
                        try handle.seek(toOffset: UInt64(offset))
                        try handle.write(contentsOf: data)
                        got += Int64(data.count)
                        progress[path] = min(1, Double(got) / Double(stat.size))
                        add()
                    }
                }
                guard got == stat.size else { throw MediaError.bad("Got \(got) bytes of \(stat.size)") }
            } else {
                var offset: Int64 = 0
                while true {
                    try Task.checkCancellation()
                    let r = try await piece(path, stat, offset: offset, length: Self.chunk, label: "File")
                    try handle.write(contentsOf: r.data)
                    offset += Int64(r.data.count)
                    progress[path] = r.size > 0 ? min(1, Double(offset) / Double(r.size)) : 1
                    if r.done || r.data.isEmpty { break }
                }
            }
            try handle.close()
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: temp, to: dest)
            progress[path] = nil
            return dest
        } catch {
            try? FileManager.default.removeItem(at: temp)
            progress[path] = nil
            throw error
        }
    }

    // MARK: Streaming video

    /// How much of a streamed video is on this device, 0...1, while it is
    /// not all here.
    private(set) var buffered: [String: Double] = [:]
    @ObservationIgnored private var streams: [String: RangeLoader] = [:]

    /// A video that plays while it downloads: the cached file when it is
    /// all here, else an asset whose bytes come in ranges (`RangeLoader`)
    /// into a sparse copy under the same cache key, which becomes the
    /// cached file once complete.
    func streamAsset(_ path: String, _ stat: FileStat) throws -> AVURLAsset {
        if let url = local(path) { return AVURLAsset(url: url) }
        let loader: RangeLoader
        if let open = streams[path], open.file.final == cacheURL(stat) {
            loader = open
        } else {
            let file = try SparseFile(final: cacheURL(stat), size: stat.size)
            loader = RangeLoader(file: file, mime: stat.mime) { [weak self] offset, length in
                guard let self else { throw MediaError.noDaemon }
                let r = try await self.piece(path, stat, offset: offset, length: length, label: "Video")
                guard r.size == stat.size else { throw StreamError.changed }
                return r.data
            }
            loader.onProgress = { [weak self] fraction in
                Task { @MainActor in self?.buffered[path] = fraction < 1 ? fraction : nil }
            }
            streams[path] = loader
            buffered[path] = file.fraction < 1 ? file.fraction : nil
        }
        return loader.asset(name: (stat.path as NSString).lastPathComponent)
    }

    /// The viewer let go of a streamed video: stop fetching for it.
    func endStream(_ path: String) {
        streams.removeValue(forKey: path)?.cancelAll()
        buffered[path] = nil
    }

    /// A picture scaled so its longer side is `pixels`, decoded off the
    /// main thread by ImageIO straight from the file.
    func thumbnail(_ path: String, pixels: Int) async throws -> CGImage {
        let key = "\(path)\t\(pixels)" as NSString
        if let box = thumbs.object(forKey: key) { return box.image }
        let url = try await fetch(path)
        let box = try await Task.detached(priority: .userInitiated) { () throws -> ImageBox in
            guard let image = Self.downsample(url, pixels: pixels) else { throw MediaError.bad("Not a picture") }
            return ImageBox(image)
        }.value
        thumbs.setObject(box, forKey: key)
        return box.image
    }

    /// Videos up to this are fetched for a poster frame in the transcript
    /// (the daemon's own attachment cap: a clip the owner sent).
    static let posterCap: Int64 = 21 * 1024 * 1024

    /// A video's frame near its start, scaled to `pixels`.
    func poster(_ path: String, pixels: Int) async throws -> CGImage {
        let key = "\(path)\tposter\(pixels)" as NSString
        if let box = thumbs.object(forKey: key) { return box.image }
        let url = try await fetch(path)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        let image = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image
        thumbs.setObject(ImageBox(image), forKey: key)
        return image
    }

    func cachedThumbnail(_ path: String, pixels: Int) -> CGImage? {
        thumbs.object(forKey: "\(path)\t\(pixels)" as NSString)?.image
    }

    nonisolated static func downsample(_ url: URL, pixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
