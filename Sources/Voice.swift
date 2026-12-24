import AVFoundation

/// Speaks replies with the local Kokoro neural voice; falls back to Apple's voice if Kokoro isn't set up.
final class Voice: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    var onFinish: (() -> Void)?
    var onLevel: ((Double) -> Void)?
    private var meterTimer: Timer?
    var kokoroVoice = UserDefaults.standard.string(forKey: "kokoroVoice") ?? "bm_george" {
        didSet { UserDefaults.standard.set(kokoroVoice, forKey: "kokoroVoice") }
    }
    var speed: Double = 1.05

    private(set) var isSpeaking = false
    private(set) var neuralReady = false

    private static let dir = Brain.workDir + "/tts"
    private var proc: Process?
    private var stdinHandle: FileHandle?
    private var outBuffer = Data()
    private var nextID = 0
    private var currentID = -1
    private var player: AVAudioPlayer?
    private let fallback = AVSpeechSynthesizer()

    private lazy var fallbackVoice: AVSpeechSynthesisVoice? = {
        let gb = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-GB" }
        return gb.filter { $0.name.contains("Daniel") }.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: "en-GB")
    }()

    override init() {
        super.init()
        fallback.delegate = self
    }

    // MARK: - Kokoro server

    func start() {
        let python = Voice.dir + "/.venv/bin/python"
        let script = Voice.dir + "/tts_server.py"
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: python), fm.fileExists(atPath: script),
              fm.fileExists(atPath: Voice.dir + "/kokoro-v1.0.onnx") else {
            NSLog("JARVIS: Kokoro not installed; using Apple voice.")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = [script]
        p.currentDirectoryURL = URL(fileURLWithPath: Voice.dir)
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            DispatchQueue.main.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.neuralReady = false
                self?.proc = nil
                // Restart after a crash.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.start() }
            }
        }
        do { try p.run() } catch { NSLog("JARVIS: TTS launch failed \(error)"); return }
        proc = p
        stdinHandle = inPipe.fileHandleForWriting
    }

    func shutdown() {
        proc?.terminationHandler = nil
        proc?.terminate()
    }

    private func consume(_ d: Data) {
        outBuffer.append(d)
        while let nl = outBuffer.firstIndex(of: 0x0A) {
            let line = outBuffer[outBuffer.startIndex..<nl]
            outBuffer.removeSubrange(outBuffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if obj["ready"] as? Bool == true { neuralReady = true; continue }
            guard let id = obj["id"] as? Int, id == currentID else { continue }
            if let path = obj["path"] as? String {
                play(path)
            } else {
                // Synthesis failed: fall back so the user still hears the reply.
                if let t = pendingText { speakFallback(t) } else { finished() }
            }
        }
    }

    // MARK: - Speaking

    private var pendingText: String?
    /// Everything in the current stretch of speech (for telling JARVIS's voice from yours).
    private(set) var saying = ""
    private var queue: [String] = []
    private var requestedAt = Date.distantPast

    /// True if we're "speaking" but no audio has started long after asking for it (lost synthesis).
    var isStalled: Bool {
        isSpeaking && player == nil && !fallback.isSpeaking && Date().timeIntervalSince(requestedAt) > 12
    }

    /// Recover from a lost request: skip it (and anything queued) and report finished.
    func recoverFromStall() {
        NSLog("JARVIS: voice stalled — resetting")
        stop(notify: true)
    }
    var onStart: (() -> Void)?

    /// Interrupt whatever is being said and say this instead.
    func speak(_ text: String) {
        stop(notify: false)
        enqueue(text)
    }

    /// Say this after whatever is currently being said.
    func enqueue(_ text: String) {
        let clean = text.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !isSpeaking { saying = "" }
        saying += " " + clean
        queue.append(clean)
        if !isSpeaking { startNext() }
    }

    private func startNext() {
        guard !queue.isEmpty else { return }
        let clean = queue.removeFirst()
        requestedAt = Date()
        let wasSpeaking = isSpeaking
        isSpeaking = true
        if !wasSpeaking { onStart?() }
        if neuralReady, let h = stdinHandle {
            nextID += 1
            currentID = nextID
            pendingText = clean
            let req: [String: Any] = ["id": currentID, "text": clean, "voice": kokoroVoice, "speed": speed]
            if var data = try? JSONSerialization.data(withJSONObject: req) {
                data.append(0x0A)
                h.write(data)
                return
            }
        }
        speakFallback(clean)
    }

    private func speakFallback(_ text: String) {
        let u = AVSpeechUtterance(string: text)
        u.voice = fallbackVoice
        u.rate = 0.52
        fallback.speak(u)
        startMeter()
    }

    private func play(_ path: String) {
        guard isSpeaking, let p = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path)) else { finished(); return }
        p.delegate = self
        p.isMeteringEnabled = true
        player = p
        p.play()
        startMeter()
    }

    private func startMeter() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self, self.isSpeaking else { return }
            if let p = self.player {
                p.updateMeters()
                self.onLevel?(Double(max(0, min(1, (p.averagePower(forChannel: 0) + 42) / 36))))
            } else {
                // Apple fallback voice has no meter; animate plausibly.
                let t = Date().timeIntervalSinceReferenceDate
                self.onLevel?(0.45 + 0.35 * sin(t * 7) * sin(t * 2.3))
            }
        }
    }

    /// Stop talking immediately.
    func stop(notify: Bool = true) {
        let was = isSpeaking
        queue.removeAll()
        currentID = -1
        pendingText = nil
        player?.stop()
        player = nil
        if fallback.isSpeaking { fallback.stopSpeaking(at: .immediate) }
        meterTimer?.invalidate()
        isSpeaking = false
        if was && notify { onFinish?() }
    }

    private func finished() {
        guard isSpeaking else { return }
        pendingText = nil
        player = nil
        if !queue.isEmpty { startNext(); return }   // keep talking: next sentence in the queue
        isSpeaking = false
        meterTimer?.invalidate()
        onFinish?()
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { if p === self.player { self.finished() } }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finished() }
    }

    static let choices: [(id: String, name: String)] = [
        ("bm_george", "George (British)"),
        ("bm_fable", "Fable (British)"),
        ("bm_lewis", "Lewis (British)"),
        ("bm_daniel", "Daniel (British)"),
        ("am_michael", "Michael (American)"),
        ("am_fenrir", "Fenrir (American)"),
    ]
}
