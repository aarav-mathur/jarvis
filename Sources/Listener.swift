import AVFoundation
import Speech

/// Continuous on-device speech recognition.
/// - wake mode: listens for "jarvis"; words spoken after it start the command.
/// - command mode: a fresh recognition task captures the command until ~2s of silence.
///   If the recognizer finalizes a segment mid-command (common after a pause), the text is
///   kept and listening continues in a new segment.
final class Listener {
    enum Mode { case off, wake, command, interrupt, paused }
    /// Voice controls that work any time: "Be quiet, Jarvis" / "Stop, Jarvis".
    enum Control { case quiet, stop }

    private(set) var mode: Mode = .off
    var wakeEnabled = true

    var onWake: (() -> Void)?
    var onCommand: ((String) -> Void)?
    var onCommandAbandoned: (() -> Void)?
    var onStatus: ((String) -> Void)?
    var onControl: ((Control) -> Void)?
    var onLevel: ((Double) -> Void)?
    var onPartial: ((String) -> Void)?
    /// You spoke while JARVIS was talking: cut in. Argument = what's been heard of you so far.
    var onBargeIn: ((String) -> Void)?

    /// What JARVIS is saying right now, so its own voice isn't taken for yours.
    var spokenText: () -> String = { "" }
    /// Seconds of silence that end a spoken command (shorter for ones that can run instantly).
    var silenceTimeout: (String) -> TimeInterval = { _ in 1.1 }

    /// Listening while JARVIS works: no wake word, never gives up for silence.
    private(set) var openMic = false
    var midSentence: Bool { mode == .command && !commandText.isEmpty }

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var engine = AVAudioEngine()     // replaced on every restart
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?
    private var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return _request }
        set { lock.lock(); _request = newValue; lock.unlock() }
    }

    private var committed = ""     // text from earlier finalized segments of this command
    private var commandText = ""   // committed + current segment
    private var silenceTimer: Timer?
    private var noSpeechTimer: Timer?
    private var recycleTimer: Timer?

    private static let wakeWords = ["jarvis", "jarvus", "jervis", "javis", "jarvas", "jarvi's"]

    var isRunning: Bool { engineWanted }

    // MARK: - Setup

    func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    self.onStatus?("Speech recognition not authorized — enable it in System Settings › Privacy › Speech Recognition.")
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    DispatchQueue.main.async {
                        guard ok else { self.onStatus?("Microphone access denied — enable it in System Settings › Privacy › Microphone."); return }
                        self.startEngine()
                    }
                }
            }
        }
    }

    private func startEngine() {
        guard let recognizer, recognizer.isAvailable else {
            onStatus?("Speech recognizer unavailable."); return
        }
        if !recognizer.supportsOnDeviceRecognition {
            onStatus?("On-device speech isn't downloaded; using Apple's servers. (System Settings › Keyboard › Dictation)")
        }
        engineWanted = true
        _ = installTapAndStart()           // if the mic isn't ready, the watchdog keeps trying
        startWatchdog()
        // `queue: nil` matters: the engine posts this from its own queue. Asking for the main queue makes that
        // queue wait for main, while main may be waiting for it (releasing an engine): the app froze that way.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil,
                                               queue: nil) { [weak self] note in
            guard let changed = (note.object as AnyObject?).map(ObjectIdentifier.init) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard let self, changed == ObjectIdentifier(self.engine) else { return }
                // Mic/headphones changed: the engine stops itself. Bring it back.
                self.onStatus?("audio configuration changed — restarting mic")
                self.restartEngine()
            }
        }
        if wakeEnabled { enterWake() } else { mode = .paused }
    }

    // MARK: - Self-healing

    private var engineWanted = false
    private var watchdog: Timer?
    private var _lastBuffer = Date()
    private var lastBuffer: Date {
        get { lock.lock(); defer { lock.unlock() }; return _lastBuffer }
        set { lock.lock(); _lastBuffer = newValue; lock.unlock() }
    }
    private(set) var restarts = 0
    private var stalls: [Date] = []
    /// Echo cancellation can leave the mic delivering nothing; after repeated stalls we go without it for a while.
    private var plainMicUntil = Date.distantPast

    /// Seconds since the mic last delivered audio.
    var micSilentFor: TimeInterval { Date().timeIntervalSince(lastBuffer) }

    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.engineWanted else { return }
            if !self.engine.isRunning || self.micSilentFor > 4 {
                self.onStatus?("mic stalled (running=\(self.engine.isRunning), silent \(Int(self.micSilentFor))s) — restarting")
                // Only "running but deaf" counts; an engine stopped by a device change is normal.
                if self.engine.isRunning { self.stalls = self.stalls.filter { Date().timeIntervalSince($0) < 60 } + [Date()] }
                if self.stalls.count >= 2, Date() > self.plainMicUntil {
                    self.onStatus?("mic keeps stalling — turning echo cancellation off for 10 minutes")
                    self.plainMicUntil = Date().addingTimeInterval(600)
                }
                self.restartEngine()
            }
        }
    }

    /// Tear down and rebuild the audio input, then resume whatever we were listening for.
    func restartEngine() {
        guard engineWanted else { return }
        restarts += 1
        endTask()
        // A new engine each time: the old one can keep a stale idea of the mic's format.
        if let why = JVCatch({ engine.stop(); engine.inputNode.removeTap(onBus: 0) }) { onStatus?("closing mic: \(why)") }
        engine = AVAudioEngine()
        guard installTapAndStart() else { return }        // the watchdog tries again in 2s
        switch mode {
        case .wake, .off: if wakeEnabled { enterWake() }
        case .interrupt: mode = .paused; listenForControl()
        case .command: committed = commandText; startTask()
        case .paused: break
        }
    }

    @discardableResult
    private func installTapAndStart() -> Bool {
        var ok = false
        if let why = JVCatch({ ok = connectMic() }) { onStatus?("mic not ready: \(why)"); return false }
        return ok
    }

    private func connectMic() -> Bool {
        let input = engine.inputNode
        // Apple's echo cancellation, so the speakers (JARVIS's own voice) are mostly removed from the mic.
        if Date() > plainMicUntil {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch { onStatus?("echo cancellation unavailable: \(error.localizedDescription)") }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onStatus?("no usable microphone input"); return false
        }
        lastBuffer = Date()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.lastBuffer = Date()
            self.request?.append(Self.firstChannel(buffer))     // the processed voice
            if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-6))
                let level = Double(max(0, min(1, (db + 52) / 38)))
                DispatchQueue.main.async { self.onLevel?(level) }
            }
        }
        engine.prepare()
        do { try engine.start() } catch {
            onStatus?("Audio engine failed: \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            return false
        }
        return true
    }

    /// Voice processing delivers several channels; the recognizer wants one.
    private static func firstChannel(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard b.format.channelCount > 1, let source = b.floatChannelData,
              let format = AVAudioFormat(standardFormatWithSampleRate: b.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: b.frameLength),
              let out = mono.floatChannelData else { return b }
        mono.frameLength = b.frameLength
        out[0].update(from: source[0], count: Int(b.frameLength))
        return mono
    }

    // MARK: - Public control

    /// Start capturing a command right away (hotkey, mic button, follow-up).
    func beginCommand(prefix: String = "", noSpeechTimeout: TimeInterval = 8, openMic: Bool = false) {
        guard engineWanted else { return }
        clearTimers()
        self.openMic = openMic
        mode = .command
        committed = prefix
        commandText = prefix
        startTask()
        if commandText.isEmpty {
            noSpeechTimer = Timer.scheduledTimer(withTimeInterval: openMic ? 45 : noSpeechTimeout, repeats: false) { [weak self] _ in
                guard let self, self.mode == .command, self.commandText.isEmpty else { return }
                if self.openMic { self.beginCommand(openMic: true); return }   // fresh recognizer
                self.pause()
                self.onCommandAbandoned?()
            }
        } else {
            armSilenceTimer()
        }
    }

    /// Submit whatever has been heard so far (mic button tapped while listening).
    func finishNow() {
        if mode == .command {
            if commandText.isEmpty { pause(); onCommandAbandoned?() } else { finishCommand() }
        }
    }

    func cancelCommand() {
        if mode == .command { pause() }
    }

    func pause() {
        clearTimers()
        openMic = false
        mode = .paused
        endTask()
    }

    /// While JARVIS is working or talking: listen only for "be quiet" / "stop" + Jarvis.
    func listenForControl() {
        guard engineWanted, wakeEnabled else { pause(); return }
        if mode == .interrupt { return }
        clearTimers()
        mode = .interrupt
        startTask()
        recycleTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            guard let self, self.mode == .interrupt else { return }
            self.mode = .paused
            self.listenForControl()
        }
    }

    func resume() {
        guard engineWanted else { return }
        if !wakeEnabled { pause() }
        else if mode != .wake { enterWake() }     // already listening: don't cut off a "Jarvis" mid-word
    }

    // MARK: - Modes

    private func enterWake() {
        clearTimers()
        mode = .wake
        startTask()
        recycleTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            guard let self, self.mode == .wake else { return }
            self.enterWake()
        }
    }

    private func startTask() {
        endTask()
        guard let recognizer else { return }
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        req.addsPunctuation = false
        req.contextualStrings = mode != .command
            ? ["Jarvis", "Hey Jarvis", "Be quiet Jarvis", "Stop Jarvis"]
            : ["Chrome", "Google Chrome", "CardMirror", "Spotify", "Safari", "Finder", "Notes", "Calendar", "Messages"]
        req.taskHint = mode == .command ? .dictation : .search
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                if let result { self.handle(result.bestTranscription.formattedString) }
                if error != nil || (result?.isFinal ?? false) { self.segmentEnded() }
            }
        }
    }

    private func endTask() {
        generation += 1
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    private func segmentEnded() {
        switch mode {
        case .wake:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.mode == .wake else { return }
                self.enterWake()
            }
        case .interrupt:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.mode == .interrupt else { return }
                self.mode = .paused
                self.listenForControl()
            }
        case .command:
            // Keep what we have and keep listening; the silence timer decides when we're done.
            committed = commandText
            startTask()
        default: break
        }
    }

    // MARK: - Transcript handling

    private func handle(_ text: String) {
        switch mode {
        case .interrupt:
            if let c = Self.control(in: text, allowAfterWakeWord: true) {
                mode = .paused
                listenForControl()   // fresh transcript
                onControl?(c)
            } else if let after = Self.textAfterWakeWord(text) {
                onBargeIn?(Self.clean(after))
            } else if let you = Echo.interjection(heard: text, spoken: spokenText()) {
                onBargeIn?(you)
            } else if text.count > 300 {
                mode = .paused
                listenForControl()
            }
        case .wake:
            if let c = Self.control(in: text, allowAfterWakeWord: false) {
                enterWake()          // fresh transcript, don't open the panel
                onControl?(c)
                return
            }
            guard let after = Self.textAfterWakeWord(text) else {
                if text.count > 300 { enterWake() }
                return
            }
            onWake?()
            // Start a clean task for the command so nothing before the wake word leaks in.
            beginCommand(prefix: Self.clean(after))
        case .command:
            let joined = [committed, Self.clean(text)].filter { !$0.isEmpty }.joined(separator: " ")
            guard joined != commandText else { return }
            commandText = joined
            onPartial?(joined)
            if !joined.isEmpty {
                noSpeechTimer?.invalidate()
                armSilenceTimer()
            }
        default: break
        }
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceTimeout(commandText), repeats: false) { [weak self] _ in
            self?.finishCommand()
        }
    }

    private func finishCommand() {
        guard mode == .command, !commandText.isEmpty else { return }
        let cmd = commandText
        pause()
        onCommand?(cmd)
    }

    private func clearTimers() {
        silenceTimer?.invalidate(); silenceTimer = nil
        noSpeechTimer?.invalidate(); noSpeechTimer = nil
        recycleTimer?.invalidate(); recycleTimer = nil
    }

    private static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static let quietPhrases = ["be quiet", "quiet", "shut up", "hush", "shush", "silence", "stop talking",
                                       "that's enough", "thats enough", "enough", "quiet down", "pipe down", "be silent"]
    private static let stopPhrases = ["stop", "stop it", "stop that", "cancel", "cancel that", "abort", "halt",
                                      "stop what you're doing", "stop what youre doing", "stop everything"]

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
            .map { w in wakeWords.contains(w) || w.hasPrefix("jarvis") ? "jarvis" : w }
    }

    private static func classify(_ phrase: String, suffix: Bool) -> Control? {
        func hit(_ p: String) -> Bool { suffix ? (phrase == p || phrase.hasSuffix(" " + p)) : phrase == p }
        if quietPhrases.contains(where: hit) { return .quiet }
        if stopPhrases.contains(where: hit) { return .stop }
        return nil
    }

    /// Detects "be quiet Jarvis" / "stop Jarvis" (and, when allowed, "Jarvis, be quiet" / "Jarvis stop").
    static func control(in text: String, allowAfterWakeWord: Bool) -> Control? {
        let w = words(text)
        guard let j = w.lastIndex(of: "jarvis") else { return nil }
        let before = w[..<j].suffix(4).joined(separator: " ")
        let after = w[(j + 1)...].filter { $0 != "please" }.joined(separator: " ")
        if after.isEmpty { return classify(before.replacingOccurrences(of: " please", with: ""), suffix: true) }
        return allowAfterWakeWord ? classify(after, suffix: false) : nil
    }

    /// A finished spoken command that is just a control word ("Hey Jarvis… stop").
    static func control(command: String) -> Control? {
        classify(words(command).filter { $0 != "please" && $0 != "jarvis" }.joined(separator: " "), suffix: false)
    }

    /// Returns the text after the last wake word, or nil if no wake word was heard.
    static func textAfterWakeWord(_ text: String) -> String? {
        let lower = text.lowercased()
        var best: Range<String.Index>?
        for w in wakeWords {
            if let r = lower.range(of: w, options: .backwards), best == nil || r.lowerBound > best!.lowerBound {
                best = r
            }
        }
        guard let r = best else { return nil }
        let offset = lower.distance(from: lower.startIndex, to: r.upperBound)
        guard offset <= text.count else { return "" }
        return String(text.dropFirst(offset))
    }
}
