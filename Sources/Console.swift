import AppKit
import WebKit
import IOKit.ps

/// The main JARVIS window: chats and navigation on the left, the conversation in the middle, live system
/// figures on the right (layout modelled on Stanford's OpenJarvis). Opened on demand; the bubble stays as is.
final class Console: NSObject, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var onSend: ((String) -> Void)?
    var onCommand: ((String, String) -> Void)?          // name, value
    /// State owned by the app: busy, audio, level, muted, speak, wake, model, voice, micRestarts…
    var state: () -> [String: Any] = { [:] }

    private var window: NSWindow?
    private var web: WKWebView?
    private var ready = false
    private var timer: Timer?
    private var ticks = 0
    private var lastCPU: (busy: Double, total: Double)?

    var isOpen: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil { build() }
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        if ready { reload() }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "JARVIS"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(srgbRed: 0.039, green: 0.039, blue: 0.043, alpha: 1)
        w.minSize = NSSize(width: 820, height: 560)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("JarvisConsole")

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "jarvis")
        let v = WKWebView(frame: w.contentLayoutRect, configuration: cfg)
        v.autoresizingMask = [.width, .height]
        v.navigationDelegate = self
        v.setValue(false, forKey: "drawsBackground")
        w.contentView = v
        if let res = Bundle.main.resourcePath {
            let dir = URL(fileURLWithPath: res + "/console")
            v.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        }
        window = w
        web = v
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        NSApp.setActivationPolicy(.accessory)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        reload()
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let name = m["cmd"] as? String else { return }
        let value = m["value"] as? String ?? ""
        switch name {
        case "send": onSend?(value)
        case "logs": call("logs", Console.logTail(bytes: 60_000))
        case "skills": call("skills", Console.skills())
        case "refresh": reload()
        default: onCommand?(name, value); pushState()
        }
    }

    // MARK: - Pushing to the page

    private func call(_ fn: String, _ value: Any) {
        guard ready, isOpen,
              let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript("J.\(fn).apply(null, \(json))", completionHandler: nil)
    }

    /// A new line in the history log (what was said, done, or went wrong).
    func line(_ text: String) {
        guard let e = Console.entry(text) else { return }
        call("add", e)
        call("usage", Usage.snapshot())
    }

    private func reload() {
        call("load", Console.sessions())
        call("usage", Usage.snapshot())
        pushState()
        call("system", system())
    }

    private func pushState() { call("state", state()) }

    private func tick() {
        ticks += 1
        pushState()
        if ticks % 20 == 0 { call("system", system()); call("usage", Usage.snapshot()) }
    }

    // MARK: - History

    /// One history line → a chat entry, or nil for diagnostics (mic restarts and the like).
    private static func entry(_ text: String) -> [String: String]? {
        func rest(_ p: String) -> String? { text.hasPrefix(p) ? String(text.dropFirst(p.count)) : nil }
        if var s = rest("you: ") ?? rest("you (while working): ") {
            if let r = s.range(of: "  ⚡") { s = String(s[..<r.lowerBound]) }
            s = s.replacingOccurrences(of: "[Asked on the teaching display] ", with: "")
            return ["who": "you", "text": s]
        }
        if let s = rest("jarvis: ") { return ["who": "jarvis", "text": s] }
        if let s = rest("  · ") { return ["who": "action", "text": s] }
        if let s = rest("error: ") { return ["who": "error", "text": s] }
        if text == "stopped" { return ["who": "action", "text": "Stopped"] }
        return nil
    }

    static func logTail(bytes: UInt64) -> String {
        guard let h = FileHandle(forReadingAtPath: Log.path) else { return "" }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > bytes ? end - bytes : 0)
        return String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
    }

    /// Past conversations, split at restarts, new conversations and half-hour gaps. Oldest first.
    private static func sessions() -> [[String: Any]] {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out: [[String: Any]] = []
        var current: [[String: String]] = []
        var started = Date(), last = Date.distantPast
        func close() {
            if let first = current.first(where: { $0["who"] == "you" }) {
                out.append(["title": first["text"] ?? "", "time": started.timeIntervalSince1970,
                            "last": last.timeIntervalSince1970, "items": current])
            }
            current = []
        }
        for raw in logTail(bytes: 3_000_000).split(separator: "\n") {
            guard raw.first == "[", raw.count > 22, let date = fmt.date(from: String(raw.dropFirst().prefix(19))) else { continue }
            let text = String(raw.dropFirst(22))
            if text == "launched" || text == "new conversation" { close(); continue }
            guard let e = entry(text) else { continue }
            if date.timeIntervalSince(last) > 1800 { close() }
            if current.isEmpty { started = date }
            current.append(e)
            last = date
        }
        close()
        return Array(out.suffix(30))
    }

    private static func skills() -> [[String: String]] {
        let root = Brain.home + "/.claude/skills"
        guard let walk = FileManager.default.enumerator(atPath: root) else { return [] }
        var found: [String: String] = [:]
        while let path = walk.nextObject() as? String {
            if walk.level > 4 { walk.skipDescendants() }
            guard path.hasSuffix("SKILL.md"),
                  let text = try? String(contentsOfFile: root + "/" + path, encoding: .utf8) else { continue }
            var name = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            var about = ""
            for l in text.split(separator: "\n").prefix(20) {
                if l.hasPrefix("name:") { name = l.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
                if l.hasPrefix("description:") { about = l.dropFirst(12).trimmingCharacters(in: CharacterSet(charactersIn: " \"'>|")) }
            }
            found[name] = String(about.prefix(260))
        }
        return found.keys.sorted().map { ["name": $0, "about": found[$0] ?? ""] }
    }

    // MARK: - This Mac

    private func system() -> [String: Any] {
        var out: [String: Any] = [:]
        var load = host_cpu_load_info()
        var n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let cpuOK = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &n) }
        }
        if cpuOK == KERN_SUCCESS {
            let t = load.cpu_ticks
            let busy = Double(t.0) + Double(t.1) + Double(t.3), total = busy + Double(t.2)
            if let l = lastCPU, total > l.total { out["cpu"] = Int(100 * (busy - l.busy) / (total - l.total)) }
            lastCPU = (busy, total)
        }
        var vm = vm_statistics64()
        var vn = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let vmOK = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vn)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &vn) }
        }
        if vmOK == KERN_SUCCESS {
            let pages = Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)
            out["memory"] = (pages * Double(sysconf(_SC_PAGESIZE)) / 1_073_741_824 * 10).rounded() / 10
            out["memoryTotal"] = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)
        }
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for s in list {
                guard let d = IOPSGetPowerSourceDescription(blob, s)?.takeUnretainedValue() as? [String: Any],
                      let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
                out["battery"] = cur * 100 / max
                out["charging"] = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            }
        }
        return out
    }
}

/// Per-day request, token and cost totals, kept in ~/.jarvis/usage.json.
enum Usage {
    private static let path = Brain.workDir + "/usage.json"
    private static let day: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()
    private static var days: [String: [String: Double]] = {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Double]] else { return [:] }
        return j
    }()

    static func add(output: Int, input: Int, cost: Double, seconds: Double) {
        let key = day.string(from: Date())
        var d = days[key] ?? [:]
        for (k, v) in ["requests": 1, "output": Double(output), "input": Double(input), "cost": cost, "seconds": seconds] {
            d[k, default: 0] += v
        }
        days[key] = d
        if let data = try? JSONSerialization.data(withJSONObject: days) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    static func snapshot() -> [String: Any] {
        let recent = (0..<14).reversed().map { i -> [String: Any] in
            let key = day.string(from: Date().addingTimeInterval(-86400 * Double(i)))
            var d: [String: Any] = days[key] ?? [:]
            d["day"] = key
            return d
        }
        return ["days": recent]
    }
}
