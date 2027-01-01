import AppKit

/// Instant handling for simple, unambiguous commands — no AI round-trip.
/// Anything compound, contextual ("this", "that"), or unrecognised falls through to the brain.
enum FastPath {
    struct Action {
        let say: String        // short spoken confirmation
        let note: String       // what happened, told to the brain with the next message
        let run: () -> Void
    }

    /// Where a slow instant command (a places lookup) reports: what to say, what to tell the brain.
    /// nil say = it couldn't answer well, so hand the original words to Claude.
    static var report: ((_ say: String?, _ note: String, _ original: String) -> Void)?

    static var showConsole: (() -> Void)?

    static func match(_ raw: String) -> Action? {
        let t = normalize(raw)
        guard !t.isEmpty, t.split(separator: " ").count <= 16 else { return nil }
        if let a = places(t, original: raw) { return a }
        guard t.split(separator: " ").count <= 8 else { return nil }
        if t.firstMatch(#"^(?:open|show|bring up|pull up)(?: me)?(?: up)? (?:your |the )?(?:jarvis )?(dashboard|interface|console|main (?:screen|window|interface))$"#) != nil {
            return Action(say: "", note: "opened the JARVIS window") { showConsole?() }
        }
        // --- volume ---
        if let a = volume(t) { return a }

        // --- tabs ---
        if t == "close tab" || t == "close the tab" || t == "close this tab" || t == "close current tab" {
            return Action(say: "Closed.", note: "closed the current Chrome tab") {
                runJXA("const C=Application('Google Chrome');if(C.windows.length)C.windows[0].activeTab.close()")
            }
        }
        if t == "new tab" || t == "open a new tab" || t == "open new tab" {
            return Action(say: "", note: "opened a new Chrome tab") { chrome(["open", "chrome://newtab", "--new"]) }
        }

        // "open chrome and maps"
        if let m = t.firstMatch(#"^(?:open|launch)\s+(?:up\s+)?(.+?)\s+and\s+(?:open\s+(?:up\s+)?)?(.+)$"#),
           let a = resolve(m[0]), let b = resolve(m[1]) {
            return Action(say: "Opening both.", note: "\(a.note), then \(b.note)") { a.run(); b.run() }
        }

        // Compound or contextual requests need real thinking.
        for w in [" and ", " then ", " after ", " this", " that", " it ", " these", " those", " here"]
            where (" " + t + " ").contains(w) { return nil }

        // --- web search ---
        if let q = (t.firstMatch(#"^(?:search youtube for|youtube search for|youtube search)\s+(.+)$"#)
                    ?? t.firstMatch(#"^search (?:for )?(.+) on youtube$"#))?.first, !q.isEmpty {
            let url = "https://www.youtube.com/results?search_query=" + enc(q)
            return Action(say: "Searching YouTube.", note: "opened YouTube search results for \"\(q)\" in Chrome") {
                chrome(["open", url])
            }
        }
        if let m = t.firstMatch(#"^(?:google|search for|search google for|search the web for|search)\s+(.+?)(?:\s+on google)?$"#),
           !m[0].hasPrefix("my "), !m[0].contains(" in my ") {
            let q = m[0]
            let url = "https://www.google.com/search?q=" + enc(q)
            return Action(say: "Searching.", note: "opened a Google search for \"\(q)\" in Chrome") { chrome(["open", url, "--new"]) }
        }

        // --- open app / site ---
        if let m = t.firstMatch(#"^(?:open|launch|start|bring up|pull up|switch to|go to|show me|show)\s+(?:up\s+)?(.+?)(?:\s+app)?$"#) {
            return resolve(m[0])
        }
        return nil
    }

    private static func resolve(_ spoken: String) -> Action? {
        var target = spoken
        for pre in ["the ", "my ", "a "] where target.hasPrefix(pre) { target.removeFirst(pre.count) }
        if let site = website(target) {
            return Action(say: "Opening \(target).", note: "opened \(site) in Chrome (reusing a tab if one was open)") {
                chrome(["open", site])
            }
        }
        if let app = Apps.find(target) {
            return Action(say: "Opening \(app.name).", note: "opened the \(app.name) app") {
                NSWorkspace.shared.openApplication(at: app.url, configuration: {
                    let c = NSWorkspace.OpenConfiguration(); c.activates = true; return c
                }())
            }
        }
        return nil
    }

    // MARK: - Places

    /// "what's around X", "anything to eat near X, 30 miles from here": one lookup and a card, no AI.
    static func placesQuery(_ t: String) -> (args: [String], what: String)? {
        var s = t
        var miles: String?
        if let m = s.firstMatch(#"(\d+)\s*miles?(?:\s+(?:from\s+(?:here|me)|away))?"#) {
            miles = m[0]
            s = s.replacingOccurrences(of: #"\s*(?:(?:that's|which is|about|like)\s+)*\d+\s*miles?(?:\s+(?:from\s+(?:here|me)|away))?"#,
                                       with: "", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: #"^(?:open\s+(?:up\s+)?(?:google\s+)?maps\s+and\s+)?(?:(?:show|tell)\s+me\s+|find\s+(?:me\s+)?)?"#,
                                   with: "", options: .regularExpression)
        let food = #"(?:food|(?:anything|something|somewhere|places?)\s+to\s+eat|restaurants?)"#
        var what: String?, target: String?
        if let m = s.firstMatch(#"^(?:what's|whats|what is|what are the things)\s+(?:around|near|nearby|close to)\s+(.+)$"#) {
            target = m[0]
        } else if let m = s.firstMatch("^(?:is there |are there )?(?:any |some )?(?:anything )?" + food + #"\s+(?:around|near|close to|by)\s+(.+)$"#) {
            what = "restaurants"; target = m[0]
        } else if let m = s.firstMatch(#"^(?:is there |are there )?(?:any |some )?(coffee shops?|coffee|cafes?|gas stations?|hotels?|parks?|indian restaurants?|parking)\s+(?:around|near|close to|by)\s+(.+)$"#) {
            what = m[0]; target = m[1]
        }
        guard var place = target else { return nil }
        if ["me", "here", "us"].contains(place) { place = "here" }
        // "this place", "it", "my hotel": needs the screen or the conversation.
        if (" " + place + " ").range(of: #" (this|that|it|there|my|our|the one) "#, options: .regularExpression) != nil { return nil }
        var args = ["near", place]
        if let what { args += ["--what", what] }
        if let miles { args += ["--miles", miles] }
        return (args, what ?? "places")
    }

    private static func places(_ t: String, original: String) -> Action? {
        guard let q = placesQuery(t) else { return nil }
        return Action(say: "", note: "") {
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: Brain.workDir + "/bin/places")
                p.arguments = q.args
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                try? p.run()
                let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                let lines = text.components(separatedBy: "\n")
                let names = lines.filter { $0.hasPrefix("- ") }.prefix(3).compactMap {
                    $0.components(separatedBy: " | ").dropFirst().first
                }
                let good = p.terminationStatus == 0 && !names.isEmpty && !text.contains("WEAK MATCH")
                let place = lines.first { $0.hasPrefix("PLACE: ") }?.dropFirst(7).components(separatedBy: " | ").first
                let say = good ? "Closest \(q.what == "places" ? "" : q.what + " ")\(place.map { "to \($0)" } ?? "to you"): "
                    + names.joined(separator: ", ") + "." : nil
                DispatchQueue.main.async {
                    report?(say, "looked up places for \"\(original)\" and showed a card. Results:\n\(text.prefix(900))", original)
                }
            }
        }
    }

    // MARK: - Pieces

    static func normalize(_ raw: String) -> String {
        var t = raw.lowercased()
            .replacingOccurrences(of: #"[^\w\s.\-%'/]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let lead = ["hey jarvis ", "jarvis ", "okay ", "ok ", "please ", "can you ", "could you ", "would you ",
                    "will you ", "go ahead and ", "just ", "quickly "]
        var changed = true
        while changed {
            changed = false
            for p in lead where t.hasPrefix(p) { t.removeFirst(p.count); changed = true }
        }
        for s in [" please", " for me", " now", " jarvis", " real quick", " quickly"] where t.hasSuffix(s) {
            t.removeLast(s.count)
        }
        t = t.replacingOccurrences(of: " dot com", with: ".com").replacingOccurrences(of: " dot org", with: ".org")
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }

    private static let sites: [String: String] = [
        "youtube": "youtube.com", "gmail": "mail.google.com", "email": "mail.google.com", "my email": "mail.google.com",
        "google docs": "docs.google.com", "docs": "docs.google.com", "google drive": "drive.google.com",
        "drive": "drive.google.com", "google classroom": "classroom.google.com", "classroom": "classroom.google.com",
        "google calendar": "calendar.google.com", "google sheets": "sheets.google.com", "google slides": "slides.google.com",
        "google": "google.com", "chess": "chess.com", "chess.com": "chess.com", "netflix": "netflix.com",
        "amazon": "amazon.com", "reddit": "reddit.com", "twitter": "x.com", "instagram": "instagram.com",
        "github": "github.com", "wikipedia": "wikipedia.org", "google maps": "maps.google.com", "maps": "maps.google.com",
        "claude": "claude.ai", "chatgpt": "chatgpt.com", "dropbox": "dropbox.com", "slack": "app.slack.com",
        "opencaselist": "opencaselist.com", "open caselist": "opencaselist.com", "tabroom": "tabroom.com",
        "spotify web": "open.spotify.com", "spotify": "open.spotify.com",
        "google sheet": "sheets.google.com", "sheets": "sheets.google.com", "slides": "slides.google.com", "linkedin": "linkedin.com", "canvas": "canvas.instructure.com",
    ]

    /// Always open these in Chrome even if a same-named app/shortcut exists.
    private static let preferWeb: Set<String> = ["google", "youtube", "gmail", "email", "chess", "google docs", "docs",
        "google drive", "drive", "google sheets", "google slides", "classroom", "google classroom", "google calendar"]

    private static func website(_ target: String) -> String? {
        var t = target
        for suf in [" website", " site", " web", " in chrome", " on chrome"] where t.hasSuffix(suf) { t.removeLast(suf.count) }
        if let s = sites[t] {
            // Prefer an installed app with the same name unless it's clearly a website request (e.g. Slack app).
            if target == t, Apps.find(t, exactOnly: true) != nil, !preferWeb.contains(t) { return nil }
            return s
        }
        // Looks like a domain: "chess.com", "nytimes.com/games"
        if t.range(of: #"^[a-z0-9\-]+(\.[a-z0-9\-]+)+(/\S*)?$"#, options: .regularExpression) != nil { return t }
        return nil
    }

    private static func volume(_ t: String) -> Action? {
        func set(_ script: String, _ say: String, _ note: String) -> Action {
            Action(say: say, note: note) { runOSA(script) }
        }
        switch t {
        case "mute", "mute the volume", "mute volume", "mute sound":
            return set("set volume output muted true", "", "muted the volume")
        case "unmute", "unmute the volume", "unmute volume":
            return set("set volume output muted false", "", "unmuted the volume")
        case "volume up", "turn the volume up", "turn volume up", "turn it up", "louder", "turn up the volume":
            return set("set volume output volume ((output volume of (get volume settings)) + 15)", "", "raised the volume")
        case "volume down", "turn the volume down", "turn volume down", "turn it down", "quieter", "turn down the volume":
            return set("set volume output volume ((output volume of (get volume settings)) - 15)", "", "lowered the volume")
        default: break
        }
        if let m = t.firstMatch(#"^(?:set )?(?:the )?volume (?:to )?(\d{1,3})(?: percent|%)?$"#), let n = Int(m[0]) {
            let v = min(100, n)
            return set("set volume output volume \(v)", "Volume \(v).", "set volume to \(v)%")
        }
        return nil
    }

    // MARK: - Running

    private static func enc(_ q: String) -> String {
        q.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? q
    }

    private static func chrome(_ args: [String]) { run(Brain.workDir + "/bin/chrome", args) }
    private static func runOSA(_ s: String) { run("/usr/bin/osascript", ["-e", s]) }
    private static func runJXA(_ s: String) { run("/usr/bin/osascript", ["-l", "JavaScript", "-e", s]) }

    private static func run(_ exe: String, _ args: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }
}

/// Index of installed apps for instant "open X".
enum Apps {
    struct App { let name: String; let url: URL }

    private static let aliases: [String: String] = [
        "chrome": "google chrome", "browser": "google chrome", "the browser": "google chrome", "web browser": "google chrome",
        "settings": "system settings", "system preferences": "system settings", "preferences": "system settings",
        "vs code": "visual studio code", "vscode": "visual studio code", "code": "visual studio code",
        "word": "microsoft word", "excel": "microsoft excel", "powerpoint": "microsoft powerpoint",
        "card mirror": "cardmirror", "cardmirror": "cardmirror", "files": "finder", "app store": "app store",
        "music": "music", "apple music": "music", "messages": "messages", "texts": "messages", "imessage": "messages",
        "calculator": "calculator", "camera": "photo booth", "zoom": "zoom.us", "facetime": "facetime",
    ]

    private static var index: [String: App] = {
        var idx: [String: App] = [:]
        let fm = FileManager.default
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    Brain.home + "/Applications"]
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                let name = String(f.dropLast(4))
                let key = name.lowercased()
                if idx[key] == nil { idx[key] = App(name: name, url: URL(fileURLWithPath: d + "/" + f)) }
            }
        }
        return idx
    }()

    static func find(_ target: String, exactOnly: Bool = false) -> App? {
        let t = target.lowercased()
        if let a = index[t] { return a }
        if let alias = aliases[t], let a = index[alias] { return a }
        if exactOnly { return nil }
        let squashed = t.replacingOccurrences(of: " ", with: "")
        if let a = index.first(where: { $0.key.replacingOccurrences(of: " ", with: "") == squashed })?.value { return a }
        // Unique whole-word match, e.g. "spotify" → "Spotify", "teams" → "Microsoft Teams".
        let hits = index.filter { $0.key.split(separator: " ").contains(Substring(t)) }
        return hits.count == 1 ? hits.first!.value : nil
    }
}

private extension String {
    /// Capture groups of the first match (empty string for groups that didn't participate).
    func firstMatch(_ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (1..<max(m.numberOfRanges, 2)).map { i in
            guard i < m.numberOfRanges, let r = Range(m.range(at: i), in: self) else { return "" }
            return String(self[r])
        }
    }
}
