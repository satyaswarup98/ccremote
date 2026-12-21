import SwiftUI
import Speech
import AVFoundation
import Observation

/// Builds the whole dictated text out of the recogniser's results.
///
/// The speech engine's transcript is not always cumulative: after a pause (or when its time limit ends a
/// part) it can start over with only the new words. Keeping only its latest transcript loses everything
/// said before the pause, so earlier parts are committed here and the new ones added after them.
struct TranscriptAccumulator {
    private(set) var committed = ""
    private(set) var current = ""
    private var currentStart: TimeInterval?

    var text: String { Self.join(committed, current) }

    /// `start` is when the first recognised word begins, in seconds from the start of that recognition.
    mutating func update(_ new: String, start: TimeInterval?) {
        guard !new.isEmpty else { return }
        if !current.isEmpty, startsNewPart(new, start: start) { commit() }
        current = new
        if currentStart == nil { currentStart = start }
    }

    /// The running part is finished: keep it, and the next words start a new part.
    mutating func commit() {
        committed = Self.join(committed, current)
        current = ""
        currentStart = nil
    }

    private func startsNewPart(_ new: String, start: TimeInterval?) -> Bool {
        // The first word now begins well after where it used to: the earlier words are gone from the transcript.
        if let start, let first = currentStart, start > first + 1.5 { return true }
        // Otherwise: a much shorter text that doesn't begin like the old one.
        let common = zip(current.lowercased(), new.lowercased()).prefix { $0 == $1 }.count
        return common < 3 && new.count < current.count / 2
    }

    static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a.last?.isWhitespace == true ? a + b : a + " " + b
    }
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
    private var ticker: Task<Void, Never>?
    private var finishTimer: Task<Void, Never>?

    func merged(with text: String) -> String { TranscriptAccumulator.join(base, text) }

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
            let start = result?.bestTranscription.segments.first?.timestamp
            let final = result?.isFinal ?? false
            let failed = err != nil
            Task { @MainActor in self?.heard(text, start: start, final: final, failed: failed, part: mine) }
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
    }

    // MARK: Results

    private func heard(_ text: String?, start: TimeInterval?, final: Bool, failed: Bool, part: Int) {
        guard isActive, part == generation else { return }
        if let text { acc.update(text, start: start) }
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

    private func push(_ level: CGFloat) {
        guard state == .listening else { return }
        levels.removeFirst()
        levels.append(level)
    }

    // MARK: Helpers

    nonisolated private static func level(of buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += channel[i] * channel[i] }
        let db = 20 * log10(max(sqrt(sum / Float(n)), 0.00001))
        return CGFloat(max(0, min(1, (db + 50) / 40)))   // -50 dB (quiet room) … -10 dB (loud)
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
    @State private var ripple = false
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
                    WaveformView(levels: voice.levels).frame(height: 24)
                }
                .frame(maxWidth: .infinity)

                Button(action: done) {
                    ZStack {
                        Circle().stroke(Theme.red.opacity(0.6), lineWidth: 2)
                            .frame(width: BarMetrics.button, height: BarMetrics.button)
                            .scaleEffect(ripple ? 1.55 : 1).opacity(ripple ? 0 : 0.9)
                            .animation(.easeOut(duration: 1.3).repeatForever(autoreverses: false), value: ripple)
                            .allowsHitTesting(false)
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: BarMetrics.button, height: BarMetrics.button)
                            .foregroundStyle(.white)
                            .background(Circle().fill(Theme.red))
                    }
                }
                .accessibilityLabel("Stop recording")
            }
            .padding(BarMetrics.inset)
        }
        .onAppear { ripple = true }
    }
}

/// Bars that scroll sideways as you speak, taller when louder.
struct WaveformView: View {
    let levels: [CGFloat]

    var body: some View {
        GeometryReader { geo in
            let count = max(1, Int(geo.size.width / 5))
            let shown = Array(levels.suffix(count))
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(shown.enumerated()), id: \.offset) { i, level in
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: 3, height: max(3, level * geo.size.height))
                        .opacity(0.35 + 0.65 * Double(i) / Double(max(1, shown.count - 1)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
            .animation(.linear(duration: 0.09), value: levels)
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
