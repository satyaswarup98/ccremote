import SwiftUI
import Speech
import AVFoundation
import Observation

/// Builds the whole dictated text out of the recogniser's results.
///
/// Each result is the recogniser's current "window" of what it heard, not the whole recording: the window
/// grows word by word, the last words get rewritten, the front of it drops off as time passes, and after a
/// long pause it can start again from nothing. Each new window is therefore compared with the previous one
/// to see which of these happened, and the text is built from the words that have dropped off plus the
/// current window. (Appending every window, or keeping only the latest one, repeats or loses sentences.)
struct TranscriptAccumulator {
    private(set) var base: [String] = []     // words that have dropped out of the window: final
    private(set) var window: [String] = []   // the recogniser's current window

    var text: String { (base + window).joined(separator: " ") }

    mutating func update(_ new: String) {
        let words = new.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return }
        guard !window.isEmpty else { window = words; return }
        let old = window
        if Self.isRevision(old, words) { window = words; return }                       // same window, grown or reworded
        if let cut = Self.slideCut(old, words) { base += old[..<cut]; window = words; return }   // front dropped off
        if words.count >= old.count { window = words; return }                          // grew with nothing in common: a rewrite
        base += old; window = words                                                       // started over after a pause
    }

    /// The running window is finished (the recogniser ended a part): keep it.
    mutating func commit() { base += window; window = [] }

    // MARK: Comparing windows

    private static func key(_ w: String) -> String {
        w.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// 2 = same word, 1 = one is the start of the other ("eva" / "evaluation"), -1 = different.
    private static func score(_ a: String, _ b: String) -> Int {
        if a == b { return 2 }
        if min(a.count, b.count) >= 3, a.hasPrefix(b) || b.hasPrefix(a) { return 1 }
        return -1
    }

    /// New window starts like the old one (same words from the front, a few reworded): it is the same window.
    static func isRevision(_ old: [String], _ new: [String]) -> Bool {
        guard new.count + 3 >= old.count else { return false }      // a big drop in length is a restart, not a rewording
        let a = old.prefix(150).map(key), b = new.prefix(150).map(key)
        // It must begin where the old one did. If the front has dropped off instead, that is a slide (below);
        // treating it as a rewording would lose the words that dropped off.
        // Common words match by chance, so the first two words must both agree (when there are two).
        guard score(a[0], b[0]) > 0, a.count < 2 || b.count < 2 || score(a[1], b[1]) > 0 else { return false }
        let n = a.count, m = b.count
        var f = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        var hit = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)   // matches on the best path
        for i in 0...n { f[i][0] = -i }
        for j in 0...m { f[0][j] = -j }
        for i in 1...max(n, 1) where n > 0 {
            for j in 1...max(m, 1) where m > 0 {
                let s = score(a[i - 1], b[j - 1])
                let diag = f[i - 1][j - 1] + s, up = f[i - 1][j] - 1, left = f[i][j - 1] - 1
                if diag >= up && diag >= left { f[i][j] = diag; hit[i][j] = hit[i - 1][j - 1] + (s > 0 ? 1 : 0) }
                else if up >= left { f[i][j] = up; hit[i][j] = hit[i - 1][j] }
                else { f[i][j] = left; hit[i][j] = hit[i][j - 1] }
            }
        }
        // One of the two texts is used up; the other may continue (it grew, or shrank a little).
        var best = (score: Int.min, hits: 0)
        for j in 0...m where f[n][j] > best.score { best = (f[n][j], hit[n][j]) }
        for i in 0...n where f[i][m] > best.score { best = (f[i][m], hit[i][m]) }
        return best.hits >= 1 && best.hits * 2 >= min(n, m)
    }

    /// New window begins where the old one ends (the front of the old one dropped off). Returns how many
    /// words of the old window are gone from the new one.
    static func slideCut(_ old: [String], _ new: [String]) -> Int? {
        let a = old.suffix(700).map(key), b = new.prefix(700).map(key)
        let skipped = old.count - a.count
        let n = a.count, m = b.count
        guard n > 0, m > 0 else { return nil }
        // Overlap alignment: some tail of the old window against the start of the new one.
        var f = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for j in 1...m { f[0][j] = -j }                       // the new window must start the overlap
        for i in 1...n {                                       // …but the old one may start anywhere
            for j in 1...m {
                f[i][j] = max(f[i - 1][j - 1] + score(a[i - 1], b[j - 1]), f[i - 1][j] - 1, f[i][j - 1] - 1)
            }
        }
        var j = 1
        for k in 1...m where f[n][k] > f[n][j] { j = k }
        // Walk back to see where the overlap starts and how much of it really matched.
        var i = n, hits = 0, cols = 0
        while i > 0 && j > 0 {
            let s = score(a[i - 1], b[j - 1])
            if f[i][j] == f[i - 1][j - 1] + s { if s > 0 { hits += 1 }; i -= 1; j -= 1 }
            else if f[i][j] == f[i - 1][j] - 1 { i -= 1 }
            else { j -= 1 }
            cols += 1
        }
        let overlapOld = n - i
        guard hits >= 3 || (hits == 2 && cols <= 3), hits * 2 >= overlapOld else { return nil }
        return skipped + i
    }
}

/// Turns the microphone's raw loudness into bars that move clearly with your voice: a noise gate so a quiet
/// room stays flat, automatic gain so a quiet talker still fills the bar, a fast rise and a slower fall.
struct LevelMeter {
    private var pending: Double = 0
    private var lastTick: Double = -1
    private var peak: Double = 0.4
    private(set) var shown: Double = 0
    static let interval = 0.06   // a new bar about 16 times a second

    /// `raw` is 0…1 (about -55…-15 dB). Returns the new bar height (0…1) when it is time for one.
    mutating func feed(_ raw: Double, at now: Double) -> Double? {
        pending = max(pending, raw)
        if lastTick < 0 { lastTick = now }
        guard now - lastTick >= Self.interval else { return nil }
        lastTick = now
        let gated = max(0, (pending - 0.16) / 0.84)          // room noise → 0
        pending = 0
        peak = max(gated, peak * 0.985, 0.22)                  // follows your voice; never boosts silence
        let scaled = min(1, pow(gated / peak, 0.8))
        shown += (scaled - shown) * (scaled > shown ? 0.85 : 0.35)
        return shown
    }

    mutating func reset() { pending = 0; lastTick = -1; peak = 0.4; shown = 0 }
}

/// Voice typing. iOS doesn't let an app press the keyboard's own dictation key, so this uses Apple's speech
/// recognition (the engine behind dictation, on the iPhone itself when the language supports it) and shows
/// its own live recording UI: your words appear in the message box as you speak.
@MainActor
@Observable
final class VoiceInput {
    enum State { case idle, starting, listening, finishing }

    private(set) var state: State = .idle
    /// Everything recognised so far in this recording.
    private(set) var transcript = ""
    /// Recent loudness values (0…1), newest last, for the waveform.
    private(set) var levels: [CGFloat] = Array(repeating: 0, count: 60)
    private(set) var seconds = 0
    /// How loud you are right now (0…1), smoothed. Drives the pulse around the stop button.
    private(set) var level: CGFloat = 0
    /// Set when starting failed; the caller shows it and clears it.
    var error: String?
    /// The message text from before recording; the transcript is added after it.
    var base = ""
    /// Called with the whole transcript each time it changes while recording (and once more when it ends).
    @ObservationIgnored var onText: ((String) -> Void)?

    var isListening: Bool { state == .listening }
    /// Recording or just finishing: the transcript may still change.
    var isActive: Bool { state == .listening || state == .finishing }

    // Lets the audio thread hand buffers to whichever recognition request is current.
    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
        func append(_ b: AVAudioPCMBuffer) { lock.lock(); let r = request; lock.unlock(); r?.append(b) }
    }

    private var engine: AVAudioEngine?
    private let box = RequestBox()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var partStarted = Date()
    private var quickFailures = 0
    private var acc = TranscriptAccumulator()
    private var meter = LevelMeter()
    private var ticker: Task<Void, Never>?
    private var finishTimer: Task<Void, Never>?

    /// The message as it should read: what was there before recording, then what was dictated.
    func merged(with text: String) -> String {
        if base.isEmpty { return text }
        if text.isEmpty { return base }
        return base.last?.isWhitespace == true ? base + text : base + " " + text
    }

    // MARK: Start

    func start() async {
        guard state == .idle else { return }
        state = .starting
        let allowed = await Self.askPermissions()
        guard allowed.ok else { state = .idle; error = allowed.message; return }
        guard let recognizer = Self.makeRecognizer(), recognizer.isAvailable else {
            state = .idle
            error = "Voice typing isn't available right now. Try again in a moment."
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            let box = self.box
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                box.append(buffer)
                let level = Self.level(of: buffer)
                Task { @MainActor in self?.push(level) }
            }
            engine.prepare()
            try engine.start()

            self.engine = engine
            self.recognizer = recognizer
            acc = TranscriptAccumulator()
            transcript = ""
            seconds = 0
            quickFailures = 0
            levels = Array(repeating: 0, count: levels.count)
            level = 0
            meter.reset()
            beginPart()
            state = .listening
            ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled, self.state == .listening else { return }
                    self.seconds += 1
                    if self.seconds >= 600 { self.finish() }   // ten minutes at most
                }
            }
        } catch {
            teardown(keep: false)
            self.error = "Couldn't start the microphone: \(error.localizedDescription)"
        }
    }

    /// One recognition request. The engine keeps running; when a request ends (a pause, or its time limit)
    /// the next one starts straight away, and what was heard so far is kept.
    private func beginPart() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        generation += 1
        let mine = generation
        partStarted = Date()
        self.request = request
        box.set(request)
        task = recognizer.recognitionTask(with: request) { [weak self] result, err in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            let failed = err != nil
            Task { @MainActor in self?.heard(text, final: final, failed: failed, part: mine) }
        }
    }

    // MARK: Stop

    /// Stop listening and keep what was heard. The last words may still arrive for a moment.
    func finish() {
        guard state == .listening else { return }
        state = .finishing
        ticker?.cancel()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        finishTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { self?.teardown(keep: true) }
        }
    }

    /// Stop right now and write nothing more. (Cancel, send, leaving the chat.)
    func abort() { teardown(keep: false) }

    private func teardown(keep: Bool) {
        if keep, isActive {
            acc.commit()
            publish()
        }
        ticker?.cancel(); ticker = nil
        finishTimer?.cancel(); finishTimer = nil
        generation += 1   // results still on their way are ignored
        if let engine, engine.isRunning { engine.stop() }
        engine?.inputNode.removeTap(onBus: 0)
        box.set(nil)
        request?.endAudio()
        task?.cancel()
        engine = nil; request = nil; task = nil; recognizer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        levels = Array(repeating: 0, count: levels.count)
        level = 0
    }

    // MARK: Results

    private func heard(_ text: String?, final: Bool, failed: Bool, part: Int) {
        guard isActive, part == generation else { return }
        if let text { acc.update(text) }
        publish()
        guard final || failed else { return }
        // This part is over (a pause, the time limit, or an error). Keep its words.
        acc.commit()
        publish()
        guard state == .listening else { teardown(keep: true); return }
        // Still recording: carry on with a new part, unless it keeps failing at once.
        quickFailures = Date().timeIntervalSince(partStarted) < 1.5 && failed ? quickFailures + 1 : 0
        if quickFailures >= 3 {
            error = "Voice typing stopped. Try again."
            teardown(keep: true)
            return
        }
        beginPart()
    }

    private func publish() {
        transcript = acc.text
        onText?(transcript)
    }

    private func push(_ raw: CGFloat) {
        guard state == .listening else { return }
        guard let bar = meter.feed(Double(raw), at: Date().timeIntervalSinceReferenceDate) else { return }
        levels.removeFirst()
        levels.append(CGFloat(bar))
        level = CGFloat(bar)
    }

    // MARK: Helpers

    nonisolated private static func level(of buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += channel[i] * channel[i] }
        let db = 20 * log10(max(sqrt(sum / Float(n)), 0.00001))
        return CGFloat(max(0, min(1, (db + 55) / 40)))   // -55 dB (quiet room) … -15 dB (loud)
    }

    private static func makeRecognizer() -> SFSpeechRecognizer? {
        for locale in [Locale.current, Locale(identifier: "en-IN"), Locale(identifier: "en-US")] {
            if let r = SFSpeechRecognizer(locale: locale), r.isAvailable { return r }
        }
        return nil
    }

    private static func askPermissions() async -> (ok: Bool, message: String?) {
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else {
            return (false, "Turn on Speech Recognition for CC Remote in Settings → CC Remote to use voice typing.")
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            return (false, "Turn on the Microphone for CC Remote in Settings → CC Remote to use voice typing.")
        }
        return (true, nil)
    }
}

// MARK: Recording UI

/// Sizes shared by the idle bar and the recording panel, so every control lines up.
enum BarMetrics {
    static let button: CGFloat = 38      // + / mic / stop / bin
    static let inset: CGFloat = 6        // space between the box edge and its buttons
    static let height: CGFloat = 50      // one-line box (38 + 2 × 6); the send button matches it
    static let radius: CGFloat = 25
}

/// Replaces the text box while recording. Same corners and button positions as the idle bar: the bin
/// where the + was, the stop button where the mic was, and the words so far (at least three lines) above.
struct ListeningPanel: View {
    let voice: VoiceInput
    let text: String
    let cancel: () -> Void
    let done: () -> Void
    @State private var textHeight: CGFloat = 0

    private var clock: String { String(format: "%d:%02d", voice.seconds / 60, voice.seconds % 60) }

    var body: some View {
        VStack(spacing: 0) {
            // The latest words stay in view; scroll up to read the start.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text.isEmpty ? "Listening…" : text)
                            .font(.body)
                            .foregroundStyle(text.isEmpty ? Theme.secondary : Theme.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(textHeight + 18, 78), 168))
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08)],
                                     startPoint: .top, endPoint: .bottom))
                .onChange(of: text) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
            }

            HStack(spacing: 8) {
                Button(action: cancel) {
                    Image(systemName: "trash")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: BarMetrics.button, height: BarMetrics.button)
                        .foregroundStyle(Theme.text.opacity(0.7))
                        .contentShape(Circle())
                }
                .accessibilityLabel("Discard recording")

                HStack(spacing: 8) {
                    Circle().fill(Theme.red).frame(width: 8, height: 8).modifier(Pulse(active: true))
                    Text(clock).font(.footnote.monospacedDigit()).foregroundStyle(Theme.secondary)
                    WaveformView(levels: voice.levels).frame(height: 34)
                }
                .frame(maxWidth: .infinity)

                Button(action: done) {
                    ZStack {
                        // Glow and ring grow with your voice.
                        Circle().fill(Theme.red.opacity(0.16 + 0.2 * voice.level))
                            .frame(width: BarMetrics.button, height: BarMetrics.button)
                            .scaleEffect(1 + voice.level * 0.9)
                            .allowsHitTesting(false)
                        Circle().stroke(Theme.red.opacity(0.3 + 0.5 * voice.level), lineWidth: 2)
                            .frame(width: BarMetrics.button, height: BarMetrics.button)
                            .scaleEffect(1.12 + voice.level * 0.7)
                            .allowsHitTesting(false)
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: BarMetrics.button, height: BarMetrics.button)
                            .foregroundStyle(.white)
                            .background(Circle().fill(Theme.red))
                    }
                }
                .accessibilityLabel("Stop recording")
                .animation(.easeOut(duration: 0.12), value: voice.level)
            }
            .padding(BarMetrics.inset)
        }
    }
}

/// Rounded bars, mirrored about the middle, that scroll sideways as you speak and swell with your voice.
struct WaveformView: View {
    let levels: [CGFloat]

    var body: some View {
        GeometryReader { geo in
            let count = max(1, Int(geo.size.width / 6))
            let shown = Array(levels.suffix(count))
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(shown.enumerated()), id: \.offset) { i, level in
                    let recency = Double(i) / Double(max(1, shown.count - 1))
                    Capsule()
                        .fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 3.5, height: max(4, level * geo.size.height))
                        .opacity(0.3 + 0.7 * recency)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
            .animation(.easeOut(duration: 0.1), value: levels)
        }
    }
}

// MARK: Attach menu

/// Shown in a real popover over the + button (so it is always placed on screen and never clipped).
/// The round buttons spring in one after another.
struct AttachPopup: View {
    let cameraAvailable: Bool
    let photosFull: Bool
    let filesFull: Bool
    let photos: () -> Void
    let camera: () -> Void
    let files: () -> Void
    @State private var shown = false

    var body: some View {
        HStack(spacing: 20) {
            item(0, "Photos", "photo.on.rectangle.angled", Theme.blue, disabled: photosFull, photos)
            if cameraAvailable { item(1, "Camera", "camera.fill", Color(hex: 0xC2547A), disabled: photosFull, camera) }
            item(2, "Files", "doc.fill", Theme.amber, disabled: filesFull, files)
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .fixedSize()
        .presentationCompactAdaptation(.popover)
        .onAppear { shown = true }
    }

    private func item(_ index: Int, _ title: String, _ icon: String, _ color: Color, disabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 58, height: 58)
                    .foregroundStyle(.white)
                    .background(Circle().fill(color.gradient))
                Text(title).font(.caption.weight(.medium)).foregroundStyle(Theme.text)
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .scaleEffect(shown ? 1 : 0.2, anchor: .bottom)
        .opacity(shown ? 1 : 0)
        .offset(y: shown ? 0 : 22)
        .animation(.spring(response: 0.42, dampingFraction: 0.6).delay(0.05 + Double(index) * 0.06), value: shown)
    }
}
