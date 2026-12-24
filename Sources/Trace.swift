import AppKit
import SwiftUI

/// The live "what I'm doing" display: your request → each step, with what it's reading → the answer.
/// Drawn from the tool calls Claude actually makes, not from anything it says about them.

// MARK: - Fonts

/// Orbitron for headings, Rajdhani for text (`brew install --cask font-orbitron font-rajdhani`); DIN if missing.
enum JarvisFont {
    private static func font(_ family: String, _ size: CGFloat, _ weight: Font.Weight) -> Font {
        let name = NSFontManager.shared.availableFontFamilies.contains(family) ? family : "DIN Alternate"
        return Font.custom(name, size: size).weight(weight)
    }
    static func head(_ size: CGFloat) -> Font { font("Orbitron", size, .bold) }
    static func body(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font { font("Rajdhani", size, weight) }
}

// MARK: - Step (one tool call, in words)

struct TraceStep: Identifiable {
    enum State { case running, done, failed }
    let id: String
    var kind: String          // WEB, MAPS, FILE …
    var icon: String          // SF Symbol
    var title: String         // what it's doing
    var source = ""           // what it's using
    var result = ""           // a line of what came back
    var state = State.running

    private static func match(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    static func host(_ url: String) -> String? {
        guard let h = URL(string: url)?.host?.lowercased() else { return nil }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// Web sites named in a tool's input or output.
    static func hosts(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"https?://[^\s"'<>)\]\\]+"#) else { return [] }
        var out: [String] = []
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range, in: text), let h = host(String(text[r])), !out.contains(h) else { continue }
            out.append(h)
        }
        return out
    }

    /// nil = plumbing that isn't worth showing.
    static func from(id: String, name: String, input: [String: Any]) -> TraceStep? {
        func text(_ k: String) -> String { input[k] as? String ?? "" }
        func step(_ kind: String, _ icon: String, _ title: String, _ source: String = "") -> TraceStep {
            TraceStep(id: id, kind: kind, icon: icon, title: title, source: source)
        }
        switch name {
        case "ToolSearch", "TodoWrite": return nil
        case "WebSearch": return step("SEARCH", "magnifyingglass", "Searching the web", "“\(text("query"))”")
        case "WebFetch": return step("WEB", "globe", "Reading a page", host(text("url")) ?? text("url"))
        case "Skill": return step("SKILL", "book.closed", "Using your playbook", text("skill"))
        case "Task", "Agent": return step("AGENT", "person.2", "Sending a helper", text("description"))
        case "Read":
            let file = (text("file_path") as NSString).lastPathComponent
            return file.hasSuffix(".png") ? step("SCREEN", "eye", "Looking at the screen", "screenshot")
                                          : step("FILE", "doc.text", "Reading a file", file)
        case "Write", "Edit":
            return step("FILE", "square.and.pencil", "Writing a file", (text("file_path") as NSString).lastPathComponent)
        case "Grep", "Glob": return step("FILES", "folder", "Searching files", text("pattern"))
        case "Bash": return shell(id: id, command: text("command"), description: text("description"))
        default:
            guard name.hasPrefix("mcp__") else { return step("TOOL", "gearshape", name) }
            let parts = name.components(separatedBy: "__")
            let service = (parts.count > 1 ? parts[1] : name)
                .replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ")
            return step("LINK", "link", (parts.last ?? "").replacingOccurrences(of: "_", with: " ").capitalized, service)
        }
    }

    private static func shell(id: String, command c: String, description d: String) -> TraceStep {
        func step(_ kind: String, _ icon: String, _ fallback: String, _ source: String) -> TraceStep {
            TraceStep(id: id, kind: kind, icon: icon, title: d.isEmpty ? fallback : d, source: source)
        }
        let start = #"(?:^|[;&|]\s*|\n)\s*"#
        func uses(_ tool: String) -> Bool { c.range(of: start + tool + #"\b"#, options: .regularExpression) != nil }

        if uses("places") {
            let place = match(c, #"places near (?:"([^"]+)"|'([^']+)')"#) ?? match(c, #"places near (\S+)"#) ?? "here"
            return step("MAPS", "map", "Looking around", "Apple Maps · \(place)")
        }
        if let q = match(c, #"google\.com/search\?q=([^"'\s&]+)"#) {
            let plain = q.replacingOccurrences(of: "+", with: " ")
            return step("SEARCH", "magnifyingglass", "Searching Google", "“\(plain.removingPercentEncoding ?? plain)”")
        }
        if uses("chrome") {
            if c.contains("chrome shot") { return step("SCREEN", "eye", "Looking at Chrome", "screenshot") }
            if let site = hosts(in: c).first { return step("WEB", "globe", "Opening a page", site) }
            let verb = match(c, #"chrome (\w+)"#) ?? "read"
            let acting = ["click", "type", "key", "scroll", "highlight"].contains(verb)
            return step("CHROME", acting ? "cursorarrow.rays" : "doc.text.magnifyingglass",
                        acting ? "Working the page" : "Reading the page", "Chrome · current tab")
        }
        if uses("hud") { return step("DISPLAY", "rectangle.on.rectangle", "Building your display", "teaching screen") }
        if uses("screencapture") { return step("SCREEN", "eye", "Looking at the screen", "screenshot") }
        if uses("osascript") {
            let app = match(c, #"[Aa]pplication(?: id)?[\s(]+["']([^"']+)["']"#) ?? "macOS"
            return step("APP", "macwindow", "Controlling an app", app)
        }
        if let app = match(c, #"open -a ["']?([^"';&|\n]+)"#) { return step("APP", "macwindow", "Opening an app", app) }
        if uses("mdfind") || uses("find") || uses("ls") { return step("FILES", "folder", "Finding files", "this Mac") }
        if uses("mark") { return step("POINT", "arrow.up.right", "Showing you on screen", "drawing on your screen") }
        if uses("card") { return step("DISPLAY", "rectangle.on.rectangle", "Putting it on screen", "result card") }
        if uses("cliclick") { return step("INPUT", "cursorarrow", "Moving the mouse", "this Mac") }
        return step("SYSTEM", "terminal", "Working on your Mac", "this Mac")
    }

    /// The first readable line of what a tool returned.
    static func snippet(_ output: String) -> String {
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count > 3, line != "shown", let first = line.first, !"{[<#\"=-".contains(first) else { continue }
            return String(line.prefix(90))
        }
        return ""
    }
}

// MARK: - Model

final class TraceModel: ObservableObject {
    @Published var shown = false
    @Published var status = "PROCESSING"
    @Published var request = ""
    @Published var context = ""
    @Published var steps: [TraceStep] = []
    @Published var sources: [String] = []
    @Published var answer = ""
    @Published var working = false
    @Published var compact = false        // little room: header, current step, result
}

// MARK: - Views

/// A box with two corners cut, the HUD way.
struct Bracket: Shape {
    var cut: CGFloat = 10
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + cut, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cut))
        p.addLine(to: CGPoint(x: r.maxX - cut, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + cut))
        p.closeSubpath()
        return p
    }
}

private struct Boxed<Content: View>: View {
    var accent: Color
    var lit = false
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, 11).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Bracket().fill(Color(red: 0.0, green: 0.05, blue: 0.1).opacity(0.92)))
            .overlay(Bracket().stroke(accent.opacity(lit ? 1 : 0.45), lineWidth: lit ? 1.4 : 0.8))
            .shadow(color: accent.opacity(lit ? 0.55 : 0.15), radius: lit ? 8 : 3)
    }
}

/// Line and arrowhead between two boxes; a pulse runs down it while that step is in progress.
private struct Arrow: View {
    var live: Bool
    var body: some View {
        TimelineView(.animation(paused: !live)) { ctx in
            Canvas { g, size in
                let x: CGFloat = 22, end = size.height - 1
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: end))
                line.move(to: CGPoint(x: x - 4, y: end - 5)); line.addLine(to: CGPoint(x: x, y: end))
                line.addLine(to: CGPoint(x: x + 4, y: end - 5))
                g.stroke(line, with: .color(JarvisColors.cyan.opacity(0.75)), lineWidth: 1.2)
                if live {
                    let y = CGFloat(ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8) * end
                    g.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(.white))
                }
            }
        }
        .frame(height: 16)
    }
}

struct TraceView: View {
    @ObservedObject var model: TraceModel
    static let width: CGFloat = 320
    private var visibleSteps: Int { model.compact ? 1 : 4 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !model.request.isEmpty && !model.compact {
                Boxed(accent: JarvisColors.mint) {
                    VStack(alignment: .leading, spacing: 2) {
                        label("YOU ASKED", JarvisColors.mint)
                        Text(model.request).font(JarvisFont.body(15, .semibold)).foregroundStyle(.white).lineLimit(3)
                        if !model.context.isEmpty {
                            Text("Looking at: \(model.context)").font(JarvisFont.body(11.5))
                                .foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                        }
                    }
                }
                .padding(.top, 6)
            }
            let hidden = max(0, model.steps.count - visibleSteps)
            if hidden > 0 && !model.compact {
                Arrow(live: false)
                label("+ \(hidden) EARLIER STEP\(hidden == 1 ? "" : "S")", JarvisColors.cyan.opacity(0.6)).padding(.leading, 14)
            }
            ForEach(model.steps.suffix(visibleSteps)) { step in
                Arrow(live: step.state == .running)
                box(step)
            }
            if !model.answer.isEmpty {
                Arrow(live: false)
                Boxed(accent: JarvisColors.cyan, lit: true) {
                    VStack(alignment: .leading, spacing: 3) {
                        label(model.working ? "UPDATE" : "RESULT", JarvisColors.cyan)
                        Text(model.answer).font(JarvisFont.body(13.5)).foregroundStyle(.white).lineLimit(model.compact ? 2 : 5)
                    }
                }
            }
            if !model.sources.isEmpty && !model.compact { sourceChips.padding(.top, 8) }
        }
        .frame(width: Self.width)
        .padding(14)
        .opacity(model.shown ? 1 : 0)
        .offset(x: model.shown ? 0 : -60)
    }

    private var header: some View {
        Boxed(accent: JarvisColors.cyan, lit: model.working) {
            HStack(spacing: 10) {
                OrbIcon(busy: model.working, audio: .none, level: 0).frame(width: 22, height: 22)
                Text("J.A.R.V.I.S").font(JarvisFont.head(13)).tracking(2.5).foregroundStyle(.white)
                Spacer(minLength: 0)
                Text(model.status).font(JarvisFont.head(8.5)).tracking(1.6)
                    .foregroundStyle(model.status == "HALTED" || model.status == "FAULT" ? .orange : JarvisColors.cyan)
            }
        }
    }

    private func label(_ s: String, _ color: Color) -> some View {
        Text(s).font(JarvisFont.head(7.5)).tracking(1.8).foregroundStyle(color)
    }

    private func box(_ step: TraceStep) -> some View {
        let accent = step.state == .failed ? Color.orange : (step.state == .running ? JarvisColors.cyan : JarvisColors.blue)
        return Boxed(accent: accent, lit: step.state == .running) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: step.icon).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JarvisColors.gradient).frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    label(step.kind, accent == JarvisColors.blue ? JarvisColors.cyan.opacity(0.8) : accent)
                    Text(step.title).font(JarvisFont.body(13.5, .semibold)).foregroundStyle(.white).lineLimit(2)
                    if !step.source.isEmpty {
                        Text("◂ \(step.source)").font(JarvisFont.body(12)).foregroundStyle(JarvisColors.mint).lineLimit(1)
                    }
                    if !step.result.isEmpty {
                        Text(step.result).font(JarvisFont.body(11.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                switch step.state {
                case .running: Ellipsis()
                case .done: Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(JarvisColors.mint)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
        }
    }

    private var sourceChips: some View {
        VStack(alignment: .leading, spacing: 4) {
            label("SOURCES IN USE", JarvisColors.mint)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 5, alignment: .leading)],
                      alignment: .leading, spacing: 5) {
                ForEach(model.sources.suffix(6), id: \.self) { s in
                    Text(s).font(JarvisFont.body(11.5, .semibold)).foregroundStyle(.white).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Bracket(cut: 5).fill(Color(red: 0.0, green: 0.12, blue: 0.18).opacity(0.92)))
                        .overlay(Bracket(cut: 5).stroke(JarvisColors.mint.opacity(0.6), lineWidth: 0.7))
                }
            }
        }
    }
}

// MARK: - Window

/// Sits beside whatever you're working in, and shrinks out of the way when there's no room. Clicks pass through.
final class TracePanel: NSPanel {
    private let model = TraceModel()
    private var expiry: Timer?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        canHide = false
        ignoresMouseEvents = true
        sharingType = .none                       // keep it out of screenshots where macOS honours that
        contentView = NSHostingView(rootView: TraceView(model: model).frame(maxHeight: .infinity, alignment: .top))
    }

    /// Beside the thing being pointed at, else beside the front window; compact if neither leaves room.
    func reposition() {
        let anchor = Stage.focus.map { f in Stage.note.map { f.union($0) } ?? f } ?? Stage.frontWindow()
        let width = TraceView.width + 28
        var compact = false
        var spot: CGRect?
        if let anchor {
            spot = Stage.beside(anchor, size: CGSize(width: width, height: 600), gap: 2)
            if spot == nil {
                compact = true
                let small = CGSize(width: width, height: 260)
                spot = Stage.beside(anchor, size: small, gap: 2) ?? Stage.corner(size: small, avoid: [Stage.focus ?? anchor])
            }
        }
        // A window filling the screen with nothing marked in it: stay small in a bottom corner.
        let target = spot ?? CGRect(x: Stage.bounds.minX, y: Stage.bounds.minY, width: width, height: 600)
        if model.compact != compact { withAnimation { model.compact = compact } }
        let frame = Stage.cocoa(target)
        if frame != self.frame { setFrame(frame, display: true, animate: isVisible && model.shown) }
    }
    var occupied: CGRect? {
        guard isVisible, model.shown else { return nil }
        let f = frame
        return CGRect(x: f.minX, y: Stage.screen.frame.maxY - f.maxY, width: f.width, height: model.compact ? f.height : min(f.height, 600))
    }
    override var canBecomeKey: Bool { false }

    private func present() {
        expiry?.invalidate()
        reposition()
        orderFrontRegardless()
        if !model.shown {
            DispatchQueue.main.async { withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { self.model.shown = true } }
        }
    }

    private func change(_ body: () -> Void) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85), body)
    }

    /// A new request.
    func begin(_ request: String, context: String = "") {
        change {
            model.request = request
            model.context = context
            model.steps = []
            model.sources = []
            model.answer = ""
            model.working = true
            model.status = "PROCESSING"
        }
        present()
    }

    /// Something said while it's already working.
    func amend(_ request: String) {
        add(TraceStep(id: UUID().uuidString, kind: "YOU ADDED", icon: "waveform", title: request, state: .done))
    }

    func add(_ step: TraceStep, sources: [String] = []) {
        change {
            model.steps.append(step)
            model.working = true
            model.status = "PROCESSING"
        }
        cite(sources)
        present()
    }

    func finishStep(_ id: String, output: String, failed: Bool) {
        guard let i = model.steps.firstIndex(where: { $0.id == id }) else { return }
        let step = model.steps[i]
        change {
            model.steps[i].state = failed ? .failed : .done
            // Only what's worth reading: a page, a file or a place list. Searches show their sites instead.
            if output.contains("doesn't want to proceed") {
                model.steps[i].result = "Interrupted by what you said next"
            } else if ["WEB", "CHROME", "FILE", "FILES", "MAPS"].contains(step.kind) {
                model.steps[i].result = TraceStep.snippet(output)
            }
        }
        // Where the information came from: the sites in what was read or searched.
        if !failed && ["WEB", "SEARCH", "CHROME"].contains(step.kind) {
            cite(Array(TraceStep.hosts(in: String(output.prefix(3000))).filter { $0 != "google.com" }.prefix(3)))
        }
    }

    private func cite(_ new: [String]) {
        let fresh = new.filter { !model.sources.contains($0) }
        if !fresh.isEmpty { change { model.sources += fresh } }
    }

    func say(_ text: String) { change { model.answer = text } }

    func finish(_ status: String = "COMPLETE", after seconds: TimeInterval = 14) {
        guard model.shown || isVisible else { return }
        change {
            model.working = false
            model.status = status
            for i in model.steps.indices where model.steps[i].state == .running {
                model.steps[i].state = status == "COMPLETE" ? .done : .failed
            }
        }
        expiry?.invalidate()
        expiry = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.dismiss() }
    }

    func dismiss() {
        expiry?.invalidate()
        withAnimation(.easeIn(duration: 0.25)) { model.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.model.shown else { return }
            self.orderOut(nil)
        }
    }
}
