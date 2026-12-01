import AVFoundation
import CoreTransferable
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Files for the composer: pictures shrunk to 1600 px JPEG (a full-size
/// photo is megabytes over ssh and the model reads no more from it), other
/// files as they are. Shared by the phone and the Mac.
enum ComposerFiles {
    static let maxSide = 1600

    /// A picked or pasted file, ready to go out; nil when it cannot be read.
    static func prepare(_ data: Data, name: String, type: UTType? = nil) -> OutgoingFile? {
        let kind = type ?? UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        if kind.conforms(to: .image), let jpeg = shrink(data) {
            let stem = (name as NSString).deletingPathExtension
            return OutgoingFile(name: (stem.isEmpty ? "image" : stem) + ".jpg", mime: "image/jpeg", data: jpeg)
        }
        guard !data.isEmpty else { return nil }
        return OutgoingFile(name: name.isEmpty ? "file" : name,
                            mime: kind.preferredMIMEType ?? "application/octet-stream", data: data)
    }

    /// At most `maxSide` on the long edge, JPEG at 0.8, oriented upright.
    static func shrink(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// Whatever the clipboard holds that can be sent: pictures, or files
    /// copied in Finder.
    @MainActor
    static func fromClipboard() -> [OutgoingFile] {
        #if os(iOS)
        let board = UIPasteboard.general
        return (board.images ?? []).enumerated().compactMap { index, image in
            image.pngData().flatMap { prepare($0, name: "pasted-\(index + 1).png", type: .png) }
        }
        #else
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.compactMap(fromFile)
        }
        if let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation {
            return [prepare(tiff, name: "pasted.png", type: .tiff)].compactMap { $0 }
        }
        return []
        #endif
    }

    /// A file on disk (Mac: the file importer, a drop, a Finder copy).
    static func fromFile(_ url: URL) -> OutgoingFile? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return prepare(data, name: url.lastPathComponent,
                       type: (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType)
    }

    @MainActor
    static var clipboardHasFiles: Bool {
        #if os(iOS)
        UIPasteboard.general.hasImages
        #else
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self, NSURL.self],
                                           options: [.urlReadingFileURLsOnly: true])
        #endif
    }
}

/// Videos for the composer. The original goes when it fits the daemon's
/// per-file limit (`hello`'s `attach.max_file`); otherwise it is
/// re-encoded with the best preset that fits: 1080p, 720p, 540p, then the
/// medium and low presets. Still too large, it says so with the size.
enum ComposerVideo {
    enum Failure: LocalizedError {
        case tooLarge(bytes: Int, seconds: Double, limit: Int)
        case unreadable
        var errorDescription: String? {
            switch self {
            case .tooLarge(let bytes, let seconds, let limit):
                "This \(Int(seconds.rounded())) s video is \(AttachLimits.size(bytes)) even at the lowest quality; the daemon takes at most \(AttachLimits.size(limit)) per file. Trim it and try again."
            case .unreadable: "Could not read that video"
            }
        }
    }

    static func isVideo(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .movie) ?? false
    }

    static let presets = [AVAssetExportPreset1920x1080, AVAssetExportPreset1280x720, AVAssetExportPreset960x540,
                          AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]

    /// The clip ready to send, at most `limit` bytes. `progress` is the
    /// export's, 0...1; nothing is reported when the original fits.
    static func prepare(_ url: URL, name: String, limit: Int,
                        progress: @escaping @MainActor (Double) -> Void) async throws -> OutgoingFile {
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let poster = await posterJPEG(asset)
        let stem = (name as NSString).deletingPathExtension
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        if size <= limit {
            guard let data = try? Data(contentsOf: url) else { throw Failure.unreadable }
            let type = UTType(filenameExtension: url.pathExtension) ?? .movie
            return OutgoingFile(name: name, mime: type.preferredMIMEType ?? "video/mp4", data: data,
                                poster: poster, duration: seconds)
        }
        // Each preset's estimate first, so only the likely fit is encoded
        // (an estimate can be off; a miss tries the next one down).
        var candidates: [String] = []
        for preset in presets {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.outputFileType = .mp4
            let estimate = (try? await session.estimatedOutputFileLengthInBytes).map(Int.init) ?? 0
            if estimate == 0 || estimate <= limit * 105 / 100 { candidates.append(preset) }
        }
        if candidates.isEmpty { candidates = [presets.last!] }
        var last = size
        for (step, preset) in candidates.enumerated() {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.shouldOptimizeForNetworkUse = true
            let left = Double(candidates.count - step)
            let watch = Task {
                for await state in session.states(updateInterval: 0.2) {
                    if case .exporting(let p) = state { await progress(min(0.99, p.fractionCompleted / max(1, left) + Double(step) / Double(candidates.count))) }
                }
            }
            defer { watch.cancel() }
            try await session.export(to: out, as: .mp4)
            let bytes = (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            last = bytes
            if bytes <= limit, let data = try? Data(contentsOf: out) {
                await progress(1)
                #if DEBUG
                FileHandle.standardError.write(Data("[video] \(preset) \(bytes) bytes (limit \(limit))\n".utf8))
                #endif
                return OutgoingFile(name: (stem.isEmpty ? "video" : stem) + ".mp4", mime: "video/mp4", data: data,
                                    poster: poster, duration: seconds)
            }
        }
        throw Failure.tooLarge(bytes: last, seconds: seconds, limit: limit)
    }

    /// The first frame, upright, at most 480 px, as JPEG.
    static func posterJPEG(_ asset: AVAsset) async -> Data? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let image = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// A movie from the photo library, copied out of the picker's sandbox.
struct PickedMovie: Transferable {
    let url: URL
    var name: String { String(url.lastPathComponent.dropFirst(37)) }
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-\(received.file.lastPathComponent)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

/// A video on its way into the composer: exporting, with Cancel.
struct Preparing: Identifiable {
    let id = UUID()
    var name: String
    var progress: Double = 0
    var task: Task<Void, Never>?
}

struct PreparingThumb: View {
    let item: Preparing
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "film").font(.system(size: 15))
            ProgressView(value: item.progress).frame(width: 40)
        }
        .foregroundStyle(Theme.Palette.muted)
        .frame(width: 56, height: 56)
        .background(Theme.Palette.raised)
        .clipShape(.rect(cornerRadius: Theme.Radius.small, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
            .stroke(Theme.Palette.border, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button("Cancel", systemImage: "xmark.circle.fill", action: cancel)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(.white, .black.opacity(0.65))
                .offset(x: 5, y: -5)
        }
        .accessibilityLabel("Compressing \(item.name)")
    }
}

/// A removable thumbnail above the composer's text.
struct FileThumb: View {
    let file: OutgoingFile
    let remove: () -> Void

    var body: some View {
        Group {
            if file.isImage, let image = Self.image(file.data) {
                image.resizable().scaledToFill()
            } else if file.isVideo {
                Color.black.opacity(0.4)
                    .overlay {
                        if let poster = file.poster, let image = Self.image(poster) {
                            image.resizable().scaledToFill()
                        }
                    }
                    .clipped()
                    .overlay {
                        Image(systemName: "play.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                            .shadow(radius: 2)
                    }
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 0) {
                            if let duration = file.duration { Text(ComposerVideo.clock(duration)) }
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.data.count), countStyle: .file))
                        }
                        .font(.system(size: 9, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .shadow(color: .black, radius: 1.5)
                        .padding(3)
                    }
            } else {
                VStack(spacing: 2) {
                    Image(systemName: "doc").font(.system(size: 18))
                    Text(file.name).font(.role(.small)).lineLimit(2).multilineTextAlignment(.center)
                }
                .foregroundStyle(Theme.Palette.muted)
                .padding(4)
            }
        }
        .frame(width: 56, height: 56)
        .background(Theme.Palette.raised)
        .clipShape(.rect(cornerRadius: Theme.Radius.small, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
            .stroke(Theme.Palette.border, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button("Remove", systemImage: "xmark.circle.fill", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(.white, .black.opacity(0.65))
                .offset(x: 5, y: -5)
        }
        .accessibilityLabel(file.name)
    }

    static func image(_ data: Data) -> Image? {
        #if os(iOS)
        UIImage(data: data).map { Image(uiImage: $0) }
        #else
        NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}
