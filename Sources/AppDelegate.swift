import AppKit
import AVFoundation
import Carbon
import ApplicationServices

/// Orchestrates the mic, the brain (one ongoing Claude session) and the voice.
///
/// Who is listening for what:
///   idle ............................ wake word ("Jarvis") + "stop/be quiet Jarvis"
///   JARVIS working .................. open mic: just talk
///   after wake word / hotkey ........ your command (ends after ~1.5s of silence)
///   JARVIS talking .................. just talk over it (its own voice is filtered out)
/// The mute button closes the mic in every state.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = JarvisModel()
    let listener = Listener()
    let brain = Brain()
    let voice = Voice()
    let hud = HUD()
    let location = LocationKeeper()
    let cards = CardPanel()
    let overlay = Overlay()
    let tour = TourGuide()
    let console = Console()
    /// The app you were in last, so a request typed into the main window still knows what you were looking at.
    private var lastApp: NSRunningApplication?
    private var modelMenu = NSMenu()
    /// A walkthrough started in this turn does the talking; drop anything Claude adds after it.
    private var tourSpeaking = false
    /// Something was said during a walkthrough and Claude hasn't replied: if it stays silent, it was chatter.
    private var tourAwaitingReply = false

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
        setupConsole()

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
        listener.onPartial = { [weak self] text in
            guard let self, self.listener.openMic else { return }
            if self.tour.running && Echo.meant(text) {
                self.voice.stop(notify: false)
                self.tour.pause()
                self.awaitingCommand = true
            }
            self.setAudio(text.isEmpty ? (self.voice.isSpeaking ? .jarvis : .none) : .user)
            if !text.isEmpty { self.panel.ensureShown() }
        }
        listener.spokenText = { [weak self] in self?.voice.saying ?? "" }
        listener.silenceTimeout = { FastPath.match($0) != nil ? 0.6 : 1.1 }
        listener.onControl = { [weak self] c in self?.handleControl(c) }
        listener.onBargeIn = { [weak self] after in self?.bargeIn(after) }
        listener.onCommandAbandoned = { [weak self] in
            guard let self else { return }
            self.awaitingCommand = false
            self.speakHeldReplies()
            if self.tour.active && !self.tour.running { self.tour.resume() }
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
        // `--args --ask "…"`: run one request silently after launch (for trying the display).
        if let i = CommandLine.arguments.firstIndex(of: "--ask"), CommandLine.arguments.count > i + 1 {
            let question = CommandLine.arguments[i + 1]
            speakReplies = false
            model.muted = true           // a test run: don't let the room talk to it
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                let ctx = ContextCapture.capture()
                if !ctx.appName.isEmpty { self?.context = ctx }
                self?.submit(question)
            }
        }
        if CommandLine.arguments.contains("--echotest") { runEchoTest(); return }
        hud.start()
        hud.onAsk = { [weak self] q in self?.submit("[Asked on the teaching display] " + q) }
        listener.start()
        startWatchdog()
        location.start()
        cards.start()
        overlay.start()
        tour.say = { [weak self] line in
            guard let self, self.speakReplies else { return false }
            self.voice.enqueue(Brain.speakable(line))
            return true
        }
        tour.log = { Log.write($0) }
        tour.onStart = { [weak self] in
            guard let self else { return }
            self.tourSpeaking = self.brain.isBusy
            self.overlay.clear()
        }
        tour.start()
        FastPath.report = { [weak self] say, note, original in
            guard let self else { return }
            guard let say else { self.askBrain(original); return }
            Log.write("jarvis: \(say)")
            self.brain.addNote(note)
            if self.speakReplies { self.voice.enqueue(say) }
            self.refresh()
        }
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
        } else if brain.isBusy || tour.running {
            // Open mic while working, and between the cards of a walkthrough. The short delay keeps the tail of its own voice out.
            if !(listener.mode == .command && listener.openMic) {
                setAudio(.none)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.brain.isBusy || self.tour.running, !self.voice.isSpeaking, !self.awaitingCommand,
                          !self.model.muted, !(self.listener.mode == .command && self.listener.openMic) else { return }
                    self.listener.beginCommand(openMic: true)
                }
            }
        } else {
            setAudio(.none)
            listener.resume()            // idle: wake word only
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
        tour.pause()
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
        // You spoke over JARVIS: stop talking and listen.
        voice.stop(notify: false)
        tour.pause()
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
        tourSpeaking = false
        let whileBusy = brain.isBusy
        heldReplies = []                 // anything said before this request is stale now
        lastActivity = Date()
        awaitingCommand = false
        model.input = ""

        // Walking through a document: these need no AI, and anything else puts it on hold.
        if tour.active {
            let said = FastPath.normalize(text)
            let moves: [String: () -> Void] = [
                "continue": tour.resume, "keep going": tour.resume, "go on": tour.resume, "resume": tour.resume,
                "next": tour.next, "next card": tour.next, "skip": tour.next, "skip this": tour.next,
                "go back": tour.back, "back": tour.back, "previous": tour.back, "previous card": tour.back]
            if let move = moves[said] {
                Log.write("you: \(text)  ⚡ walkthrough")
                voice.stop(notify: false)
                move()
                refresh()
                return
            }
            tour.pause()
            tourAwaitingReply = true
        }

        // Instant path: simple commands run immediately, no AI round-trip.
        if !whileBusy, let fast = FastPath.match(text) {
            Log.write("you: \(text)  ⚡ \(fast.note)")
            fast.run()
            if !fast.note.isEmpty { brain.addNote(fast.note) }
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
        askBrain(text)
    }

    private func askBrain(_ text: String) {
        let whileBusy = brain.isBusy
        if !voice.isSpeaking { voice.stop(notify: false) }
        // Screen context only for fresh requests; mid-task remarks are about the ongoing task.
        var ctx = whileBusy ? ScreenContext() : context
        ctx.notes = [hud.summary, tour.summary].compactMap { $0 }
        brain.send(text, context: ctx, whileBusy: whileBusy)
        panel.releaseFocus()     // so JARVIS's keystrokes go to your app, not the bubble
        refresh()
    }

    /// "Be quiet, Jarvis" stops speech only. "Stop, Jarvis" stops the running action only.
    private func handleControl(_ c: Listener.Control) {
        switch c {
        case .quiet:
            tour.pause()
            heldReplies = []
            if voice.isSpeaking { voice.stop() } else { refresh() }
        case .stop:
            if tour.active { tour.end(); voice.stop(notify: false) }
            heldReplies = []
            if brain.isBusy {
                brain.interrupt()
                overlay.clear()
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
            if tourSpeaking { return }
            tourAwaitingReply = false
            // Don't talk over you (it would also cut off what you're saying).
            if awaitingCommand || listener.midSentence { heldReplies.append(t) } else if speakReplies { voice.enqueue(t) }
        case .error(let err):
            Log.write("error: \(err)")
            if speakReplies { voice.enqueue("My apologies, Areb — that didn't work.") }
        case .idle:
            tourSpeaking = false
            if tourAwaitingReply { tourAwaitingReply = false; tour.resume() }
            refresh()
        }
    }

    private func voiceStarted() {
        refresh()
    }

    private func voiceFinished() {
        tour.voiceFinished()
        refresh()
    }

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
        menu.addItem(withTitle: "Open JARVIS window", action: #selector(openConsole), keyEquivalent: "o").target = self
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
    @objc private func newConversation() { Log.write("new conversation"); brain.reset(); brain.warm() }
    @objc private func openConsole() { console.show() }

    /// Opening JARVIS again (Finder, Spotlight, Dock) brings up the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        console.show()
        return false
    }

    private func setupConsole() {
        // A menu bar for when the window is up, so copy, paste and ⌘W work in it.
        let main = NSMenu()
        for (title, items) in [
            ("JARVIS", [("Quit JARVIS", #selector(NSApplication.terminate(_:)), "q")]),
            ("Edit", [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                      ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")]),
            ("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])] {
            let sub = NSMenu(title: title)
            items.forEach { sub.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
            let holder = main.addItem(withTitle: title, action: nil, keyEquivalent: "")
            main.setSubmenu(sub, for: holder)
        }
        NSApp.mainMenu = main

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier != Bundle.main.bundleIdentifier { self?.lastApp = app }
        }
        lastApp = NSWorkspace.shared.frontmostApplication
        Log.onLine = { [weak self] line in DispatchQueue.main.async { self?.console.line(line) } }
        brain.onUsage = { Usage.add(output: $0, input: $1, cost: $2, seconds: $3) }
        FastPath.showConsole = { [weak self] in self?.console.show() }
        console.state = { [weak self] in
            guard let self else { return [:] }
            return ["busy": self.brain.isBusy, "speaking": self.voice.isSpeaking,
                    "listening": self.awaitingCommand || self.model.audio == .user, "level": self.model.level,
                    "muted": self.model.muted, "speak": self.speakReplies, "wake": self.listener.wakeEnabled,
                    "model": self.brain.model, "voice": self.voice.kokoroVoice,
                    "voices": Voice.choices.map { [$0.0, $0.1] }, "restarts": self.listener.restarts]
        }
        console.onSend = { [weak self] text in
            guard let self else { return }
            let ctx = ContextCapture.capture(of: self.lastApp)
            if !ctx.appName.isEmpty { self.context = ctx }
            self.voice.stop(notify: false)
            self.submit(text)
        }
        console.onCommand = { [weak self] name, value in
            guard let self else { return }
            let menu = self.statusItem.menu
            switch name {
            case "stop": self.stopAll()
            case "mute": self.toggleMute()
            case "new": self.handleControl(.stop); self.newConversation()
            case "model":
                self.brain.model = value
                self.modelMenu.items.forEach { $0.state = $0.representedObject as? String == value ? .on : .off }
            case "voice":
                if let item = menu?.item(withTitle: "Voice")?.submenu?.items.first(where: { $0.representedObject as? String == value }) {
                    self.pickVoice(item)
                }
            case "speak":
                if let item = menu?.item(withTitle: "Speak replies") { self.toggleSpeak(item) }
            case "wake":
                if let item = menu?.item(withTitle: "Listen for “Hey Jarvis”") { self.toggleWake(item) }
            default: break
            }
        }
    }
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
    /// `--echotest`: talk out loud with the talk-over mic on and log whether JARVIS mistakes itself for you.
    func runEchoTest() {
        var finished = false
        voice.onStart = { [weak self] in self?.listener.listenForControl() }
        voice.onFinish = { [weak self] in
            guard !finished else { return }
            finished = true
            Log.write("echotest: finished speaking")
            self?.listener.pause()
        }
        listener.spokenText = { [weak self] in self?.voice.saying ?? "" }
        listener.onBargeIn = { heard in Log.write("echotest: HEARD ITSELF: \(heard)") }
        listener.onControl = { c in Log.write("echotest: HEARD ITSELF: control \(c)") }
        listener.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            Log.write("echotest: speaking")
            ["Closest restaurants to Tadka Indian Cuisine: Pancakes and Toast Cafe, Subway, and Chup Chaap.",
             "General admission is 29 dollars for you and 24 for your brother, open until 8:30 tonight, Areb.",
             "The aquarium is about a mile and a half from the Cosmopolitan, roughly seven minutes by car."]
                .forEach { self?.voice.enqueue($0) }
        }
    }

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
    static var onLine: ((String) -> Void)?
    static func write(_ line: String) {
        onLine?(line)
        let text = "[\(fmt.string(from: Date()))] \(line)\n"
        try? FileManager.default.createDirectory(atPath: Brain.workDir, withIntermediateDirectories: true)
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
