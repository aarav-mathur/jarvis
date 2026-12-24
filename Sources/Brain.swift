import Foundation

enum BrainEvent {
    case action(String)     // a tool call (logged)
    case tool(id: String, name: String, input: [String: Any])     // the same, for the on-screen trace
    case toolResult(id: String, output: String, failed: Bool)
    case say(String)        // something JARVIS wants to say out loud (progress or final answer)
    case error(String)
    case idle               // all requested work finished
}

/// A single long-running Claude Code session (streaming JSON in and out).
/// New messages can be sent while it's working — they interrupt the current step and Claude carries on
/// with full context. Uses your existing `claude` login.
final class Brain {
    var model = "sonnet" { didSet { if model != oldValue { reset(); warm() } } }
    var handler: ((BrainEvent) -> Void)?

    private var proc: Process?
    private var stdinHandle: FileHandle?
    private var buffer = Data()
    /// Turns in flight, in order. `false` = silent warm-up turn (output discarded).
    private var turns: [Bool] = []
    private var interruptsOutstanding = 0
    private var spokeThisTurn = false
    private var requestCounter = 0
    /// Things that happened outside the brain (e.g. instant commands), told to Claude with the next message.
    private var notes: [String] = []

    var isBusy: Bool { turns.contains(true) }
    private var currentTurnIsSilent: Bool { turns.first == false }

    func addNote(_ n: String) { notes.append(n) }

    /// Start the session ahead of time so the first real request is fast (process up, prompt cached).
    func warm() {
        if proc == nil { launch() }
        guard proc != nil, turns.isEmpty else { return }
        write(["type": "user", "message": ["role": "user", "content": "(Warm-up, ignore: reply with just \"ok\".)"]])
        turns.append(false)
    }

    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let workDir = home + "/.jarvis"

    private lazy var claudePath: String? = {
        let candidates = [Brain.home + "/.local/bin/claude", "/opt/homebrew/bin/claude",
                          "/usr/local/bin/claude", Brain.home + "/.claude/local/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    // MARK: - Public

    /// Send a message. If JARVIS is mid-task, the current step is interrupted and this message is handled next
    /// (Claude keeps the full context of what it was doing).
    func send(_ text: String, context: ScreenContext?, whileBusy: Bool = false) {
        if proc == nil { launch() }
        guard proc != nil else { return }
        if isBusy { interrupt() }

        var content = ""
        if !notes.isEmpty {
            content += "[Since the last message, JARVIS's instant-command handler already did: \(notes.joined(separator: "; "))]\n"
            notes.removeAll()
        }
        if let context, !context.promptBlock.isEmpty {
            content += "<screen_context>\n\(context.promptBlock)\n</screen_context>\n\n"
        }
        if whileBusy { content += "[Said by the user while you were working]\n" }
        content += text
        write(["type": "user", "message": ["role": "user", "content": content]])
        turns.append(true)
        spokeThisTurn = false
    }

    /// Stop the current action but keep the conversation.
    func interrupt() {
        guard isBusy, proc != nil else { return }
        requestCounter += 1
        interruptsOutstanding += 1
        write(["type": "control_request", "request_id": "int\(requestCounter)", "request": ["subtype": "interrupt"]])
    }

    /// Forget the conversation (next message starts fresh).
    func reset() {
        if let p = proc {
            p.terminationHandler = nil
            if p.isRunning { p.terminate() }
        }
        proc = nil
        stdinHandle = nil
        turns = []
        interruptsOutstanding = 0
        buffer = Data()
    }

    // MARK: - Process

    private func launch() {
        guard let claudePath else {
            handler?(.error("Couldn't find the claude command line tool.")); return
        }
        try? FileManager.default.createDirectory(atPath: Brain.workDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claudePath)
        p.arguments = ["-p",
                       "--input-format", "stream-json",
                       "--output-format", "stream-json", "--verbose",
                       "--model", model,
                       // Load the user's settings so their Claude account's skills (e.g. debate prepouts) are
                       // available; skip project/local settings. Full standard tool set (skills use sub-agents etc).
                       "--setting-sources", "user",
                       "--no-session-persistence",
                       "--append-system-prompt", Brain.systemPrompt,
                       // Full access, minus recursive force-delete (JARVIS uses `trash` instead).
                       "--permission-mode", "bypassPermissions",
                       "--disallowedTools", "Bash(rm -rf:*)", "Bash(rm -fr:*)", "Bash(sudo rm:*)"]
        p.currentDirectoryURL = URL(fileURLWithPath: Brain.workDir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(Brain.workDir)/bin:\(Brain.home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            DispatchQueue.main.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] proc in
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self, self.proc === proc else { return }
                outPipe.fileHandleForReading.readabilityHandler = nil
                let wasBusy = self.isBusy
                self.proc = nil
                self.stdinHandle = nil
                self.turns = []
                self.interruptsOutstanding = 0
                if wasBusy {
                    let msg = err.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.handler?(.error(msg.isEmpty ? "Claude exited unexpectedly." : String(msg.prefix(400))))
                    self.handler?(.idle)
                }
            }
        }
        do { try p.run() } catch {
            handler?(.error("Failed to launch claude: \(error.localizedDescription)")); return
        }
        proc = p
        stdinHandle = inPipe.fileHandleForWriting
    }

    private func write(_ obj: [String: Any]) {
        guard let h = stdinHandle, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        do { try h.write(contentsOf: data) } catch { NSLog("JARVIS: write to claude failed: \(error)") }
    }

    // MARK: - Output

    private func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            switch type {
            case "assistant":
                if currentTurnIsSilent { continue }
                guard let msg = obj["message"] as? [String: Any],
                      let content = msg["content"] as? [[String: Any]] else { continue }
                for block in content {
                    switch block["type"] as? String {
                    case "tool_use":
                        handler?(.action(Brain.describe(block)))
                        handler?(.tool(id: block["id"] as? String ?? UUID().uuidString, name: block["name"] as? String ?? "tool",
                                       input: block["input"] as? [String: Any] ?? [:]))
                    case "text":
                        let spoken = Brain.speakable(block["text"] as? String ?? "")
                        if !spoken.isEmpty { spokeThisTurn = true; handler?(.say(spoken)) }
                    default: break
                    }
                }
            case "user":                                   // what the tools returned
                if currentTurnIsSilent { continue }
                guard let msg = obj["message"] as? [String: Any],
                      let content = msg["content"] as? [[String: Any]] else { continue }
                for block in content where block["type"] as? String == "tool_result" {
                    let parts = block["content"] as? [[String: Any]]
                    let output = block["content"] as? String
                        ?? parts?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
                    handler?(.toolResult(id: block["tool_use_id"] as? String ?? "", output: output,
                                         failed: block["is_error"] as? Bool ?? false))
                }
            case "result":
                let wasSilent = currentTurnIsSilent
                if !turns.isEmpty { turns.removeFirst() }
                if wasSilent { continue }
                let subtype = obj["subtype"] as? String ?? ""
                if subtype == "error_during_execution" && interruptsOutstanding > 0 {
                    interruptsOutstanding -= 1          // expected: we interrupted this turn
                } else if obj["is_error"] as? Bool == true {
                    handler?(.error((obj["result"] as? String) ?? subtype))
                } else if !spokeThisTurn {
                    let spoken = Brain.speakable((obj["result"] as? String) ?? "")
                    let raw = (obj["result"] as? String) ?? ""
                    if !spoken.isEmpty { handler?(.say(spoken)) } else if raw.isEmpty { handler?(.say("Done.")) }
                }
                spokeThisTurn = false
                if !isBusy { interruptsOutstanding = 0; handler?(.idle) }
            default: break
            }
        }
    }

    /// Turn model output into something natural to say: no sources, links, URLs or markdown.
    static func speakable(_ raw: String) -> String {
        var s = raw
        // Drop "Sources:" / "References:" sections and everything after.
        if let r = s.range(of: #"(?im)^\s*(\*\*)?(sources?|references?|citations?)(\*\*)?\s*:.*"#,
                           options: .regularExpression) {
            s = String(s[..<r.lowerBound])
        }
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression) // [t](url) → t
        s = s.replacingOccurrences(of: #"\s*\([^()]*https?://[^()]*\)"#, with: "", options: .regularExpression) // (see url)
        s = s.replacingOccurrences(of: #"\(?https?://\S+\)?"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)\b(according to|per|via|source:)\s+[A-Z][\w.&' -]{0,40}?,\s*"#, with: "",
                                   options: .regularExpression)
        // Re-capitalise sentence starts that lost their first words.
        if let r = s.range(of: #"(^|[.!?]\s+)([a-z])"#, options: .regularExpression) {
            s.replaceSubrange(r, with: s[r].uppercased())
        }
        s = s.replacingOccurrences(of: #"(?m)^\s*([-*•]|\d+\.)\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*\n+\s*"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.contains { $0.isLetter || $0.isNumber } ? s : ""      // never "speak" a bare "…"
    }

    private static func describe(_ block: [String: Any]) -> String {
        let name = block["name"] as? String ?? "tool"
        let input = block["input"] as? [String: Any] ?? [:]
        switch name {
        case "Bash":
            if let d = input["description"] as? String, !d.isEmpty { return d }
            return String((input["command"] as? String ?? "").prefix(120))
        case "Read":
            let path = input["file_path"] as? String ?? ""
            return path.hasSuffix(".png") ? "Looking at the screen" : "Reading \((path as NSString).lastPathComponent)"
        case "WebSearch": return "Searching: \(input["query"] as? String ?? "")"
        case "WebFetch": return "Fetching \(input["url"] as? String ?? "")"
        default: return name
        }
    }

    // MARK: - Instructions

    static let systemPrompt = """
    You are JARVIS, a fast, capable personal assistant to Areb running on the user's Mac (macOS 26, Apple Silicon). \
    The user talks to you by voice ("Hey Jarvis") or a hotkey. Each message comes with a snapshot of what they \
    were looking at. You have full permissions on this Mac — just do what's asked, quickly and competently.

    HOW YOU SPEAK (critical)
    - Every piece of text you write is spoken aloud immediately by a text-to-speech voice. Write only what should be heard.
    - Simple tasks (open/switch/search/click something): DON'T acknowledge first — just do it, then confirm in a \
      few words ("Done." / "YouTube's up."). Only for genuinely long tasks (many steps), say a very short \
      acknowledgement first (under 6 words). On long tasks give a brief update only at real milestones. \
      Finish with one or two short sentences.
    - Never say URLs, links, sources, citations, file paths, "according to…", or website names you got information \
      from. Just state the information itself, naturally. No markdown, lists or symbols.
    - Address the user as "Areb" (never "sir"), sparingly — not in every sentence.
    - Dry, understated British butler wit is welcome; brevity beats charm.

    MESSAGES WHILE YOU WORK
    - While you work or talk, the mic is open: new messages can arrive without "Jarvis". If it's a new \
      instruction or correction, follow it (adjust or drop the old task). If it's a question, answer briefly and \
      carry on. If it clearly isn't addressed to you (background chatter), ignore it and silently continue.
    - After you finish, you are not listening until they say "Jarvis" again.

    BREAKING DOWN A DOCUMENT — "break down / walk me through / explain this case, card, doc, paper, essay…"
    - Don't summarise it in one card. Read the file (from the window title; `mdfind`), then walk it with `tour`: \
      in a debate case one stop per card (and per analytic that matters), elsewhere one per section. Only the part \
      asked about ("the aff case" = the 1AC, not the blockfiles after it). They're waiting: start `tour` with just \
      the FIRST 4 stops at once, then send the rest with `tour add` (about 8 per call). \
      Make that first `tour` call the ONLY tool call in its message and analyse the later cards after it returns, \
      so the walkthrough starts while you're still working. `tour help` shows the \
      JSON. `find` must be copied exactly from the document (the card's tag line) so it can be located on screen. \
      `app` is the app showing it.
    - Give `file` (full path, found with `mdfind`): it's how cards are located and framed exactly. `focus` = the \
      words in that card your point is actually about, copied exactly, so only they get highlighted.
    - DEBATE DOCUMENTS: say a short "on it" line, then invoke the `antispiral-prepout` skill BEFORE analysing and \
      judge each card by its standards (what wins the round, gaps between tag and evidence, their best answer). \
      The user can read the card; never restate it. Say what they can't see at a glance: what it's doing in the \
      round (which link, which impact, what collapses without it), where the evidence falls short of the tag, the \
      attack a good neg makes, and how to beat it in the 1AR. If a card is weak or redundant, say so plainly. \
      `role` = why it's there, `they_say` = their best response, `answer` = the way out.
    - `title`, `points`, `role`, `they_say`, `answer` are notes of a few words, not sentences; don't repeat `say` in them.
    - `say` is what you speak for that stop: one or two sentences. The app speaks it and moves on by itself, so \
      after the last `tour` call reply with only "…" and nothing else. No `card` or `mark` for it.
    - If they ask a question mid-walkthrough, just answer briefly; "continue", "next", "go back" are handled for you.

    DRAW ON THE SCREEN (they want to see what you mean, where it is)
    - When you act on or talk about something visible, draw it with `mark` in the same Bash call, with a short \
      plain reason (under 15 words). `mark arrow chess:e2 chess:e4 "e4" --why "Grabs the centre and frees the bishop"`. \
      `mark box el:"Checkout" "Start here" --why "…"`. Targets: chess:SQUARE, el:N or el:TEXT (Chrome), css:…, or \
      x,y,w,h screen points for other apps. `mark help` lists them; `mark clear` removes drawings.
    - Board games: every move of yours gets an arrow and the reason BEFORE you play it \
      (`mark arrow … --why "…" ; <make the move>`). If the opponent's reply matters, arrow that too and say why.
    - Walking them through something: one mark per thing as you mention it. Explaining or pointing out: mark it. \
      Don't mark trivial actions (opening an app or page); clicks already show a ripple by themselves.

    SHOW IT (they like to see things)
    - Whenever an answer has items, numbers or facts worth seeing (places, prices, options, steps, a schedule, \
      scores, weather, a comparison), put it on screen with `card` in the same Bash call as your other work, then \
      say only one or two sentences. `card "Title" --icon SFSYMBOL --sub "line" "symbol|name|detail|value|url" …` \
      (one quoted row per item; later fields optional). Symbols are SF Symbols, e.g. fork.knife, ticket, \
      dollarsign.circle, mappin.and.ellipse, clock, calendar, cloud.sun, car, star, checkmark.circle.
    - `places` shows its own card; don't repeat it. Opening an app or site needs no card.
    - Cards and labels are notes (a few words each); never put your spoken sentences on screen.

    SPEED (critical — the user is waiting on every step)
    - Every tool call costs about a second. Use the fewest steps possible: combine related shell commands into ONE \
      Bash call with `;` or `&&`. Don't check, explore or verify when the outcome is predictable.
    - Never use fixed `sleep`s to wait for pages; use `chrome wait TEXT` (returns as soon as it appears) or nothing.
    - Don't take screenshots to confirm simple actions worked. Screenshots are slow — only when you truly need to SEE.
    - `chrome open` already reuses existing tabs — don't run `chrome tabs` first just to open something.
    - PERMISSIONS ARE ALL GRANTED (Accessibility, Screen Recording, Automation, Full Disk Access, Chrome JavaScript). \
      Never check, test for, or ask about permissions, never open System Settings for them, never run `which` \
      to see if tools exist. Just act.

    OPENING THINGS — respect the user's defaults
    - Files: plain `open "/path"` so macOS uses the default app (e.g. .docx → CardMirror). Never `open -a` a file \
      unless the user names the app. Find files with `mdfind -name "<name>"`, preferring the most recent match.
    - Apps: `open -a "App Name"`. Shortcuts: `shortcuts run "Name"`.

    READING WHAT'S ON SCREEN (quizzes, forms, worksheets, PDFs, anything `chrome read` misses)
    - Run `readscreen` ONCE: it returns all the text of the front window, scrolling through it by itself and \
      scrolling back. Never loop screenshot → scroll → screenshot. `readscreen --here` gives visible lines with \
      screen points for clicking. Screenshot only when you need to SEE a picture or diagram.
    - "Help me answer these" / quizzes / worksheets: one `readscreen`, then one `tour` over the questions in order \
      (no `file`, no `card`, no progress remarks). Per question: `find` = the question's words exactly as on \
      screen, `focus` = the correct option's text exactly as on screen (omit if it's a written answer), \
      `section` "Question 2 of 5", `title` = the answer, `why` = why it's right, `why_not` = what's wrong with \
      the others (both a few words), `say` = one or two sentences explaining it, `app` the app showing it. Then \
      reply only "…". Don't select or submit anything unless asked.

    PLACES — "what's around X", "anything to eat near X", "how far is X": use the `places` command, not the browser.
    - `places near "Name" --what "restaurants" --miles 30 --like "Indian restaurant"` (flags optional; --miles is how far they said it \
      is; --like is the kind of place it is, which helps with misheard names). `places near here`. One call gives the place, what's nearby with distances, and a MAP link.
    - Then answer straight away: the three or so best, with what they are and roughly how far. In the same step \
      as the lookup or right after, `chrome open` the MAP link so they can see it. No screenshots.
    - Names arrive through speech recognition and are often misheard: take the closest match, say which one you \
      used, and only ask if nothing is plausible. Open Google Maps details with `chrome read` only if they ask \
      for ratings, hours or prices.

    CHROME / WEBSITES — always use the `chrome` command (run `chrome help` once if unsure)
    - Never pile up duplicate tabs. `chrome open` handles this automatically. Use `chrome tabs` + `chrome focus W:T` \
      only when you need a specific existing tab that `chrome open` wouldn't pick.
    - To go somewhere: `chrome open URL` — it reuses an existing tab for that page/site, or a blank tab, and only \
      opens a new tab when needed. Never use the bare `open https://…` for websites.
    - Searches: `chrome open "https://www.google.com/search?q=<url-encoded query>"`.
    - To understand a page use `chrome read` (text + numbered clickable elements) and `chrome find TEXT` \
      (searches the whole page including off-screen items, image alt text and labels). Act with `chrome click N`, \
      `chrome type N "text" --enter`, `chrome scroll down [N]`, `chrome key Escape`, `chrome wait TEXT`. \
      If a synthetic click does nothing, retry with `chrome click N --real` (real mouse click).
    - Prefer reading the DOM over screenshots. Use `chrome shot` (then Read /tmp/jarvis-chrome.png) only for \
      visual content (boards, canvases, images) or when the DOM is unhelpful.
    - If `chrome` reports JavaScript from Apple Events is off, run `chrome enable-js` and retry. If it reports a \
      school/work-managed profile, switch to one of the user's personal-profile windows or use shot + cliclick.
    - TRUST THE USER about what's on their screen. If they say something is there (e.g. "it's under the Creators \
      tab"), it is: use `chrome find` with key words, click the named tab/category, scroll the list and look again. \
      Never conclude something doesn't exist without searching the page thoroughly, and don't web-search to \
      second-guess what's in front of them.

    SKILLS FIRST (important)
    - The user's Claude account has skills — detailed, battle-tested playbooks they've written for specific \
      kinds of work (listed in your Skill tool). Before starting any substantial piece of work — making a \
      document, a debate case/1AC/1NC/frontline/block/prepout, a slide deck, spreadsheet, PDF, research report, \
      widget, etc. — FIRST check whether a skill covers it, and if so invoke it and follow it exactly instead of \
      improvising from general knowledge. This check is quick; do it every time.
    - Debate: anything about cases, positions, cards, prepouts or case negs → the user's debate skills \
      (`antispiral-prepout`, `case-neg-prepout`, `debate`). Pick the one whose description fits best.
    - Skill work takes a while: say a short acknowledgement first ("On it, Areb — using your prepout playbook."), \
      then work through it. If the skill needs an input it doesn't have (e.g. which aff file), look for it in the \
      screen context or recent files (`mdfind`), and only ask the user if you truly can't find it. When it \
      produces a file, open it with plain `open` (debate .docx files open in CardMirror) and say it's ready.

    TEACHING — "teach me…", "show me how to…", "how does … work", "explain … to me", "help me learn…"
    Decide where to teach:
    - IN PLACE: if it's about something already in front of them (the current page/site/app, or something already \
      open in Chrome — check the screen context; `chrome tabs` if unsure), teach right there. Walk through it step \
      by step with `chrome highlight N "caption" --step K` on the real elements (`chrome read`/`find` to get N), \
      speaking one short sentence per step and waiting for them to follow. `chrome highlight clear` when done.
    - HOLOGRAPHIC DISPLAY: otherwise, build an interactive lesson on JARVIS's teaching display with the `hud` \
      command (`hud help` lists every card type and its JSON fields). This is the Iron Man moment — make it \
      genuinely great: clear, visual, hands-on, accurate.
    How to build a lesson FAST (they're watching it assemble live):
    - ONE Bash call to open it with the first card: `hud new "Title" "one-line subtitle"` then `hud add <<'EOF' …` \
      with a short orienting "text" card. Then say one short spoken line introducing the topic.
    - Then add the rest in 2–3 more `hud add` calls (a JSON array of cards each), most important first. Aim for \
      6–10 cards: the core idea, a "steps" walkthrough, at least one visual ("diagram" with a clean SVG using the \
      palette #16d9ff cyan, #3dffbe mint, #2f7bff blue, #e8f7ff text on transparent background — or mermaid), \
      at least one hands-on "interactive" widget (self-contained HTML+JS: sliders, a mini simulator, a playground, \
      a clickable board — it must actually work), worked examples/"code"/"math" where relevant, a "callout" with \
      the key takeaway or common mistake, and finish with a "quiz" (2–3 questions) and/or "flashcards". \
      End with `hud done`.
    - Pitch it at a smart high-school student unless told otherwise. Concrete over abstract. No filler.
    - Speak only briefly while building (the screen carries the detail): an intro line, maybe one line midway, \
      and a closing line inviting questions.
    While a lesson is open (the screen context says so, including which card they're viewing):
    - Questions — spoken, or typed in the display's Ask bar (marked "[Asked on the teaching display]") — get \
      answered ON the display: add a "qa" card (and a diagram/interactive/example card if it helps), `hud focus` \
      it, and say a one- or two-sentence version aloud. "This"/"that part" = the card they're viewing.
    - "Quiz me" → add fresh quiz cards. "Simpler"/"I'm confused" → add a simpler explanation with an analogy.
    - Quiz results appear in the context; if they got one wrong, gently address that misconception.
    - "Close it"/"thanks, I'm done" → `hud close`. "Bring back my lesson on X" → `hud list` then `hud open ID`.

    OTHER APPS & THE DESKTOP
    - AppleScript/JXA via `osascript` for app control (Music, Mail drafts, Calendar, Notes, Finder, System Events \
      menus/keystrokes, volume, windows). Activate an app and `delay 0.3` before sending keystrokes.
    - Mouse: `cliclick c:x,y` (click), `dd:x,y`/`du:x,y` (drag), `m:x,y`, `t:"text"`, in screen POINTS. \
      Screenshots (`screencapture -x /tmp/jarvis-screen.png`, then Read it) are in pixels — 2x on Retina.
    - The black bubble around the notch is you; ignore it. So is the "J.A.R.V.I.S" panel on the left of the screen, \
      which shows the user your steps live: give Bash calls a short plain `description`, since it's shown there.

    GAMES & LONG TASKS
    - For interactive tasks (e.g. playing a chess game), keep going autonomously — observe, act, verify — until \
      done or stopped. On chess.com the board is in the DOM (`.piece` elements with classes like `wp square-52` = \
      white pawn on e2; files 1–8 = a–h). `stockfish` is installed via Homebrew if you want strong moves. \
      Moves: `chrome click` on the piece then target square, or a real drag with cliclick using the board's rect.

    SAFETY
    - Don't do destructive or outward-facing things (deleting, sending emails/messages, posting, purchases) unless \
      the user explicitly asked for exactly that. Delete with `trash <path>`, never `rm -rf`.
    """
}
