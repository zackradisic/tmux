import AVFoundation
import Speech
import SwiftUI

// Voice input for the composer, after T3 Code's (docs/internals/voice-input.md
// there): the app records, a transcriber turns the recording into text, and
// the text is inserted at the caret the recording started from. It edits
// the draft; it never sends.
//
// Two transcribers: the HOST's (the default whenever the connected daemon's
// `hello` advertises `speech.available`: the recording goes up over the same
// link and a local model there transcribes it), and Apple's on-device
// SpeechAnalyzer, the fallback when the host has none or the link is down,
// labelled as such. The `voiceEngine` setting forces either.

// MARK: Transcribers

/// What turns a recording into text. `prepare` binds it for one recording;
/// a live transcriber is fed the audio while it is captured and only
/// settles in `finish`.
@MainActor
protocol Transcriber: AnyObject {
    /// For the UI: where the audio goes.
    var label: String { get }
    /// Shown as the recording runs, when the transcriber streams.
    var partial: String { get }
    func prepare(progress: @escaping (Double) -> Void) async throws
    /// 16 kHz mono Float32, as captured.
    func feed(_ buffer: AVAudioPCMBuffer)
    /// The whole recording as 16 kHz mono 16-bit WAV; the transcript.
    func finish(wav: Data, progress: @escaping (Double) -> Void) async throws -> String
    func cancel()
}

struct TranscriberFailure: LocalizedError {
    var text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

/// The host's model, through its daemon (PROTOCOL.md, "Speech"), over the
/// same link as everything else. When the host streams, the audio goes up
/// as it is recorded (`transcribe_start`, `audio` chunks, partial text
/// back) and `transcribe_end` gives the text; otherwise the finished WAV
/// goes up in one `transcribe` (or through the stream ops when it is over
/// the 6 MB line limit), with the upload's progress.
@MainActor
final class HostTranscriber: Transcriber {
    let host: String
    private let client: () -> DaemonClient?
    private let streaming: Bool
    private(set) var partial = ""
    private var stream: String?
    private var bound: DaemonClient?
    /// pcm16 waiting to go up: sent every quarter second.
    private var pending = Data()

    init(host: String, streaming: Bool, client: @escaping () -> DaemonClient?) {
        self.host = host
        self.streaming = streaming
        self.client = client
    }

    var label: String { "on \(host)" }

    private static var language: String? {
        Locale.preferredLanguages.first.map { String($0.prefix(2)) }
    }

    func prepare(progress: @escaping (Double) -> Void) async throws {
        guard let client = client() else { throw TranscriberFailure("Not connected to \(host)") }
        bound = client
        guard streaming else { return }
        stream = try await client.transcribeStart(language: Self.language) { [weak self] text in self?.partial = text }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let stream, let bound else { return }
        pending.append(VoiceRecorder.pcm16(buffer))
        if pending.count >= 16000 / 4 * 2 {
            bound.audio(stream, pending)
            pending = Data()
        }
    }

    func finish(wav: Data, progress: @escaping (Double) -> Void) async throws -> String {
        guard let client = bound, !client.closed else { throw TranscriberFailure("The link to \(host) dropped") }
        if let stream {
            if !pending.isEmpty { client.audio(stream, pending) }
            pending = Data()
            self.stream = nil
            return try await client.transcribeEnd(stream)
        }
        let limit = 6 * 1024 * 1024
        if wav.count <= limit {
            progress(0.1)
            return try await client.transcribe(audio: wav, format: "wav", language: Self.language)
        }
        // Over one line: the stream ops, 1 MB of pcm16 at a time.
        let pcm = wav.dropFirst(44)
        let id = try await client.transcribeStart(language: Self.language) { _ in }
        var at = pcm.startIndex
        while at < pcm.endIndex {
            let next = min(at + 1024 * 1024, pcm.endIndex)
            client.audio(id, Data(pcm[at..<next]))
            at = next
            progress(Double(at - pcm.startIndex) / Double(pcm.count))
            await Task.yield()
        }
        return try await client.transcribeEnd(id)
    }

    func cancel() {
        if let stream { bound?.transcribeCancel(stream) }
        stream = nil
        pending = Data()
    }
}

/// Apple's on-device SpeechAnalyzer in the device's preferred language; its
/// model is downloaded through AssetInventory the first time. Live: the
/// partial text shows while recording.
@MainActor
final class AppleTranscriber: Transcriber {
    private(set) var partial = ""
    private var settled = ""
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var reader: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private var failure: Error?
    private(set) var locale: Locale?

    var label: String { "Apple on-device" }

    func prepare(progress: @escaping (Double) -> Void) async throws {
        // SpeechTranscriber is the better model but not on every device
        // (nor in the simulator); DictationTranscriber covers the rest.
        let speech = SpeechTranscriber.isAvailable
        guard let locale = speech ? await Self.locale() : await Self.dictationLocale() else {
            throw TranscriberFailure("On-device dictation does not support \(Locale.preferredLanguages.first ?? "this language")")
        }
        self.locale = locale
        let module: any SpeechModule
        let results: AsyncThrowingStream<(String, Bool), Error>
        if speech {
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                                reportingOptions: [.volatileResults], attributeOptions: [])
            module = transcriber
            results = Self.texts(transcriber.results) { (String($0.text.characters), $0.isFinal) }
        } else {
            let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            module = transcriber
            results = Self.texts(transcriber.results) { (String($0.text.characters), $0.isFinal) }
        }
        #if DEBUG
        print("VoiceInput: Apple \(speech ? "SpeechTranscriber" : "DictationTranscriber") \(locale.identifier)")
        #endif
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            let watch = Task {
                while !Task.isCancelled {
                    progress(request.progress.fractionCompleted)
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            defer { watch.cancel() }
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw TranscriberFailure("No audio format for on-device speech")
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        reader = Task { [weak self] in
            do {
                for try await (text, final) in results {
                    guard let self else { return }
                    if final {
                        self.settled += text
                        self.partial = self.settled
                    } else {
                        self.partial = self.settled + text
                    }
                }
            } catch {
                self?.failure = error
            }
        }
        try await analyzer.start(inputSequence: stream)
        self.analyzer = analyzer
        self.format = format
        input = continuation
    }

    private static func texts<S: AsyncSequence & Sendable>(_ sequence: S, _ map: @escaping @Sendable (S.Element) -> (String, Bool))
        -> AsyncThrowingStream<(String, Bool), Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in sequence { continuation.yield(map(element)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func dictationLocale() async -> Locale? {
        for id in Locale.preferredLanguages {
            if let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) {
                return locale
            }
        }
        return await DictationTranscriber.supportedLocale(equivalentTo: Locale.current)
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let format, let input else { return }
        if converter == nil { converter = AVAudioConverter(from: buffer.format, to: format) }
        guard let converter, let out = VoiceRecorder.convert(buffer, with: converter, to: format) else { return }
        input.yield(AnalyzerInput(buffer: out))
    }

    func finish(wav: Data, progress: @escaping (Double) -> Void) async throws -> String {
        input?.finish()
        input = nil
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
        await reader?.value
        analyzer = nil
        if let failure { throw failure }
        return settled.isEmpty ? partial : settled
    }

    func cancel() {
        input?.finish()
        input = nil
        reader?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
    }

    /// The first of the device's preferred languages the transcriber has.
    static func locale() async -> Locale? {
        for id in Locale.preferredLanguages {
            if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) {
                return locale
            }
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
    }
}

// MARK: Recorder

/// The microphone as 16 kHz mono: Float32 buffers for a live transcriber,
/// 16-bit samples kept for the WAV, and the level for the waveform.
final class VoiceRecorder: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples = Data()
    private var lastLevel = Date.distantPast

    func start(onLevel: @escaping @MainActor (Float) -> Void, onBuffer: @escaping @MainActor (AVAudioPCMBuffer) -> Void) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, let converter = AVAudioConverter(from: natural, to: Self.format) else {
            throw TranscriberFailure("No microphone input")
        }
        node.installTap(onBus: 0, bufferSize: 4096, format: natural) { [self] buffer, _ in
            guard let mono = Self.convert(buffer, with: converter, to: Self.format) else { return }
            let level = keep(mono)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let level { onLevel(level) }
                    onBuffer(mono)
                }
            }
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    /// Append as 16-bit; the level, at most ~15 times a second.
    private func keep(_ buffer: AVAudioPCMBuffer) -> Float? {
        guard let data = buffer.floatChannelData?[0] else { return nil }
        let count = Int(buffer.frameLength)
        var chunk = Data(capacity: count * 2)
        var sum: Float = 0
        for i in 0..<count {
            let v = max(-1, min(1, data[i]))
            sum += v * v
            var s = Int16(v * 32767).littleEndian
            withUnsafeBytes(of: &s) { chunk.append(contentsOf: $0) }
        }
        lock.lock()
        samples.append(chunk)
        let now = Date()
        let due = now.timeIntervalSince(lastLevel) > 0.066
        if due { lastLevel = now }
        lock.unlock()
        guard due, count > 0 else { return nil }
        let rms = (sum / Float(count)).squareRoot()
        return max(0, min(1, (20 * log10(max(rms, 1e-6)) + 50) / 50))
    }

    /// Stop and return the recording as WAV.
    func stop() -> Data {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        lock.lock()
        defer { samples = Data(); lock.unlock() }
        return Self.wav(samples, rate: 16000)
    }

    /// Float32 mono as little-endian 16-bit.
    static func pcm16(_ buffer: AVAudioPCMBuffer) -> Data {
        guard let data = buffer.floatChannelData?[0] else { return Data() }
        let count = Int(buffer.frameLength)
        var out = Data(capacity: count * 2)
        for i in 0..<count {
            var s = Int16(max(-1, min(1, data[i])) * 32767).littleEndian
            withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        }
        return out
    }

    static func wav(_ pcm: Data, rate: UInt32) -> Data {
        var out = Data()
        func put<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { out.append(contentsOf: $0) } }
        out.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + pcm.count))
        out.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        out.append(contentsOf: Array("data".utf8)); put(UInt32(pcm.count))
        out.append(pcm)
        return out
    }

    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if given {
                state.pointee = .noDataNow
                return nil
            }
            given = true
            state.pointee = .haveData
            return buffer
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }
}

// MARK: The draft

/// The draft as recording started: its owner, text and selection (in
/// characters).
struct VoiceDraft: Equatable {
    var owner: String
    var text: String
    var start: Int
    var end: Int

    enum Commit: Equatable {
        case commit(text: String, caret: Int)
        case stale
        case empty
    }

    /// T3 Code's rule (`resolveTranscriptCommit`): a draft that now belongs
    /// to something else is stale and the transcript is dropped; an edit
    /// made while recording is never replaced, the transcript goes after
    /// where the caret was, mapped through the edit; a word boundary is
    /// added where the neighbours need one.
    static func commit(captured: VoiceDraft, current: VoiceDraft?, transcript: String) -> Commit {
        guard let current, current.owner == captured.owner else { return .stale }
        let replacement = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty else { return .empty }
        let text = Array(current.text)
        let unchanged = current.text == captured.text
        let before = Array(captured.text)
        let end = unchanged ? captured.end
            : max(map(before, text, captured.end, suffixFirst: false), map(before, text, captured.end, suffixFirst: true))
        let start = unchanged ? captured.start : end
        var insertion = replacement
        if start == end {
            let left = start > 0 ? text[start - 1] : nil
            let right = end < text.count ? text[end] : nil
            let wordish = { (c: Character) in c.isLetter || c.isNumber }
            if let left, wordish(left) || ".!?,:;)]}'\"".contains(left), right == nil || right!.isWhitespace {
                insertion = " " + insertion
            }
            if let right, wordish(right) || "([{'\"".contains(right), left == nil || left!.isWhitespace {
                insertion += " "
            }
        }
        let result = Array(text[..<start]) + Array(insertion) + Array(text[end...])
        return .commit(text: String(result), caret: start + insertion.count)
    }

    /// Where `position` in `before` lands in `text`, after anything inserted
    /// at it.
    private static func map(_ before: [Character], _ text: [Character], _ position: Int, suffixFirst: Bool) -> Int {
        let shared = min(before.count, text.count)
        var prefix = 0, suffix = 0
        func scanSuffix(_ limit: Int) {
            while suffix < limit, before[before.count - 1 - suffix] == text[text.count - 1 - suffix] { suffix += 1 }
        }
        if suffixFirst { scanSuffix(shared) }
        while prefix < shared - suffix, before[prefix] == text[prefix] { prefix += 1 }
        if !suffixFirst { scanSuffix(shared - prefix) }
        if position < prefix { return position }
        if position >= before.count - suffix { return position + text.count - before.count }
        return text.count - suffix
    }
}

// MARK: Controller

/// One recording at a time: preparing, recording, transcribing, then the
/// commit (or an error with what to do about it).
@MainActor @Observable
final class VoiceInput {
    enum Phase: Equatable {
        case idle
        case preparing(Double?)
        case recording
        case transcribing(Double?)
        case error(String, settings: Bool)
    }

    private(set) var phase = Phase.idle
    private(set) var levels: [Float] = Array(repeating: 0, count: 16)
    private(set) var started: Date?
    private(set) var transcriber: (any Transcriber)?
    private var recorder: VoiceRecorder?
    private var captured: VoiceDraft?
    /// Bumped by cancel: a late result of an older operation is dropped.
    private var token = 0

    var busy: Bool {
        switch phase {
        case .idle, .error: false
        default: true
        }
    }

    func start(_ transcriber: any Transcriber, draft: VoiceDraft) async {
        guard !busy else { return }
        token += 1
        let mine = token
        self.transcriber = transcriber
        captured = draft
        phase = .preparing(nil)
        guard await Self.microphoneAllowed() else {
            phase = .error("The microphone is off for z3.", settings: true)
            return
        }
        do {
            try await transcriber.prepare { [weak self] done in
                if self?.token == mine { self?.phase = .preparing(done) }
            }
            guard token == mine else { return }
            let recorder = VoiceRecorder()
            try recorder.start(onLevel: { [weak self] level in
                guard let self, self.token == mine else { return }
                self.levels.removeFirst()
                self.levels.append(level)
            }, onBuffer: { [weak self] buffer in
                if self?.token == mine { transcriber.feed(buffer) }
            })
            self.recorder = recorder
            started = Date()
            phase = .recording
        } catch {
            guard token == mine else { return }
            transcriber.cancel()
            fail(error)
        }
    }

    /// Confirm: stop recording, transcribe, insert.
    func finish(commit: @escaping (String, Int) -> Void, current: @escaping () -> VoiceDraft?) async {
        guard phase == .recording, let recorder, let transcriber, let captured else { return }
        let mine = token
        let wav = recorder.stop()
        self.recorder = nil
        phase = .transcribing(nil)
        do {
            #if DEBUG
            print("VoiceInput: recorded \(wav.count) bytes of WAV")
            #endif
            let text = try await transcriber.finish(wav: wav) { [weak self] done in
                if self?.token == mine { self?.phase = .transcribing(done) }
            }
            guard token == mine else { return }
            reset()
            switch VoiceDraft.commit(captured: captured, current: current(), transcript: text) {
            case .commit(let text, let caret): commit(text, caret); phase = .idle
            case .stale: phase = .error("The draft changed owner while voice input ran; the transcript was not added.", settings: false)
            case .empty: phase = .error("No speech was detected.", settings: false)
            }
        } catch {
            guard token == mine else { return }
            fail(error)
        }
    }

    func cancel() {
        token += 1
        _ = recorder?.stop()
        transcriber?.cancel()
        reset()
        phase = .idle
    }

    func dismissError() {
        if case .error = phase { phase = .idle }
    }

    private func reset() {
        recorder = nil
        started = nil
        captured = nil
        levels = Array(repeating: 0, count: levels.count)
    }

    private func fail(_ error: Error) {
        #if DEBUG
        print("VoiceInput: failed: \(error)")
        #endif
        _ = recorder?.stop()
        reset()
        phase = .error(error.localizedDescription, settings: false)
    }

    static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    static var settingsURL: URL? {
        #if os(iOS)
        URL(string: UIApplication.openSettingsURLString)
        #else
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        #endif
    }
}

/// `voiceEngine`: which transcriber the mic uses.
enum VoiceEngine: String, CaseIterable {
    case auto, host, apple

    var title: String {
        switch self {
        case .auto: "Host when it has speech, else Apple"
        case .host: "Always the host"
        case .apple: "Always Apple on-device"
        }
    }
}

// MARK: View

/// The composer's mic (the seam in SessionView is one line). Idle: a mic
/// button. Recording: cancel, the waveform and timer with where the audio
/// goes, and confirm. Transcribing: progress. The text lands in the draft
/// at the caret recording started from; nothing is sent.
struct VoiceButton: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.openURL) private var openURL
    let agent: Agent
    @Binding var draft: String
    @Binding var selection: TextSelection?
    @State private var voice = VoiceInput()
    @AppStorage("voiceEngine") private var engine = VoiceEngine.auto

    var body: some View {
        HStack(spacing: 8) {
            switch voice.phase {
            case .idle:
                mic
            case .error(let why, let settings):
                Button(settings ? "Open Settings" : "Retry", systemImage: settings ? "mic.slash" : "exclamationmark.triangle") {
                    if settings, let url = VoiceInput.settingsURL { openURL(url) } else { voice.dismissError(); begin() }
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(.orange)
                .help(why)
                .accessibilityHint(why)
                .contextMenu { Button("Dismiss") { voice.dismissError() } }
                Text(why)
                    .font(.io(.caption2)).foregroundStyle(.orange)
                    .lineLimit(3)
                    .frame(maxWidth: 150, alignment: .leading)
                    .onTapGesture { voice.dismissError() }
            default:
                Button("Cancel", systemImage: "xmark.circle.fill") { voice.cancel() }
                    .labelStyle(.iconOnly).font(.system(size: 22)).foregroundStyle(Theme.Palette.muted)
                    .frame(width: 32, height: ComposerSize.control).contentShape(.rect).buttonStyle(.plain)
                status
                Button("Insert transcript", systemImage: "checkmark.circle.fill") { confirm() }
                    .labelStyle(.iconOnly).font(.system(size: 26)).foregroundStyle(Theme.Palette.primary)
                    .frame(width: 36, height: ComposerSize.control).contentShape(.rect).buttonStyle(.plain)
                    .disabled(voice.phase != .recording)
            }
        }
        .onDisappear { voice.cancel() }
        #if DEBUG
        .task {
            // Scripted check: record once the view is up, and confirm after
            // the given seconds when TMUX2_TEST_MIC is a number.
            guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_MIC"] else { return }
            try? await Task.sleep(for: .seconds(1.5))
            begin()
            if let seconds = Double(spec) {
                for _ in 0..<300 where voice.phase != .recording { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(seconds))
                confirm()
            }
        }
        #endif
    }

    private var mic: some View {
        // T3: a plain 20 pt mic in a 44 pt hit area.
        Button("Dictate", systemImage: "mic") { begin() }
            .labelStyle(.iconOnly)
            .font(.system(size: Theme.pick(20, mac: 13)))
            .foregroundStyle(Theme.Palette.muted)
            .frame(width: Theme.pick(36, mac: 24), height: ComposerSize.control)
            .contentShape(.rect)
            .buttonStyle(.plain)
            .contextMenu {
                Picker("Transcribe with", selection: $engine) {
                    ForEach(VoiceEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                switch voice.phase {
                case .recording:
                    Waveform(levels: voice.levels).frame(width: 40, height: 20)
                    if let started = voice.started {
                        TimelineView(.periodic(from: started, by: 1)) { context in
                            Text(Self.clock(context.date.timeIntervalSince(started)))
                                .font(.code(.caption)).tabularDigits()
                        }
                    }
                case .preparing(let done):
                    progress(done)
                    Text(done == nil ? "Preparing" : "Model \(Int((done ?? 0) * 100))%").font(.io(.caption)).lineLimit(1)
                case .transcribing(let done):
                    progress(done)
                    Text("Transcribing").font(.io(.caption)).lineLimit(1)
                default:
                    EmptyView()
                }
            }
            Text(caption).font(.io(.caption2)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(minWidth: 96, maxWidth: 170, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var caption: String {
        let label = voice.transcriber?.label ?? ""
        let partial = voice.transcriber?.partial ?? ""
        return partial.isEmpty ? label : "\(label): \(partial)"
    }

    @ViewBuilder private func progress(_ done: Double?) -> some View {
        if let done { ProgressView(value: done).frame(width: 40) } else { ProgressView().controlSize(.small) }
    }

    /// The host's model when the agent's daemon has one (or when forced);
    /// Apple's otherwise, and when the link is down.
    private func transcriber() -> any Transcriber {
        let daemon = fleet.source(for: agent) as? RemoteDaemon ?? fleet.remotes.first
        let hostSpeech = daemon.map { $0.state == .online && $0.speechAvailable } ?? false
        if engine == .host || (engine == .auto && hostSpeech), let daemon {
            return HostTranscriber(host: daemon.name, streaming: daemon.speechStreaming) { [weak daemon] in daemon?.liveClient() }
        }
        return AppleTranscriber()
    }

    private var snapshot: VoiceDraft {
        let count = draft.count
        var start = count, end = count
        if let selection, case .selection(let range) = selection.indices,
           range.upperBound <= draft.endIndex, range.lowerBound >= draft.startIndex {
            start = draft.distance(from: draft.startIndex, to: range.lowerBound)
            end = draft.distance(from: draft.startIndex, to: range.upperBound)
        }
        return VoiceDraft(owner: agent.key, text: draft, start: start, end: end)
    }

    private func begin() {
        let draft = snapshot
        let transcriber = transcriber()
        Task { await voice.start(transcriber, draft: draft) }
    }

    private func confirm() {
        #if DEBUG
        print("VoiceInput: confirm in phase \(voice.phase)")
        #endif
        Task {
            await voice.finish(commit: { text, caret in
                draft = text
                selection = TextSelection(insertionPoint: text.index(text.startIndex, offsetBy: min(caret, text.count)))
            }, current: { snapshot })
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct Waveform: View {
    let levels: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Color.red.opacity(0.85))
                    .frame(width: 2, height: max(2, CGFloat(level) * 20))
            }
        }
        .animation(.linear(duration: 0.08), value: levels)
    }
}
