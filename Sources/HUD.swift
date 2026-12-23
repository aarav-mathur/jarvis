import AppKit
import WebKit

/// JARVIS's holographic teaching display.
///
/// The brain drives it with the `hud` command (tools/hud), which drops JSON commands into
/// ~/.jarvis/hud/inbox. This controller applies them to the page, saves lessons to ~/.jarvis/lessons,
/// and publishes what's on screen to ~/.jarvis/hud/state.json so JARVIS knows what "this part" means.
final class HUD: NSObject, WKScriptMessageHandler, NSWindowDelegate {
    /// Something the user asked from the display (Ask bar or a card button).
    var onAsk: ((String) -> Void)?
    var onClosed: (() -> Void)?

    static let dir = Brain.workDir + "/hud"
    static let inbox = dir + "/inbox"
    static let lessonsDir = Brain.workDir + "/lessons"

    private var window: NSWindow?
    private var web: WKWebView?
    private var pageReady = false
    private var pendingJS: [String] = []
    private var poll: Timer?

    private(set) var lesson: [String: Any] = [:]
    private var viewing = ""
    private var quiz: [String: Bool] = [:]

    private(set) var isOpen = false
    var title: String { lesson["title"] as? String ?? "" }

    func start() {
        try? FileManager.default.createDirectory(atPath: HUD.inbox, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: HUD.lessonsDir, withIntermediateDirectories: true)
        // Clear commands left over from a previous run.
        for f in (try? FileManager.default.contentsOfDirectory(atPath: HUD.inbox)) ?? [] {
            try? FileManager.default.removeItem(atPath: HUD.inbox + "/" + f)
        }
        writeState()
        poll = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.drainInbox() }
    }

    /// Show the spinning "working" state in the display's header.
    func setBusy(_ busy: Bool) { run("HUD.busy(\(busy))") }

    /// One-line description for JARVIS's context.
    var summary: String? {
        guard isOpen else { return nil }
        let cards = (lesson["cards"] as? [[String: Any]]) ?? []
        let titles = cards.map { c in
            "\(c["id"] ?? "?"):\(c["title"] as? String ?? c["question"] as? String ?? c["type"] as? String ?? "")"
        }
        var s = "The teaching display is OPEN with the lesson \"\(title)\" — cards [\(titles.joined(separator: " | "))]."
        if !viewing.isEmpty { s += " The user is currently looking at card \(viewing)." }
        if !quiz.isEmpty { s += " Quiz results: " + quiz.map { "\($0.key)=\($0.value ? "right" : "wrong")" }.joined(separator: ", ") + "." }
        return s
    }

    // MARK: - Inbox

    private func drainInbox() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: HUD.inbox), !files.isEmpty else { return }
        for f in files.filter({ $0.hasSuffix(".json") }).sorted() {
            let path = HUD.inbox + "/" + f
            defer { try? fm.removeItem(atPath: path) }
            guard let data = fm.contents(atPath: path),
                  let cmd = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            apply(cmd)
        }
    }

    private func apply(_ cmd: [String: Any]) {
        switch cmd["cmd"] as? String {
        case "new":
            lesson = ["id": cmd["id"] ?? UUID().uuidString, "title": cmd["title"] ?? "Lesson",
                      "subtitle": cmd["subtitle"] ?? "", "cards": [[String: Any]]()]
            quiz = [:]; viewing = ""
            show()
            run("HUD.load(\(json(lesson)))")
            setBusy(true)
        case "open":
            guard let id = cmd["id"] as? String,
                  let d = FileManager.default.contents(atPath: HUD.lessonsDir + "/\(id).json"),
                  let l = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            lesson = l; quiz = [:]; viewing = ""
            show()
            run("HUD.load(\(json(lesson)))")
        case "add":
            guard var cards = lesson["cards"] as? [[String: Any]] else { return }
            let new = (cmd["cards"] as? [[String: Any]]) ?? []
            for c in new {
                if let i = cards.firstIndex(where: { ($0["id"] as? String) == (c["id"] as? String) }) { cards[i] = c } else { cards.append(c) }
                run("HUD.set(\(json(c)))")
            }
            lesson["cards"] = cards
            if !isOpen { show() }
        case "remove":
            guard let id = cmd["id"] as? String, var cards = lesson["cards"] as? [[String: Any]] else { return }
            cards.removeAll { ($0["id"] as? String) == id }
            lesson["cards"] = cards
            run("HUD.remove(\(json(id)))")
        case "focus":
            if let id = cmd["id"] as? String { run("HUD.focus(\(json(id)))") }
            if !isOpen { show() }
        case "done":
            setBusy(false)
        case "close":
            close()
        default: break
        }
        save()
        writeState()
    }

    // MARK: - Window

    private func show() {
        if window == nil { build() }
        guard let w = window else { return }
        isOpen = true
        if !w.isVisible {
            let screen = NSScreen.main ?? NSScreen.screens[0]
            let vf = screen.visibleFrame
            let size = NSSize(width: min(1180, vf.width * 0.8), height: min(860, vf.height * 0.86))
            w.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2,
                              width: size.width, height: size.height), display: true)
            w.alphaValue = 0
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                w.animator().alphaValue = 1
            }
        } else {
            w.orderFrontRegardless()
        }
    }

    func close() {
        guard let w = window, isOpen else { return }
        isOpen = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            w.animator().alphaValue = 0
        }, completionHandler: {
            w.orderOut(nil)
            w.alphaValue = 1
        })
        viewing = ""
        writeState()
        onClosed?()
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { w.standardWindowButton($0)?.isHidden = true }
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .floating
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.appearance = NSAppearance(named: .darkAqua)
        w.isReleasedWhenClosed = false
        w.delegate = self

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 20
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.layer?.borderColor = NSColor(red: 0.09, green: 0.85, blue: 1, alpha: 0.35).cgColor
        // Deep blue tint over the blur.
        let tint = NSView()
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(red: 0.01, green: 0.05, blue: 0.09, alpha: 0.72).cgColor
        tint.autoresizingMask = [.width, .height]
        blur.addSubview(tint)

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "jarvis")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.setValue(false, forKey: "drawsBackground")
        web.autoresizingMask = [.width, .height]
        blur.addSubview(web)
        w.contentView = blur
        tint.frame = blur.bounds
        web.frame = blur.bounds

        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "hud") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        self.window = w
        self.web = web
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { close(); return false }

    // MARK: - Page bridge

    private func run(_ js: String) {
        guard pageReady, let web else { pendingJS.append(js); return }
        web.evaluateJavaScript(js) { _, err in if let err { NSLog("JARVIS HUD js error: \(err)") } }
    }

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "ready":
            pageReady = true
            let q = pendingJS; pendingJS = []
            if !q.isEmpty { q.forEach(run) } else if !(lesson["cards"] as? [Any] ?? []).isEmpty { run("HUD.load(\(json(lesson)))") }
        case "ask":
            if let t = m["text"] as? String { onAsk?(t) }
        case "quiz":
            if let id = m["card"] as? String, let ok = m["correct"] as? Bool {
                quiz[id] = ok
                Log.write("lesson quiz \(id): \(ok ? "correct" : "wrong") — chose \(m["choice"] ?? "?")")
                writeState()
            }
        case "view":
            if let id = m["card"] as? String { viewing = id; writeState() }
        case "close":
            close()
        default: break
        }
    }

    // MARK: - Persistence

    private func save() {
        guard let id = lesson["id"] as? String,
              let d = try? JSONSerialization.data(withJSONObject: lesson, options: [.prettyPrinted]) else { return }
        try? d.write(to: URL(fileURLWithPath: HUD.lessonsDir + "/\(id).json"))
    }

    private func writeState() {
        let cards = ((lesson["cards"] as? [[String: Any]]) ?? []).map {
            ["id": $0["id"] ?? "", "type": $0["type"] ?? "", "title": $0["title"] ?? $0["question"] ?? ""]
        }
        let st: [String: Any] = ["open": isOpen, "lesson": lesson["id"] ?? "", "title": title,
                                 "cards": cards, "viewing": viewing, "quiz": quiz]
        if let d = try? JSONSerialization.data(withJSONObject: st, options: [.prettyPrinted]) {
            try? d.write(to: URL(fileURLWithPath: HUD.dir + "/state.json"))
        }
    }

    private func json(_ v: Any) -> String {
        if let s = v as? String, let d = try? JSONSerialization.data(withJSONObject: [s]),
           let a = String(data: d, encoding: .utf8) { return String(a.dropFirst().dropLast()) }
        guard let d = try? JSONSerialization.data(withJSONObject: v), let s = String(data: d, encoding: .utf8) else { return "null" }
        return s
    }
}
