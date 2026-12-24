import AppKit
import AVFoundation
import Carbon
import ApplicationServices

/// Orchestrates the mic, the brain (one ongoing Claude session) and the voice.
///
/// Who is listening for what:
///   idle or working ................. wake word ("Jarvis") + "stop/be quiet Jarvis"
///   after wake word / hotkey ........ your command (ends after ~1.5s of silence)
///   JARVIS talking .................. "be quiet / stop Jarvis", or "Jarvis, …" to cut in
/// Nothing is ever taken as a command without the wake word or the hotkey.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = JarvisModel()
    let listener = Listener()
    let brain = Brain()
    let voice = Voice()
    let hud = HUD()
    let location = LocationKeeper()

    var panel: JarvisPanel!
    var statusItem: NSStatusItem!
    var hotKey: HotKey?
    var context = ScreenContext()
    var speakReplies = true
    var awaitingCommand = false          // listening for a command (not open mic)
    var lastActivity = Date.distantPast
    /// Replies that arrived while you were giving a command; spoken afterwards if you end up saying nothing.
    private var heldReplies: [String] = []

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = JarvisPanel(model: model)
        setupStatusItem()
        installTools()

        voice.onStart = { [weak self] in self?.voiceStarted() }
        voice.onFinish = { [weak self] in self?.voiceFinished() }
        voice.onLevel = { [weak self] l in
            guard let self, self.model.audio == .jarvis else { return }
            self.smoothLevel(l)
        }
        voice.start()

        brain.handler = { [weak self] e in self?.handleBrain(e) }

        listener.onLevel = { [weak self] l in
            guard let self, self.model.audio == .user else { return }
            self.smoothLevel(l)
        }
        listener.onWake = { [weak self] in self?.summon(viaWakeWord: true) }
        listener.onCommand = { [weak self] text in self?.heard(text) }
        listener.onControl = { [weak self] c in self?.handleControl(c) }
        listener.onBargeIn = { [weak self] after in self?.bargeIn(after) }
        listener.onCommandAbandoned = { [weak self] in
            guard let self else { return }
            self.awaitingCommand = false
            self.speakHeldReplies()
            self.refresh()
        }
        listener.onStatus = { msg in Log.write("mic: \(msg)") }

        model.onMute = { [weak self] in self?.toggleMute() }
        model.onSubmit = { [weak self] in self?.submit($0) }
        model.onTyping = { [weak self] in
            guard let self, self.awaitingCommand else { return }
            self.awaitingCommand = false       // typing instead of talking
            self.listener.cancelCommand()
            self.setAudio(.none)
            self.refresh()
        }

        // ⌥Space: talk / stop / quiet.
        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [weak self] in
            self?.hotkeyPressed()
        }
        // Esc while the bubble has focus: dismiss.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.keyCode == UInt16(kVK_Escape), self.panel.isKeyWindow else { return e }
            self.dismiss(); return nil
        }

        Log.write("launched")
        if CommandLine.arguments.contains("--demo") { runDemo(); return }
        hud.start()
        hud.onAsk = { [weak self] q in self?.submit("[Asked on the teaching display] " + q) }
        listener.start()
        startWatchdog()
        location.start()
        brain.warm()            // session up and prompt cached before the first request
        _ = Apps.find("")       // build the app index now, not on the first "open X"
    }

    func applicationWillTerminate(_ notification: Notification) {
        brain.reset()
        voice.shutdown()
    }

    /// Put helper commands (e.g. `chrome`) on JARVIS's PATH.
    private func installTools() {
        let fm = FileManager.default
        let bin = Brain.workDir + "/bin"
        try? fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
        guard let res = Bundle.main.resourcePath,
              let items = try? fm.contentsOfDirectory(atPath: res + "/tools") else { return }
        for name in items {
            let dst = bin + "/" + name
            try? fm.removeItem(atPath: dst)
            try? fm.copyItem(atPath: res + "/tools/" + name, toPath: dst)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst)
        }
    }

    // MARK: - Watchdog (self-healing)

    private var awaitingSince = Date.distantPast
    private var watchdog: Timer?

    /// Every 2s: detect impossible/stuck states and repair them, and write a status snapshot for diagnosis.
    private func startWatchdog() {
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkHealth() }
    }

    private func checkHealth() {
        var fixed: [String] = []
        if voice.isStalled { voice.recoverFromStall(); fixed.append("voice stalled") }
        if awaitingCommand {
            if awaitingSince == .distantPast { awaitingSince = Date() }
            // Waiting for a command but the mic isn't actually capturing one, or it's been far too long.
            if (listener.mode != .command && listener.mode != .paused) || Date().timeIntervalSince(awaitingSince) > 30 {
                awaitingCommand = false
                if listener.mode == .command { listener.cancelCommand() }
                speakHeldReplies()
                fixed.append("stuck waiting for a command")
            }
        } else {
            awaitingSince = .distantPast
        }
        if !model.input.isEmpty && !panel.isKeyWindow { model.input = ""; fixed.append("stray typed text") }
        if model.busy != brain.isBusy { fixed.append("busy flag out of sync") }
        // Bubble showing with nothing going on.
        let shouldShow = brain.isBusy || voice.isSpeaking || awaitingCommand || !model.input.isEmpty || model.muted
        if model.visible && !shouldShow { fixed.append("bubble stuck visible") }
        if shouldShow && !model.visible { fixed.append("bubble missing") }
        if !fixed.isEmpty {
            Log.write("watchdog fixed: \(fixed.joined(separator: ", "))")
            refresh()
        }
        verifyBubble()
        writeStatus()
    }

    /// The bubble is the only sign of what JARVIS is doing: if it should be up but isn't on screen, rebuild it.
    private func verifyBubble() {
        guard model.visible, !panel.isOnScreen, !panel.isKeyWindow else { return }
        Log.write("bubble not on screen — rebuilding it")
        panel.orderOut(nil)
        panel.close()
        panel = JarvisPanel(model: model)
    }


    private func writeStatus() {
        let s = """
        time: \(Date())
        listener: mode=\(listener.mode) micSilentFor=\(String(format: "%.1f", listener.micSilentFor))s restarts=\(listener.restarts)
        brain: busy=\(brain.isBusy)
        voice: speaking=\(voice.isSpeaking) neural=\(voice.neuralReady)
        ui: onScreen=\(panel.isOnScreen) visible=\(model.visible) audio=\(model.audio) busy=\(model.busy) awaitingCommand=\(awaitingCommand) inputLen=\(model.input.count) key=\(panel.isKeyWindow)
        """
        try? s.write(toFile: Brain.workDir + "/status.txt", atomically: true, encoding: .utf8)
    }

    // MARK: - State → bubble + mic

    private func setAudio(_ a: JarvisModel.Audio) {
        guard model.audio != a else { return }
        if a == .none { model.level = 0 }
        model.audio = a
    }

    /// Recompute what the mic listens for and whether the bubble is visible.
    private func refresh() {
        model.busy = brain.isBusy
        if hud.isOpen { hud.setBusy(brain.isBusy) }

        if voice.isSpeaking {
            setAudio(.jarvis)
            if model.muted { listener.pause() } else { listener.listenForControl() }
        } else if model.muted {
            setAudio(.none)
            listener.pause()
        } else if awaitingCommand {
            setAudio(.user)
        } else {
            setAudio(.none)
            listener.resume()            // wake word only, whether idle or working
        }

        let show = model.busy || model.audio != .none || awaitingCommand || !model.input.isEmpty || model.muted
        if show {
            panel.ensureShown()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.verifyBubble() }
        } else {
            panel.hide()
        }
    }

    /// The button beside the orb: stops JARVIS hearing you until clicked again. It keeps working and talking.
    private func toggleMute() {
        model.muted.toggle()
        Log.write(model.muted ? "muted" : "unmuted")
        if model.muted {
            awaitingCommand = false
            listener.pause()
            speakHeldReplies()
        }
        refresh()
    }

    private func speakHeldReplies() {
        let held = heldReplies
        heldReplies = []
        if speakReplies { held.forEach { voice.enqueue($0) } }
    }

    private func smoothLevel(_ l: Double) {
        let old = model.level
        model.level = l > old ? old * 0.35 + l * 0.65 : old * 0.82 + l * 0.18
    }

    // MARK: - Input

    private func hotkeyPressed() {
        if brain.isBusy {
            handleControl(.stop)                    // ⌥Space while working = stop the action
        } else if voice.isSpeaking {
            handleControl(.quiet)                   // ⌥Space while talking = be quiet
        } else if awaitingCommand && model.input.isEmpty {
            dismiss()
        } else {
            summon(viaWakeWord: false)
        }
    }

    func summon(viaWakeWord: Bool) {
        voice.stop(notify: false)
        if !brain.isBusy && Date().timeIntervalSince(lastActivity) > 1800 && lastActivity != .distantPast {
            brain.reset(); brain.warm()                                       // fresh conversation after 30 min
        }
        let ctx = ContextCapture.capture()
        if !ctx.appName.isEmpty { context = ctx }
        if model.muted {                      // muted: typing only, mic stays off
            panel.show(typing: true)
            return
        }
        awaitingCommand = true
        model.level = 0
        if !viaWakeWord { listener.beginCommand() }
        NSSound(named: "Tink")?.play()
        // Hotkey takes keyboard focus so you can type instead; the wake word never steals focus.
        panel.show(typing: !viaWakeWord)
        refresh()
    }

    private func dismiss() {
        awaitingCommand = false
        if listener.mode == .command { listener.cancelCommand() }
        speakHeldReplies()
        model.input = ""
        panel.releaseFocus()
        refresh()
    }

    private func bargeIn(_ after: String) {
        // "Jarvis, …" while JARVIS is talking: stop talking and listen.
        voice.stop(notify: false)
        awaitingCommand = true
        listener.beginCommand(prefix: after)
        refresh()
    }

    private func heard(_ text: String) {
        awaitingCommand = false
        if let c = Listener.control(command: text) {
            handleControl(c)
            speakHeldReplies()
            refresh()
            return
        }
        submit(text)
    }

    func submit(_ text: String) {
        let whileBusy = brain.isBusy
        heldReplies = []                 // anything said before this request is stale now
        lastActivity = Date()
        awaitingCommand = false
        model.input = ""

        // Instant path: simple commands run immediately, no AI round-trip.
        if !whileBusy, let fast = FastPath.match(text) {
            Log.write("you: \(text)  ⚡ \(fast.note)")
            fast.run()
            brain.addNote(fast.note)
            panel.releaseFocus()
            if fast.say.isEmpty || !speakReplies {
                NSSound(named: "Pop")?.play()
            } else {
                voice.speak(fast.say)
            }
            refresh()
            return
        }
        Log.write(whileBusy ? "you (while working): \(text)" : "you: \(text)")
        if !voice.isSpeaking { voice.stop(notify: false) }
        // Screen context only for fresh requests; mid-task remarks are about the ongoing task.
        var ctx = whileBusy ? ScreenContext() : context
        if let h = hud.summary { ctx.notes = [h] }
        brain.send(text, context: ctx, whileBusy: whileBusy)
        panel.releaseFocus()     // so JARVIS's keystrokes go to your app, not the bubble
        refresh()
    }

    /// "Be quiet, Jarvis" stops speech only. "Stop, Jarvis" stops the running action only.
    private func handleControl(_ c: Listener.Control) {
        switch c {
        case .quiet:
            heldReplies = []
            if voice.isSpeaking { voice.stop() } else { refresh() }
        case .stop:
            heldReplies = []
            if brain.isBusy {
                brain.interrupt()
                Log.write("stopped")
                NSSound(named: "Pop")?.play()
            }
            refresh()
        }
    }

    // MARK: - Brain & voice

    private func handleBrain(_ e: BrainEvent) {
        switch e {
        case .action(let a):
            Log.write("  · \(a)")
        case .say(let t):
            Log.write("jarvis: \(t)")
            lastActivity = Date()
            // Don't talk over you (it would also cut off what you're saying).
            if awaitingCommand { heldReplies.append(t) } else if speakReplies { voice.enqueue(t) }
        case .error(let err):
            Log.write("error: \(err)")
            if speakReplies { voice.enqueue("My apologies, Areb — that didn't work.") }
        case .idle:
            refresh()
        }
    }

    private func voiceStarted() {
        refresh()
    }

    private func voiceFinished() { refresh() }

    // MARK: - Permissions

    @objc func requestAllPermissions() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        DispatchQueue.global(qos: .userInitiated).async {
            var targets = ["System Events", "Finder"]
            let running = NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
            for app in ["Google Chrome", "Music", "Spotify", "Notes", "Calendar", "Reminders", "Mail", "Messages"]
                where running.contains(app) { targets.append(app) }
            for t in targets {
                var err: NSDictionary?
                _ = NSAppleScript(source: "tell application \"\(t)\" to get name")?.executeAndReturnError(&err)
            }
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "circle.hexagongrid.circle", accessibilityDescription: "JARVIS")
        let menu = NSMenu()
        menu.addItem(withTitle: "Summon JARVIS  (⌥Space)", action: #selector(menuSummon), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Stop", action: #selector(stopAll), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let wake = menu.addItem(withTitle: "Listen for “Hey Jarvis”", action: #selector(toggleWake(_:)), keyEquivalent: "")
        wake.target = self; wake.state = .on
        let speak = menu.addItem(withTitle: "Speak replies", action: #selector(toggleSpeak(_:)), keyEquivalent: "")
        speak.target = self; speak.state = .on

        let voiceMenu = NSMenu()
        for (id, name) in Voice.choices {
            let item = voiceMenu.addItem(withTitle: name, action: #selector(pickVoice(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = id; item.state = id == voice.kokoroVoice ? .on : .off
        }
        menu.setSubmenu(voiceMenu, for: menu.addItem(withTitle: "Voice", action: nil, keyEquivalent: ""))

        let modelMenu = NSMenu()
        for m in ["sonnet", "opus", "haiku"] {
            let item = modelMenu.addItem(withTitle: m.capitalized, action: #selector(pickModel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = m; item.state = m == brain.model ? .on : .off
        }
        menu.setSubmenu(modelMenu, for: menu.addItem(withTitle: "Model", action: nil, keyEquivalent: ""))
        menu.addItem(withTitle: "New conversation", action: #selector(newConversation), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show history log", action: #selector(showLog), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Grant permissions…", action: #selector(requestAllPermissions), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit JARVIS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc private func menuSummon() { summon(viaWakeWord: false) }
    @objc private func stopAll() { handleControl(.stop); handleControl(.quiet) }
    @objc private func newConversation() { brain.reset(); brain.warm() }
    @objc private func showLog() { NSWorkspace.shared.open(URL(fileURLWithPath: Log.path)) }

    @objc private func toggleWake(_ item: NSMenuItem) {
        listener.wakeEnabled.toggle()
        item.state = listener.wakeEnabled ? .on : .off
        if listener.wakeEnabled { refresh() } else { listener.pause() }
    }

    @objc private func toggleSpeak(_ item: NSMenuItem) {
        speakReplies.toggle()
        item.state = speakReplies ? .on : .off
        if !speakReplies { voice.stop() }
    }

    @objc private func pickVoice(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        voice.kokoroVoice = id
        item.menu?.items.forEach { $0.state = $0 === item ? .on : .off }
        voice.speak("Very good, Areb. This is how I sound now.")
    }

    @objc private func pickModel(_ item: NSMenuItem) {
        guard let m = item.representedObject as? String else { return }
        brain.model = m
        item.menu?.items.forEach { $0.state = $0 === item ? .on : .off }
    }
}

extension AppDelegate {
    /// `open -a JARVIS --args --demo` cycles the bubble through its states (for previewing the design).
    func runDemo() {
        let states: [(Bool, JarvisModel.Audio)] = [(false, .user), (true, .none), (true, .user), (true, .jarvis), (false, .jarvis)]
        var i = 0
        panel.ensureShown()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            let t = Date().timeIntervalSinceReferenceDate
            self?.model.level = 0.55 + 0.4 * sin(t * 6) * sin(t * 1.7)
        }
        Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let s = states[i % states.count]; i += 1
            self.model.busy = s.0; self.model.audio = s.1
        }
    }
}

/// Plain-text history at ~/.jarvis/history.log (nothing is shown on screen).
enum Log {
    static let path = Brain.workDir + "/history.log"
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
    static func write(_ line: String) {
        let text = "[\(fmt.string(from: Date()))] \(line)\n"
        try? FileManager.default.createDirectory(atPath: Brain.workDir, withIntermediateDirectories: true)
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
