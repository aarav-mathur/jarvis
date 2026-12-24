import AppKit
import SwiftUI
import Vision

/// A guided walkthrough of a document (or any window with text): for each stop JARVIS scrolls to the passage,
/// frames it, shows a short breakdown and where it sits in the whole, and talks about it. It moves on when the
/// sentence is finished, so picture and voice stay together.

struct TourPlan: Decodable {
    struct Stop: Decodable {
        var find: String            // words from the passage, as written there
        var title: String
        var section: String?
        var points: [String]?       // a few words each, not sentences
        var role: String?           // what it does for the whole
        var say: String
    }
    var title: String
    var thesis: String?
    var app: String?
    var stops: [Stop]
}
/// More stops for the walkthrough already on screen (`tour add`).
struct TourMore: Decodable { var add: [TourPlan.Stop] }

// MARK: - Reading the screen

/// Finds passages in an app's window by reading it (on-device text recognition), and scrolls to them.
/// Works in any app: CardMirror, for one, tells macOS Accessibility nothing about its text.
final class ScreenReader {
    struct Line { let text: [Character]; let rect: CGRect }      // screen coords from the top left
    let pid: pid_t
    private(set) var window = CGRect.zero
    private var windowID: CGWindowID = 0
    private let shot = NSTemporaryDirectory() + "jarvis-tour-\(UUID().uuidString).png"

    init(pid: pid_t) { self.pid = pid }

    static func normalize(_ s: String) -> [Character] { s.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 } }

    private func findWindow() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 300, r.height > 250 {
                window = r
                windowID = w[kCGWindowNumber as String] as? CGWindowID ?? 0
                return true
            }
        }
        return false
    }

    /// Every line of text currently visible in the window.
    func read() -> [Line] {
        guard findWindow() else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(windowID), shot]
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        defer { try? FileManager.default.removeItem(atPath: shot) }
        guard let image = NSImage(contentsOfFile: shot)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first?.string else { return nil }
            let b = o.boundingBox
            return Line(text: ScreenReader.normalize(t),
                        rect: CGRect(x: window.minX + b.minX * window.width, y: window.minY + (1 - b.maxY) * window.height,
                                     width: b.width * window.width, height: b.height * window.height))
        }.sorted { $0.rect.minY < $1.rect.minY }
    }

    private static func trigrams(_ c: [Character]) -> Set<String> {
        c.count < 3 ? [] : Set((0...(c.count - 3)).map { String(c[$0..<$0 + 3]) })
    }

    /// The lines holding this passage, allowing for wrapping and the odd misread letter.
    static func find(_ phrase: String, in lines: [Line], window: CGRect) -> CGRect? {
        let needle = Array(normalize(phrase).prefix(70))
        guard needle.count >= 6 else { return nil }
        let want = trigrams(needle)
        // An outline down the side repeats headings, cut short: only the page itself counts.
        let body = lines.filter { $0.rect.midX > window.minX + window.width * 0.2 }
        var best: (score: Double, rect: CGRect)?
        for (i, first) in body.enumerated() {
            var block = first.text, rect = first.rect, j = i + 1
            while block.count < needle.count + 12, j < body.count, body[j].rect.minY - rect.maxY < first.rect.height * 1.4 {
                block += body[j].text; rect = rect.union(body[j].rect); j += 1
            }
            // The passage must start on this line, not further down the block.
            guard !want.isDisjoint(with: trigrams(Array(first.text))) else { continue }
            let score = Double(want.intersection(trigrams(block)).count) / Double(max(1, want.count))
            let starts = !trigrams(Array(needle.prefix(10))).isDisjoint(with: trigrams(Array(first.text)))
            if score > 0.72 && starts && score > (best?.score ?? 0) + 0.02 { best = (score, rect) }
        }
        return best?.rect
    }

    /// Scroll the window; positive moves further down the document.
    private func scroll(_ points: CGFloat) {
        let at = CGPoint(x: window.midX, y: window.midY)
        CGWarpMouseCursorPosition(at)
        var left = points
        while abs(left) > 1 {
            let step = max(-4000, min(4000, left))
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-step), wheel2: 0, wheel3: 0)
            e?.location = at
            e?.post(tap: .cghidEventTap)
            left -= step
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.35)
    }

    /// Bring a passage to near the top of the window. Cards are visited in order, so it's usually just below;
    /// if not, jump to the start of the document and read down from there.
    func reveal(_ phrase: String, cancelled: () -> Bool) -> (rect: CGRect, lines: [Line])? {
        var lines = read()
        for (jumpToTop, screens) in [(false, 7), (true, 45)] {
            if jumpToTop { scroll(-1_000_000); lines = read() }
            var previous: [Character] = []
            for _ in 0..<screens {
                if cancelled() { return nil }
                if var rect = ScreenReader.find(phrase, in: lines, window: window) {
                    let gap = rect.minY - (window.minY + 130)
                    if abs(gap) > 60 {
                        scroll(gap)
                        lines = read()
                        rect = ScreenReader.find(phrase, in: lines, window: window) ?? rect.offsetBy(dx: 0, dy: -gap)
                    }
                    return (rect, lines)
                }
                let text = lines.flatMap(\.text)
                if text == previous { break }          // the end of the document
                previous = text
                scroll(window.height * 0.6)
                lines = read()
            }
        }
        return nil
    }
}

// MARK: - Model & view

final class TourModel: ObservableObject {
    @Published var plan: TourPlan?
    @Published var index = 0
    @Published var highlight: CGRect?       // the passage, screen coords from the top left
    @Published var panel = CGRect.zero
    @Published var paused = false
}

struct TourView: View {
    @ObservedObject var model: TourModel
    static let width: CGFloat = 330

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let plan = model.plan, plan.stops.indices.contains(model.index) {
                if let h = model.highlight?.insetBy(dx: -10, dy: -7) {
                    Bracket(cut: 12).stroke(JarvisColors.cyan, lineWidth: 2.5)
                        .background(Bracket(cut: 12).fill(JarvisColors.cyan.opacity(0.07)))
                        .frame(width: h.width, height: h.height).position(x: h.midX, y: h.midY)
                        .shadow(color: JarvisColors.cyan, radius: 9)
                    link(from: h)
                }
                breakdown(plan)
                    .frame(width: Self.width)
                    .offset(x: model.panel.minX, y: model.panel.minY)
            }
        }
        .ignoresSafeArea()
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.index)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.highlight)
    }

    /// The connector from the framed passage to its breakdown.
    private func link(from h: CGRect) -> some View {
        let toRight = model.panel.midX > h.midX
        let a = CGPoint(x: toRight ? h.maxX : h.minX, y: h.minY + min(18, h.height / 2))
        let b = CGPoint(x: toRight ? model.panel.minX : model.panel.maxX, y: model.panel.minY + 90)
        return Path { p in
            p.move(to: a)
            p.addLine(to: CGPoint(x: (a.x + b.x) / 2, y: a.y))
            p.addLine(to: CGPoint(x: (a.x + b.x) / 2, y: b.y))
            p.addLine(to: b)
        }
        .stroke(JarvisColors.cyan.opacity(0.8), style: StrokeStyle(lineWidth: 1.3, dash: [6, 4]))
    }

    private func label(_ s: String, _ color: Color = JarvisColors.cyan) -> some View {
        Text(s.uppercased()).font(JarvisFont.head(8)).tracking(1.6).foregroundStyle(color)
    }

    private func box<C: View>(_ accent: Color, lit: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        content().padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(Bracket().fill(Color(red: 0.0, green: 0.05, blue: 0.1).opacity(0.95)))
            .overlay(Bracket().stroke(accent.opacity(lit ? 1 : 0.5), lineWidth: lit ? 1.4 : 0.8))
            .shadow(color: accent.opacity(lit ? 0.5 : 0.15), radius: lit ? 9 : 3)
    }

    private func arrow() -> some View {
        Image(systemName: "arrow.down").font(.system(size: 11, weight: .bold)).foregroundStyle(JarvisColors.cyan)
            .frame(maxWidth: .infinity)
    }

    private func breakdown(_ plan: TourPlan) -> some View {
        let stop = plan.stops[model.index]
        var sections: [String] = []
        for s in plan.stops { if let n = s.section, !sections.contains(n) { sections.append(n) } }
        return VStack(alignment: .leading, spacing: 5) {
            box(JarvisColors.cyan) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(plan.title.uppercased()).font(JarvisFont.head(11)).tracking(1.2).foregroundStyle(.white).lineLimit(1)
                        Spacer(minLength: 4)
                        label(model.paused ? "PAUSED" : "\(model.index + 1) / \(plan.stops.count)",
                              model.paused ? .orange : JarvisColors.mint)
                    }
                    if let t = plan.thesis { Text(t).font(JarvisFont.body(12.5)).foregroundStyle(.white.opacity(0.7)).lineLimit(2) }
                    HStack(spacing: 3) {                          // one tick per card
                        ForEach(plan.stops.indices, id: \.self) { i in
                            Capsule().fill(i == model.index ? JarvisColors.mint : JarvisColors.cyan.opacity(i < model.index ? 0.7 : 0.18))
                                .frame(height: i == model.index ? 6 : 3)
                        }
                    }
                    if !sections.isEmpty {                        // the shape of the case, current part lit
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(sections.enumerated()), id: \.offset) { n, name in
                                let here = name == stop.section
                                HStack(spacing: 6) {
                                    Image(systemName: here ? "diamond.fill" : "diamond").font(.system(size: 7))
                                        .foregroundStyle(here ? JarvisColors.mint : JarvisColors.cyan.opacity(0.5))
                                    Text(name).font(JarvisFont.body(12.5, here ? .bold : .medium))
                                        .foregroundStyle(.white.opacity(here ? 1 : 0.5)).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            arrow()
            box(JarvisColors.mint, lit: true) {
                VStack(alignment: .leading, spacing: 5) {
                    label(stop.section ?? "Card", JarvisColors.mint)
                    Text(stop.title).font(JarvisFont.body(17, .bold)).foregroundStyle(.white).lineLimit(3)
                    ForEach(Array((stop.points ?? []).prefix(4).enumerated()), id: \.offset) { _, p in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("▸").font(JarvisFont.body(12)).foregroundStyle(JarvisColors.cyan)
                            Text(p).font(JarvisFont.body(14)).foregroundStyle(.white.opacity(0.9)).lineLimit(2)
                        }
                    }
                }
            }
            if let role = stop.role {
                arrow()
                box(JarvisColors.blue) {
                    VStack(alignment: .leading, spacing: 3) {
                        label("What it does for the case")
                        Text(role).font(JarvisFont.body(14, .semibold)).foregroundStyle(.white).lineLimit(3)
                    }
                }
            }
        }
    }
}

// MARK: - Running a walkthrough

final class TourGuide {
    private let model = TourModel()
    private let window: NSPanel
    private var poll: Timer?
    private var follow: Timer?
    private var advance: Timer?
    private var reader: ScreenReader?
    private var passage: CGRect?          // where the current card's tag is
    private var following: CGRect?        // and the next one, if it's in view
    private var looking = false
    private var app: NSRunningApplication?
    private var generation = 0
    private let inbox = NSHomeDirectory() + "/.jarvis/tours"
    private let work = DispatchQueue(label: "jarvis.tour")

    var say: (String) -> Bool = { _ in false }     // false = not speaking, so move on by time
    var onStart: () -> Void = {}
    var log: (String) -> Void = { _ in }

    var active: Bool { model.plan != nil }
    var running: Bool { active && !model.paused }
    var summary: String? {
        guard let p = model.plan, p.stops.indices.contains(model.index) else { return nil }
        return "A walkthrough of \"\(p.title)\" is on screen, \(model.paused ? "paused" : "running") at card \(model.index + 1) of "
            + "\(p.stops.count): \"\(p.stops[model.index].title)\". The user can say \"continue\", \"next\" or \"go back\"."
    }

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.canHide = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.contentView = NSHostingView(rootView: TourView(model: model))
    }

    /// Watch for plans written by the `tour` tool.
    func start() {
        try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        poll = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, let names = try? FileManager.default.contentsOfDirectory(atPath: self.inbox) else { return }
            for name in names.sorted(by: { $0.drop(while: \.isLetter) < $1.drop(while: \.isLetter) }) where name.hasSuffix(".json") {
                let path = self.inbox + "/" + name
                let data = FileManager.default.contents(atPath: path)
                try? FileManager.default.removeItem(atPath: path)
                guard let data else { continue }
                if data.count > 20 { try? data.write(to: URL(fileURLWithPath: self.inbox + "/last-" + (name.hasPrefix("add") ? "add" : "plan") + ".txt")) }
                if let more = try? JSONDecoder().decode(TourMore.self, from: data) { self.append(more.add) }
                else if let plan = try? JSONDecoder().decode(TourPlan.self, from: data), !plan.stops.isEmpty { self.begin(plan) }
                else { self.end() }
            }
        }
    }

    private func begin(_ plan: TourPlan) {
        end()
        let named = plan.app.flatMap { n in NSWorkspace.shared.runningApplications.first { $0.localizedName?.lowercased() == n.lowercased() } }
        guard let target = named ?? NSWorkspace.shared.frontmostApplication else { return }
        app = target
        target.activate()
        model.plan = plan
        onStart()
        reader = ScreenReader(pid: target.processIdentifier)
        log("tour: \(plan.stops.count) stops in \(target.localizedName ?? "?")")
        model.panel = Stage.corner(size: CGSize(width: TourView.width, height: 520), avoid: [])
        show(0)
        follow = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in self?.track() }
    }

    private func append(_ stops: [TourPlan.Stop]) {
        guard model.plan != nil else { return }
        let waiting = finished
        model.plan?.stops += stops
        log("tour: added \(stops.count) stops")
        if waiting && !model.paused { next() }
    }
    /// The last stop has been talked through (more may still be on the way).
    private var finished = false

    private func show(_ i: Int) {
        guard let plan = model.plan, let reader, plan.stops.indices.contains(i) else { return }
        advance?.invalidate()
        finished = false
        generation += 1
        let gen = generation
        model.index = i
        model.paused = false
        model.highlight = nil
        passage = nil
        looking = true
        app?.activate()
        let stop = plan.stops[i]
        let next = plan.stops.indices.contains(i + 1) ? plan.stops[i + 1].find : nil
        work.asyncAfter(deadline: .now() + 0.15) {
            let found = reader.reveal(stop.find) { DispatchQueue.main.sync { gen != self.generation } }
            let after = found.flatMap { f in next.flatMap { ScreenReader.find($0, in: f.lines, window: reader.window) } }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.looking = false
                self.passage = found?.rect
                self.following = after
                if found == nil { self.log("tour: couldn't find card \(i + 1) on screen") }
                self.place()
                if found != nil { self.log("tour: card \(i + 1)/\(self.model.plan?.stops.count ?? 0) framed, panel x=\(Int(self.model.panel.minX))") }
                if !self.model.paused && !self.say(stop.say) { self.wait(7) }
            }
        }
    }

    /// Keep the frame on the passage if you scroll, and hide it all while another app is in front.
    private func track() {
        guard model.plan != nil, let app, let reader else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            window.orderOut(nil); return
        }
        window.orderFrontRegardless()
        guard !looking, let plan = model.plan else { return }
        looking = true
        let gen = generation, i = model.index
        let find = plan.stops[i].find
        let next = plan.stops.indices.contains(i + 1) ? plan.stops[i + 1].find : nil
        work.async {
            let lines = reader.read()
            let now = ScreenReader.find(find, in: lines, window: reader.window)
            let after = next.flatMap { ScreenReader.find($0, in: lines, window: reader.window) }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.looking = false
                self.passage = now
                self.following = after
                self.place()
            }
        }
    }

    private func place() {
        guard model.plan != nil, let reader else { return }
        let win = reader.window
        var card: CGRect?
        if let tag = passage {
            // The card runs from its tag to the next one, or a fair way down.
            var bottom = min(win.maxY - 12, tag.maxY + 240)
            if let next = following, next.minY > tag.maxY { bottom = min(next.minY - 8, win.maxY - 12) }
            // The frame spans the text column.
            card = CGRect(x: tag.minX, y: tag.minY, width: max(tag.width, win.maxX - 24 - tag.minX), height: max(tag.height, bottom - tag.minY))
                .intersection(win)
        }
        if let c = card, let old = model.highlight, abs(c.minY - old.minY) < 5, abs(c.minX - old.minX) < 5,
           abs(c.height - old.height) < 12 {} else if model.highlight != card { model.highlight = card }
        let size = CGSize(width: TourView.width, height: 520)
        // Room to the left of the text (CardMirror's outline)? Sit there, covering none of it.
        let gutter = card.flatMap { c -> CGRect? in
            c.minX - win.minX >= size.width - 4 ? CGRect(x: max(Stage.bounds.minX, c.minX - size.width - 12),
                                                        y: max(win.minY + 110, Stage.bounds.minY), width: size.width, height: size.height) : nil
        }
        let spot = gutter ?? card.flatMap { c in
            Stage.beside(CGRect(x: c.minX, y: Stage.bounds.minY + 20, width: c.width, height: Stage.bounds.height - 40),
                         size: size, gap: 34)
        } ?? CGRect(x: Stage.bounds.maxX - size.width - 6, y: Stage.bounds.minY + 14, width: size.width, height: size.height)
        let placed = CGRect(x: spot.minX, y: max(spot.minY, Stage.bounds.minY + 14), width: size.width, height: size.height)
        if card != nil || model.panel == .zero { if model.panel != placed { model.panel = placed } }
        window.setFrame(Stage.screen.frame, display: true)
        window.orderFrontRegardless()
    }

    private func wait(_ seconds: TimeInterval) {
        advance?.invalidate()
        advance = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.next() }
    }

    /// The voice finished a sentence.
    func voiceFinished() { if running { wait(0.5) } }

    func next() {
        guard let plan = model.plan else { return }
        if model.index + 1 < plan.stops.count { show(model.index + 1) }
        else {
            // Done: leave the last card up a while (longer than it takes to add more).
            finished = true
            advance?.invalidate()
            advance = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in self?.end() }
        }
    }

    func back() { show(max(0, model.index - 1)) }
    func resume() { show(model.index) }

    /// You spoke: hold here. Goes away if nothing more happens.
    func pause() {
        guard active, !model.paused else { return }
        generation += 1
        model.paused = true
        advance?.invalidate()
        advance = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in self?.end() }
    }

    func end() {
        generation += 1
        advance?.invalidate(); follow?.invalidate()
        model.plan = nil
        model.highlight = nil
        reader = nil; passage = nil; following = nil
        window.orderOut(nil)
    }
}
