import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// A remote file copied piece by piece into a sparse file on disk: which
/// 64 KB blocks are here is kept in a small map beside it, so a seek back,
/// a replay or the next viewer reads what was fetched before. When every
/// block is here the copy moves to `final` (the whole-file cache entry)
/// and the map goes.
final class SparseFile: @unchecked Sendable {
    static let block: Int64 = 64 * 1024

    let size: Int64
    let final: URL
    let part: URL
    let map: URL
    private let lock = NSLock()
    private var have: [UInt8]
    private var present = 0
    private var writer: FileHandle?

    var blocks: Int { have.count }

    init(final: URL, size: Int64) throws {
        self.final = final
        self.size = size
        part = final.appendingPathExtension("part")
        map = final.appendingPathExtension("map")
        let count = Int((size + Self.block - 1) / Self.block)
        have = [UInt8](repeating: 0, count: count)
        let files = FileManager.default
        if files.fileExists(atPath: final.path) {
            have = [UInt8](repeating: 1, count: count)
            present = count
            return
        }
        if files.fileExists(atPath: part.path), let saved = try? Data(contentsOf: map), saved.count == count {
            have = [UInt8](saved)
            present = have.reduce(0) { $0 + Int($1) }
        } else {
            try? files.removeItem(at: map)
            files.createFile(atPath: part.path, contents: nil)
            let handle = try FileHandle(forWritingTo: part)
            // Sparse: blocks not written take no space.
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        writer = try FileHandle(forWritingTo: part)
    }

    deinit { try? writer?.close() }

    var complete: Bool { lock.withLock { present == have.count } }
    var fraction: Double { lock.withLock { have.isEmpty ? 1 : Double(present) / Double(have.count) } }

    func has(_ block: Int) -> Bool { lock.withLock { have[block] != 0 } }

    /// The blocks `range` touches.
    func blocks(_ range: Range<Int64>) -> Range<Int> {
        guard !range.isEmpty else { return 0..<0 }
        return Int(range.lowerBound / Self.block)..<Int((range.upperBound - 1) / Self.block + 1)
    }

    func range(ofBlocks blocks: Range<Int>) -> Range<Int64> {
        Int64(blocks.lowerBound) * Self.block..<min(size, Int64(blocks.upperBound) * Self.block)
    }

    /// Bytes of blocks that are here.
    func read(_ range: Range<Int64>) throws -> Data {
        let url = lock.withLock { present == have.count && writer == nil ? final : part }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        return try handle.read(upToCount: range.count) ?? Data()
    }

    /// `data` fetched for whole blocks starting at block `first`.
    func write(_ data: Data, block first: Int) throws {
        try lock.withLock {
            guard let writer else { return }
            try writer.seek(toOffset: UInt64(Int64(first) * Self.block))
            try writer.write(contentsOf: data)
            let end = Int64(first) * Self.block + Int64(data.count)
            var b = first
            while b < have.count, min(size, Int64(b + 1) * Self.block) <= end {
                if have[b] == 0 {
                    have[b] = 1
                    present += 1
                }
                b += 1
            }
            if present == have.count {
                try writer.close()
                self.writer = nil
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: part, to: final)
                try? FileManager.default.removeItem(at: map)
            } else {
                try? Data(have).write(to: map)
            }
        }
    }
}

enum StreamError: LocalizedError {
    case short(Int, Int)
    case changed
    var errorDescription: String? {
        switch self {
        case .short(let got, let want): "Got \(got) bytes of \(want)"
        case .changed: "The file changed on its host"
        }
    }
}

/// Plays a remote video while it downloads: AVPlayer asks for byte ranges
/// (the head, the tail for an MP4 whose index is at the end, then on from
/// where it plays) and each is served from the sparse copy, the missing
/// blocks fetched with ranged reads (`fetch`, the daemon's `file` op) in
/// pieces of at most 512 KB, six pieces in flight. A request to the end
/// keeps fetching while the video plays, so the whole file lands in the
/// cache in the end.
final class RangeLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    typealias Fetch = @Sendable (_ offset: Int64, _ length: Int) async throws -> Data

    static let scheme = "z3stream"
    static let piece: Int64 = 512 * 1024
    /// Pieces in flight for one request: 3 MB. A long-lived ssh link that
    /// idles between requests restarts slowly (a lossy path, ~170 ms), and
    /// TCP only opens its window while there is data waiting: deeper keeps
    /// the pipe full. Bytes asked for are sent whatever happens later, so a
    /// seek waits behind at most this much.
    nonisolated(unsafe) static var ahead = 6

    let file: SparseFile
    let mime: String
    private let fetch: Fetch
    private let queue = DispatchQueue(label: "z3.media.loader")
    private let lock = NSLock()
    private var serving: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Fetches in flight, by every block they bring.
    private var inflight: [Int: Task<Void, Error>] = [:]
    /// Called with the fraction of blocks here, after each fetch.
    var onProgress: (@Sendable (Double) -> Void)?
    /// Each request AVPlayer made and each fetch, for the test harness.
    var log: (@Sendable (String) -> Void)?
    private(set) var fetched: Int64 = 0

    init(file: SparseFile, mime: String, fetch: @escaping Fetch) {
        self.file = file
        self.mime = mime
        self.fetch = fetch
    }

    /// An asset on a custom scheme, so AVFoundation asks this loader for
    /// its bytes. The asset holds the delegate weakly: keep the loader.
    func asset(name: String) -> AVURLAsset {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = "media"
        parts.path = "/" + name
        let asset = AVURLAsset(url: parts.url ?? URL(string: "\(Self.scheme)://media/video.mp4")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = UTType(mimeType: mime)?.identifier ?? AVFileType.mp4.rawValue
            info.contentLength = file.size
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let start = data.currentOffset
        let end = data.requestsAllDataToEndOfResource ? file.size : min(file.size, data.requestedOffset + Int64(data.requestedLength))
        log?(String(format: "ask %lld..<%lld%@", start, end, data.requestsAllDataToEndOfResource ? " (to end)" : ""))
        let key = ObjectIdentifier(request)
        nonisolated(unsafe) let request = request
        let task = Task { [weak self] in
            await self?.serve(request, start..<max(start, end))
            self?.lock.withLock { _ = self?.serving.removeValue(forKey: key) }
        }
        lock.withLock { serving[key] = task }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        lock.withLock { serving.removeValue(forKey: ObjectIdentifier(request)) }?.cancel()
    }

    /// Stop serving (the viewer closed).
    func cancelAll() {
        let tasks = lock.withLock {
            let all = Array(serving.values)
            serving = [:]
            return all
        }
        tasks.forEach { $0.cancel() }
    }

    private func serve(_ request: AVAssetResourceLoadingRequest, _ range: Range<Int64>) async {
        var at = range.lowerBound
        var served = 0
        do {
            while at < range.upperBound {
                try Task.checkCancellation()
                let want = at..<min(range.upperBound, (at / Self.piece + 1) * Self.piece)
                // This piece and the next few of the same request, more as
                // the request goes on: AVPlayer's first look at the head is
                // often followed at once by one at the tail, which should
                // not wait behind megabytes of head.
                var next = want.upperBound
                for _ in 0..<min(Self.ahead - 1, served) where next < range.upperBound {
                    let piece = next..<min(range.upperBound, next + Self.piece)
                    schedule(file.blocks(piece))
                    next = piece.upperBound
                }
                try await wait(file.blocks(want))
                try Task.checkCancellation()
                request.dataRequest?.respond(with: try file.read(want))
                at = want.upperBound
                served += 1
            }
            request.finishLoading()
        } catch is CancellationError {
        } catch {
            log?("failed \(error.localizedDescription)")
            request.finishLoading(with: error)
        }
    }

    /// Wait until every block of `blocks` is here, fetching what nobody is.
    private func wait(_ blocks: Range<Int>) async throws {
        schedule(blocks)
        for b in blocks where !file.has(b) {
            let task = lock.withLock { inflight[b] }
            if let task {
                try await task.value
            } else if !file.has(b) {
                // A fetch that failed for another request: again, for this one.
                schedule(b..<b + 1)
                try await lock.withLock { inflight[b] }?.value
            }
        }
    }

    /// Start fetches for the blocks of `blocks` that are neither here nor
    /// coming, one fetch per run of them.
    private func schedule(_ blocks: Range<Int>) {
        lock.lock()
        defer { lock.unlock() }
        var b = blocks.lowerBound
        while b < blocks.upperBound {
            guard !file.has(b), inflight[b] == nil else {
                b += 1
                continue
            }
            var end = b + 1
            while end < blocks.upperBound, !file.has(end), inflight[end] == nil { end += 1 }
            let run = b..<end
            let bytes = file.range(ofBlocks: run)
            let task = Task { [weak self, fetch, file] in
                let data = try await fetch(bytes.lowerBound, bytes.count)
                guard data.count == bytes.count else { throw StreamError.short(data.count, bytes.count) }
                try file.write(data, block: run.lowerBound)
                guard let self else { return }
                self.lock.withLock { self.fetched += Int64(data.count) }
                self.log?(String(format: "got %lld..<%lld", bytes.lowerBound, bytes.upperBound))
                self.onProgress?(file.fraction)
            }
            for i in run { inflight[i] = task }
            Task { [weak self] in
                _ = try? await task.value
                guard let self else { return }
                self.lock.withLock {
                    for i in run where self.inflight[i] == task { self.inflight[i] = nil }
                }
            }
            b = end
        }
    }
}
