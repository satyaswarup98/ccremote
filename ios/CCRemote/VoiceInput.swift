import SwiftUI
import Speech
import AVFoundation
import Observation

/// Voice typing. iOS doesn't let an app press the keyboard's own dictation key, so this uses Apple's speech
/// recognition (the engine behind dictation, on the iPhone itself when the language supports it) and shows
/// its own live recording UI: your words appear in the message box as you speak.
@MainActor
@Observable
final class VoiceInput {
    enum State { case idle, starting, listening, finishing }

    private(set) var state: State = .idle
    /// What has been recognised so far in this recording.
    private(set) var transcript = ""
    /// Recent loudness values (0…1), newest last, for the waveform.
    private(set) var levels: [CGFloat] = Array(repeating: 0, count: 60)
    private(set) var seconds = 0
    /// Set when starting failed; the caller shows it and clears it.
    var error: String?
    /// The message text from before recording; the transcript is added after it.
    var base = ""

    var isListening: Bool { state == .listening }
    /// Recording or just finishing: the transcript may still change.
    var isActive: Bool { state == .listening || state == .finishing }

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var ticker: Task<Void, Never>?
    private var finishTimer: Task<Void, Never>?

    func merged(with text: String) -> String {
        guard !base.isEmpty else { return text }
        guard !text.isEmpty else { return base }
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
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                request.append(buffer)
                let level = Self.level(of: buffer)
                Task { @MainActor in self?.push(level) }
            }
            engine.prepare()
            try engine.start()

            self.engine = engine
            self.request = request
            transcript = ""
            seconds = 0
            levels = Array(repeating: 0, count: levels.count)
            task = recognizer.recognitionTask(with: request) { [weak self] result, err in
                let text = result?.bestTranscription.formattedString
                let final = result?.isFinal ?? false
                let failed = err != nil
                Task { @MainActor in self?.heard(text, final: final, failed: failed) }
            }
            state = .listening
            ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled, self.state == .listening else { return }
                    self.seconds += 1
                    if self.seconds >= 300 { self.finish() }   // five minutes at most
                }
            }
        } catch {
            teardown()
            self.error = "Couldn't start the microphone: \(error.localizedDescription)"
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
            if !Task.isCancelled { self?.teardown() }
        }
    }

    /// Stop right now; nothing more is written. (Cancel, send, leaving the chat.)
    func abort() { teardown() }

    private func teardown() {
        ticker?.cancel(); ticker = nil
        finishTimer?.cancel(); finishTimer = nil
        if let engine, engine.isRunning { engine.stop() }
        engine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        engine = nil; request = nil; task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        levels = Array(repeating: 0, count: levels.count)
    }

    // MARK: Results

    private func heard(_ text: String?, final: Bool, failed: Bool) {
        guard isActive else { return }
        if let text, !text.isEmpty { transcript = text }
        if final || failed {
            // The recogniser ended (silence, time limit or an error): keep the words, stop recording.
            if state == .listening { state = .finishing }
            teardown()
        }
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
        return CGFloat(max(0, min(1, (db + 50) / 45)))   // -50 dB (quiet room) … -5 dB (loud)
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

/// Replaces the text box while recording: the words so far, then cancel · pulsing dot · timer · waveform · done.
struct ListeningPanel: View {
    let voice: VoiceInput
    let text: String
    let cancel: () -> Void
    let done: () -> Void
    @State private var ripple = false

    private var clock: String { String(format: "%d:%02d", voice.seconds / 60, voice.seconds % 60) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text.isEmpty ? "Listening…" : text)
                .font(.subheadline)
                .foregroundStyle(text.isEmpty ? Theme.secondary : Theme.text)
                .lineLimit(5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentTransition(.opacity)
                .animation(.snappy, value: text)

            HStack(spacing: 12) {
                Button(action: cancel) {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .foregroundStyle(Theme.red)
                        .glassEffect(.clear.interactive(), in: Circle())
                }
                .accessibilityLabel("Cancel recording")

                HStack(spacing: 8) {
                    Circle().fill(Theme.red).frame(width: 8, height: 8).modifier(Pulse(active: true))
                    Text(clock).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.secondary)
                    WaveformView(levels: voice.levels).frame(height: 30)
                }

                Button(action: done) {
                    ZStack {
                        Circle().stroke(Theme.accent.opacity(0.55), lineWidth: 2)
                            .frame(width: 40, height: 40)
                            .scaleEffect(ripple ? 1.7 : 1).opacity(ripple ? 0 : 0.9)
                            .animation(.easeOut(duration: 1.3).repeatForever(autoreverses: false), value: ripple)
                            .allowsHitTesting(false)
                        Image(systemName: "checkmark")
                            .font(.system(size: 16, weight: .bold))
                            .frame(width: 40, height: 40)
                            .foregroundStyle(.white)
                            .glassEffect(.clear.tint(Theme.accent.opacity(0.9)).interactive(), in: Circle())
                    }
                }
                .accessibilityLabel("Finish recording")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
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
                        .fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.55)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 3, height: max(4, level * geo.size.height))
                        .opacity(0.45 + 0.55 * Double(i) / Double(max(1, shown.count - 1)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
            .animation(.linear(duration: 0.09), value: levels)
        }
    }
}

// MARK: Attach menu

/// The pop-up over the + button: round coloured buttons that spring in one after another.
struct AttachPopup: View {
    let cameraAvailable: Bool
    let photosFull: Bool
    let filesFull: Bool
    let photos: () -> Void
    let camera: () -> Void
    let files: () -> Void
    @State private var shown = false

    var body: some View {
        HStack(spacing: 22) {
            item(0, "Photos", "photo.on.rectangle.angled", Theme.blue, disabled: photosFull, photos)
            if cameraAvailable { item(1, "Camera", "camera.fill", Color(hex: 0xC2547A), disabled: photosFull, camera) }
            item(2, "Files", "doc.fill", Theme.amber, disabled: filesFull, files)
        }
        .padding(.horizontal, 26).padding(.vertical, 18)
        .glassPanel(cornerRadius: 32)
        .onAppear { shown = true }
    }

    private func item(_ index: Int, _ title: String, _ icon: String, _ color: Color, disabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 23, weight: .semibold))
                    .frame(width: 60, height: 60)
                    .foregroundStyle(.white)
                    .glassEffect(.clear.tint(color.opacity(0.85)).interactive(), in: Circle())
                Text(title).font(.caption.weight(.medium)).foregroundStyle(Theme.text)
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .scaleEffect(shown ? 1 : 0.2, anchor: .bottom)
        .opacity(shown ? 1 : 0)
        .offset(y: shown ? 0 : 26)
        .animation(.spring(response: 0.42, dampingFraction: 0.6).delay(Double(index) * 0.06), value: shown)
    }
}
