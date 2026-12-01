import AVKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    /// The open agent's files, for the paths its transcript names.
    @Entry var media: MediaFiles? = nil
    /// Every media path of the message being drawn, for the viewer to
    /// swipe through.
    @Entry var mediaPaths: [String] = []
}

/// Under a paragraph or list item: a thumbnail for each picture it names,
/// a chip for each video, a line for each path that is not there. Each is
/// looked up when it scrolls into view.
struct MediaStrip: View {
    let paths: [String]
    @Environment(\.media) private var media

    var body: some View {
        if let media, !paths.isEmpty {
            // Pictures in a sideways row; what could not be shown (not
            // found, which one?, no access) as lines under it, never cut off.
            let notes = paths.filter { Self.isNote(media.state($0)) }
            let pictures = paths.filter { !notes.contains($0) }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if !pictures.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: Theme.Space.sm) {
                            ForEach(pictures, id: \.self) { path in
                                MediaThumb(path: path, media: media)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
                ForEach(notes, id: \.self) { path in
                    MediaThumb(path: path, media: media)
                }
            }
        }
    }
}

extension MediaStrip {
    static func isNote(_ state: MediaState) -> Bool {
        switch state {
        case .missing, .failed, .ambiguous, .denied: true
        default: false
        }
    }
}

struct MediaThumb: View {
    static let height: CGFloat = 180
    let path: String
    let media: MediaFiles
    /// The picture's height: 180 under a paragraph, small in a turn's strip.
    var height: CGFloat = MediaThumb.height
    @Environment(\.mediaPaths) private var all
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?
    @State private var error: String?
    @State private var seen = false

    private var isVideo: Bool { MediaPath.kind(path) == .video }

    var body: some View {
        content
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                if visible, !seen { seen = true; Task { await load() } }
            }
            .task(id: "\(media.allowed.contains(path)) \(media.retries)") { if seen { await load() } }
    }

    @ViewBuilder private var content: some View {
        switch media.state(path) {
        case .denied:
            Denied(path: path, media: media)
        case .missing:
            // Never silently plain text: what was not found, and a retry.
            Unfound(path: path, media: media, why: "not found on \(media.hostName)")
        case .failed(let why):
            Unfound(path: path, media: media, why: why)
        case .ambiguous(let candidates):
            Candidates(path: path, candidates: candidates, media: media)
        case .found(let stat) where isVideo && stat.size > MediaFiles.posterCap:
            chip(stat)
        case .found(let stat):
            Button { media.open(all, at: path) } label: { picture(stat) }
                .buttonStyle(.plain)
        default:
            // Not looked up yet: no space claimed, so a missing file costs
            // one line, not a box that collapses.
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func picture(_ stat: FileStat) -> some View {
        let big = !isVideo && stat.size > MediaFiles.autoCap && !media.allowed.contains(path)
        return ZStack {
            if let image {
                Image(decorative: image, scale: scale)
                    .resizable()
                    .aspectRatio(contentMode: height < Self.height ? .fill : .fit)
                    .overlay {
                        if isVideo {
                            Image(systemName: "play.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.white)
                                .frame(width: 52, height: 52)
                                .background(.black.opacity(0.5), in: .circle)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isVideo {
                            Text(Self.size(stat.size)).font(.role(.small)).tabularDigits()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black.opacity(0.55), in: .rect(cornerRadius: 4))
                                .padding(6)
                        }
                    }
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.small)
                    .fill(Theme.Palette.inlineCode.opacity(0.5))
                    .frame(width: height * 4 / 3)
                    .overlay {
                        if let error, height < Self.height {
                            Image(systemName: isVideo ? "video.slash" : "photo.badge.exclamationmark")
                                .foregroundStyle(Theme.Palette.muted)
                                .help(error)
                        } else if let error {
                            Text(error).font(.role(.small)).foregroundStyle(Theme.Palette.muted).padding(8)
                        } else if big {
                            Button("Load \(Self.size(stat.size))") { media.allowed.insert(path) }
                                .font(.role(.small))
                        } else {
                            ProgressView(value: media.progress[path] ?? 0).frame(width: min(80, height))
                        }
                    }
            }
        }
        .frame(height: height)
        .frame(width: height < Self.height ? height * 4 / 3 : nil)
        .frame(maxWidth: height < Self.height ? nil : 520, alignment: .leading)
        .clipShape(.rect(cornerRadius: Theme.Radius.small))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small).stroke(Theme.Palette.border, lineWidth: 1))
        .accessibilityLabel(Text((path as NSString).lastPathComponent))
    }

    private func chip(_ stat: FileStat) -> some View {
        Button { media.open(all, at: path) } label: {
            Label("\((path as NSString).lastPathComponent) · \(Self.size(stat.size))", systemImage: "play.rectangle")
                .font(.role(.small))
                .padding(.horizontal, Theme.Space.sm)
                .padding(.vertical, Theme.Space.xs)
                .background(Theme.Palette.inlineCode, in: .rect(cornerRadius: Theme.Radius.chip))
                .foregroundStyle(Theme.Palette.link)
        }
        .buttonStyle(.plain)
    }

    private func load() async {
        error = nil
        let state = await media.stat(path)
        guard let stat = state.stat, image == nil else { return }
        let cap = isVideo ? MediaFiles.posterCap : MediaFiles.autoCap
        guard stat.size <= cap || media.allowed.contains(path) else { return }
        do {
            let pixels = Int(height * 2 * scale)
            image = isVideo ? try await media.poster(path, pixels: pixels) : try await media.thumbnail(path, pixels: pixels)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// A path the agent named that is not there (or could not be read): a
/// failed link, plainly, with a retry.
struct Unfound: View {
    let path: String
    let media: MediaFiles
    let why: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "photo.badge.exclamationmark")
            Text("\(Text((path as NSString).lastPathComponent).strikethrough()) \(why)")
                .lineLimit(2)
            Button("Retry") { media.retry(path) }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Palette.link)
                .fontWeight(.semibold)
        }
        .font(.role(.small))
        .foregroundStyle(Theme.Palette.muted)
        .frame(maxWidth: 420, alignment: .leading)
    }
}

/// Several files the agent could have meant (`file_stat` candidates):
/// pick one, and it shows here like any other.
struct Candidates: View {
    let path: String
    let candidates: [String]
    let media: MediaFiles

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Label("Which \((path as NSString).lastPathComponent)?", systemImage: "questionmark.square.dashed")
                .foregroundStyle(Theme.Palette.muted)
            ForEach(candidates, id: \.self) { candidate in
                Button { media.choose(path, candidate) } label: {
                    Text(NewChats.short(candidate))
                        .font(.role(.small).monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, 3)
                        .background(Theme.Palette.inlineCode, in: .rect(cornerRadius: Theme.Radius.chip))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Palette.link)
            }
        }
        .font(.role(.small))
        .frame(maxWidth: 420, alignment: .leading)
    }
}

/// At the end of a turn: the pictures and videos the agent read, opened
/// or made in it (`media_refs`), less those its reply already shows. One
/// row of small thumbnails, "+N" past what fits.
struct TurnMedia: View {
    let turn: Turn
    @Environment(\.media) private var media
    static let side: CGFloat = 64
    static let most = 4

    var body: some View {
        if let media {
            let refs = Self.refs(turn, media)
            if !refs.isEmpty {
                let paths = refs.map(\.resolved)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("\(Self.verb(refs)) on \(media.hostName): \(paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))")
                        .font(.role(.small))
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(alignment: .top, spacing: Theme.Space.sm) {
                        ForEach(paths.prefix(Self.most), id: \.self) { path in
                            MediaThumb(path: path, media: media, height: Self.side)
                        }
                        if paths.count > Self.most {
                            Button { media.open(paths, at: paths[Self.most]) } label: {
                                Text("+\(paths.count - Self.most)")
                                    .font(.role(.small).weight(.semibold))
                                    .frame(width: Self.side, height: Self.side)
                                    .background(Theme.Palette.inlineCode, in: .rect(cornerRadius: Theme.Radius.small))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.Palette.link)
                        }
                    }
                    .environment(\.mediaPaths, paths)
                }
            }
        }
    }

    /// The turn's refs, oldest first, one per file, without those the
    /// reply's own text names (shown inline under it already).
    @MainActor static func refs(_ turn: Turn, _ media: MediaFiles) -> [MediaFiles.Ref] {
        let ids = Set(turn.work.map(\.id))
        let mine = media.refs.filter { ids.contains($0.item) && $0.exists && ($0.kind == "image" || $0.kind == "video") }
        guard !mine.isEmpty else { return [] }
        var inline = Set<String>()
        for item in turn.work where item.kind == "assistant" {
            for path in MarkdownBlock.linkingMedia(MarkdownBlock.parse(item.text ?? "")).paths.joined() {
                inline.insert(path)
                if let stat = media.state(path).stat { inline.insert(stat.path) }
            }
        }
        var seen = Set<String>()
        return mine.reversed().filter { ref in
            !inline.contains(ref.resolved) && !inline.contains(ref.path) && seen.insert(ref.resolved).inserted
        }
    }

    static func verb(_ refs: [MediaFiles.Ref]) -> String {
        let sources = Set(refs.map(\.source))
        if sources == ["open"] { return "Opened" }
        if sources.isSubset(of: ["write", "bash"]) { return "Made" }
        if sources == ["read"] { return "Looked at" }
        return sources.contains("open") ? "Opened" : "Pictures"
    }
}

/// The daemon may not read this folder (macOS privacy): say so plainly,
/// with a retry for after the owner allows it.
struct Denied: View {
    let path: String
    let media: MediaFiles
    var dark = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "lock")
            Text("The daemon on \(media.hostName) is not allowed to read this folder.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry") { media.retry(path) }
                .buttonStyle(.plain)
                .foregroundStyle(dark ? .white : Theme.Palette.link)
                .fontWeight(.semibold)
        }
        .font(.role(.small))
        .foregroundStyle(dark ? .white.opacity(0.75) : Theme.Palette.muted)
        .frame(maxWidth: 420, alignment: .leading)
    }
}

// MARK: - Viewer

/// Full screen: pinch or double-tap to zoom, drag to pan a zoomed
/// picture, swipe sideways through the message's pictures and videos,
/// swipe down to close. Share (and on the Mac save) in the corner.
struct MediaViewer: View {
    let media: MediaFiles
    let paths: [String]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss
    @State private var zoomed = false
    @State private var dx: CGFloat = 0
    @State private var dy: CGFloat = 0
    @State private var axis: Axis?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack {
                Color.black.opacity(1 - min(0.6, abs(dy) / 400)).ignoresSafeArea()
                HStack(spacing: 0) {
                    ForEach(paths.indices, id: \.self) { at in
                        Group {
                            if abs(at - index) <= 1 {
                                MediaPage(path: paths[at], media: media, zoomed: at == index ? $zoomed : .constant(false))
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: width, height: geo.size.height)
                    }
                }
                .offset(x: -CGFloat(index) * width + dx, y: dy)
                .frame(width: width, alignment: .leading)
                .clipped()
                .gesture(zoomed ? nil : pager(width))
                chrome
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .focusable()
        .focusEffectDisabled()
        #endif
        .onChange(of: index) { zoomed = false }
    }

    private func step(_ by: Int) {
        let next = index + by
        guard paths.indices.contains(next) else { return }
        withAnimation(.snappy(duration: 0.25)) { index = next }
    }

    private func pager(_ width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                if axis == nil {
                    axis = abs(value.translation.width) > abs(value.translation.height) ? .horizontal : .vertical
                }
                if axis == .horizontal {
                    var move = value.translation.width
                    // Resist past the ends.
                    if (index == 0 && move > 0) || (index == paths.count - 1 && move < 0) { move /= 3 }
                    dx = move
                } else {
                    dy = max(0, value.translation.height)
                }
            }
            .onEnded { value in
                defer { axis = nil }
                if axis == .horizontal {
                    let push = value.predictedEndTranslation.width
                    withAnimation(.snappy(duration: 0.25)) {
                        if push < -width / 3, index < paths.count - 1 { index += 1 }
                        if push > width / 3, index > 0 { index -= 1 }
                        dx = 0
                    }
                } else if value.predictedEndTranslation.height > 200 {
                    dismiss()
                } else {
                    withAnimation(.snappy(duration: 0.25)) { dy = 0 }
                }
            }
    }

    /// "direct · homemac · 18 MB/s", "via mac · 1.3 MB/s".
    static func describe(_ route: MediaFiles.Route) -> String {
        guard let rate = route.rate else { return route.via.label }
        return "\(route.via.label) · \(ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file))/s"
    }

    private var chrome: some View {
        VStack {
            HStack(spacing: Theme.Space.md) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
                }
                .keyboardShortcut(.cancelAction)
                VStack(alignment: .leading, spacing: 0) {
                    Text((paths[index] as NSString).lastPathComponent).font(.role(.ui).weight(.semibold)).lineLimit(1)
                    if paths.count > 1 {
                        Text("\(index + 1) of \(paths.count)").font(.role(.small)).foregroundStyle(.white.opacity(0.6))
                    }
                    if let route = media.routes[paths[index]] {
                        Text(Self.describe(route)).font(.role(.small)).tabularDigits()
                            .foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                    }
                }
                Spacer()
                #if os(macOS)
                if paths.count > 1 {
                    Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 30, height: 36) }
                        .disabled(index == 0)
                    Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 30, height: 36) }
                        .disabled(index == paths.count - 1)
                }
                #endif
                if let url = media.local(paths[index]) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
                    }
                    #if os(macOS)
                    Button { Self.save(url, name: (paths[index] as NSString).lastPathComponent) } label: {
                        Image(systemName: "square.and.arrow.down").frame(width: 36, height: 36)
                    }
                    .help("Save to Downloads and show it")
                    #endif
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
            .background(.black.opacity(0.45), in: .capsule)
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.sm)
            Spacer()
        }
        .opacity(dy > 0 ? 0 : 1)
    }

    #if os(macOS)
    static func save(_ url: URL, name: String) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = downloads.appendingPathComponent(name)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent("\(stem) \(n).\(ext)")
            n += 1
        }
        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        }
    }
    #endif
}

/// One picture or video in the viewer.
struct MediaPage: View {
    let path: String
    let media: MediaFiles
    @Binding var zoomed: Bool

    var body: some View {
        Group {
            switch media.state(path) {
            case .missing:
                message("questionmark.square.dashed", "Not found", path)
            case .denied:
                Denied(path: path, media: media, dark: true).padding(Theme.Space.xl)
            case .failed(let why):
                message("exclamationmark.triangle", why, path)
            case .found(let stat):
                if MediaPath.kind(path) == .video || stat.kind == "video" {
                    VideoPage(path: path, stat: stat, media: media)
                } else {
                    ZoomImage(path: path, stat: stat, media: media, zoomed: $zoomed)
                }
            default:
                ProgressView().tint(.white)
            }
        }
        .task(id: media.retries) { await media.stat(path) }
    }

    private func message(_ icon: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: icon).font(.system(size: 34))
            Text(title).font(.role(.ui).weight(.semibold))
            Text(detail).font(.role(.small)).multilineTextAlignment(.center).opacity(0.6)
        }
        .foregroundStyle(.white)
        .padding(Theme.Space.xl)
    }
}

/// Bytes still to come, or too large to fetch without asking: a button
/// with the size, then a bar with Cancel.
private struct Fetching: View {
    let path: String
    let stat: FileStat
    let media: MediaFiles
    let start: () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            if let done = media.progress[path] {
                ProgressView(value: done).frame(width: 220).tint(.white)
                Text("\(MediaThumb.size(Int64(done * Double(stat.size)))) of \(MediaThumb.size(stat.size))")
                    .font(.role(.small)).tabularDigits().opacity(0.7)
                Button("Cancel") { media.cancel(path) }
                    .buttonStyle(.bordered)
            } else {
                Button("Load \(MediaThumb.size(stat.size))", action: start)
                    .buttonStyle(.borderedProminent)
            }
        }
        .foregroundStyle(.white)
    }
}

struct ZoomImage: View {
    let path: String
    let stat: FileStat
    let media: MediaFiles
    @Binding var zoomed: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var error: String?
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panBase: CGSize = .zero
    @State private var go = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(pan)
                        .gesture(magnify)
                        .simultaneousGesture(zoomed ? panning : nil)
                        .onTapGesture(count: 2) { location in toggleZoom(at: location, in: geo.size) }
                } else if let error {
                    Text(error).foregroundStyle(.white.opacity(0.7))
                } else if stat.size > MediaFiles.autoCap && !media.allowed.contains(path) && media.progress[path] == nil {
                    Fetching(path: path, stat: stat, media: media) { media.allowed.insert(path); go += 1 }
                } else {
                    Fetching(path: path, stat: stat, media: media) { go += 1 }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: "\(go) \(media.retries)") { await load() }
    }

    private func load() async {
        guard image == nil else { return }
        error = nil
        guard stat.size <= MediaFiles.autoCap || media.allowed.contains(path) else { return }
        do {
            // Enough pixels for 3x zoom on this screen, never the 50 MP original.
            image = try await media.thumbnail(path, pixels: 4096)
            error = nil
        } catch is CancellationError {
        } catch {
            if (error as? CancellationError) == nil, media.progress[path] == nil, image == nil {
                self.error = error.localizedDescription
            }
        }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in scale = min(6, max(1, base * value.magnification)) }
            .onEnded { _ in
                base = scale
                if scale <= 1.01 { reset() } else { zoomed = true }
            }
    }

    private var panning: some Gesture {
        DragGesture()
            .onChanged { value in
                pan = CGSize(width: panBase.width + value.translation.width, height: panBase.height + value.translation.height)
            }
            .onEnded { _ in panBase = pan }
    }

    private func toggleZoom(at point: CGPoint, in size: CGSize) {
        withAnimation(.snappy(duration: 0.25)) {
            if scale > 1 {
                reset()
            } else {
                scale = 2.5
                base = 2.5
                // Zoom toward the tapped point.
                pan = CGSize(width: (size.width / 2 - point.x) * 1.5, height: (size.height / 2 - point.y) * 1.5)
                panBase = pan
                zoomed = true
            }
        }
    }

    private func reset() {
        scale = 1; base = 1; pan = .zero; panBase = .zero; zoomed = false
    }
}

/// A video: played while it downloads (ranged reads into the cache, see
/// `MediaFiles.streamAsset`), with how much is here as a thin bar.
struct VideoPage: View {
    let path: String
    let stat: FileStat
    let media: MediaFiles
    @State private var player: AVPlayer?
    @State private var error: String?
    @State private var go = 0

    var body: some View {
        ZStack {
            if let player {
                PlayerView(player: player)
                    .onDisappear {
                        player.pause()
                        media.endStream(path)
                    }
                if let buffered = media.buffered[path] {
                    VStack {
                        Spacer()
                        ProgressView(value: buffered)
                            .tint(.white.opacity(0.6))
                            .frame(maxWidth: 220)
                            .padding(.bottom, Theme.Space.xl * 3)
                    }
                    .allowsHitTesting(false)
                }
            } else if let error {
                VStack(spacing: Theme.Space.md) {
                    Text(error).foregroundStyle(.white.opacity(0.7))
                    Button("Try again") { self.error = nil; go += 1 }.buttonStyle(.bordered)
                }
            } else {
                Fetching(path: path, stat: stat, media: media) { go += 1 }
            }
        }
        .task(id: go) { await load() }
    }

    private func load() async {
        guard player == nil else { return }
        if let url = media.local(path) { player = AVPlayer(url: url); return }
        // A tap on a video means "play it": fetch right away, cancellable.
        guard go > 0 || stat.size <= MediaFiles.autoCap * 20 else { return }
        do {
            player = AVPlayer(playerItem: AVPlayerItem(asset: try media.streamAsset(path, stat)))
            player?.play()
        } catch is CancellationError {
        } catch {
            if media.progress[path] == nil, (error as? CancellationError) == nil, !(error.localizedDescription.contains("cancel")) {
                self.error = error.localizedDescription
            }
        }
    }
}

/// AVKit's own player view. (SwiftUI's `VideoPlayer` failed to load its
/// AVPlayerView superclass in the Mac debug build.)
#if os(iOS)
struct PlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        controller.player = player
    }
}
#else
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
#endif
