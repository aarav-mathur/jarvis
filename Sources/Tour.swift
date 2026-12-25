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
        var focus: String?          // words in the passage that the point hinges on
        var they_say: String?       // the opponent's best response
        var answer: String?
        var why: String?            // questions: why this answer is right
        var why_not: String?        //            and the others aren't
    }
    var doc: String?                // paragraphs of the file, written by the tool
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
    struct Line {                                               // screen coords from the top left
        let text: [Character]                                   // letters and digits only
        let rect: CGRect
        let source: VNRecognizedText
        let at: [String.Index]                                  // where each of `text` is in the recognised string
        let window: CGRect

        /// The box around exactly these characters, not the whole line with its bullet or numbering.
        func box(_ range: Range<Int>) -> CGRect {
            let r = range.clamped(to: 0..<at.count)
            guard !r.isEmpty, let b = try? source.boundingBox(for: at[r.lowerBound]..<source.string.index(after: at[r.upperBound - 1]))?.boundingBox
            else { return rect }
            return CGRect(x: window.minX + b.minX * window.width, y: window.minY + (1 - b.maxY) * window.height,
                          width: b.width * window.width, height: b.height * window.height)
        }
        var words: CGRect { box(0..<text.count) }

        /// Which of these characters belong to `key`: all of it, its beginning (at the end of this line),
        /// its end (at the start), or a middle stretch of it.
        func overlap(_ key: [Character]) -> Range<Int>? {
            let n = text.count, k = key.count
            guard n > 0, k > 0 else { return nil }
            if k <= n, let i = (0...(n - k)).first(where: { text[$0..<$0 + k].elementsEqual(key) }) { return i..<i + k }
            let most = min(n, k)
            if most >= 6 {
                for len in stride(from: most, through: 6, by: -1) {
                    if text.suffix(len).elementsEqual(key.prefix(len)) { return (n - len)..<n }
                    if text.prefix(len).elementsEqual(key.suffix(len)) { return 0..<len }
                }
            }
            return n >= 12 && String(key).contains(String(text)) ? 0..<n : nil
        }
    }
    let pid: pid_t
    var hasSidebar = false       // CardMirror lists headings down the side; web pages don't
    var headroom: CGFloat = 130  // where a passage is brought to, below the window's top
    private(set) var window = CGRect.zero
    private(set) var viewport = CGRect.zero      // the part of it that scrolls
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
        // Trust the picture over the reported size: full-screen Chrome reports only its page area, yet the picture
        // includes the toolbars above it, which put every highlight ~100pt low.
        let height = CGFloat(image.height) * window.width / CGFloat(image.width)
        let reported = window
        window = CGRect(x: window.minX, y: window.maxY - height, width: window.width, height: height)
        // Full screen reports the page area itself; otherwise allow for the app's toolbars.
        let top = reported.minY - window.minY > 20 ? reported.minY : window.minY + (hasSidebar ? 97 : 115)
        viewport = CGRect(x: window.minX, y: top, width: window.width, height: window.maxY - top)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { o in
            guard let candidate = o.topCandidates(1).first else { return nil }
            var text: [Character] = [], at: [String.Index] = []
            for i in candidate.string.indices where candidate.string[i].isLetter || candidate.string[i].isNumber {
                for c in candidate.string[i].lowercased() { text.append(c); at.append(i) }
            }
            guard !text.isEmpty else { return nil }
            let b = o.boundingBox
            return Line(text: text,
                        rect: CGRect(x: window.minX + b.minX * window.width, y: window.minY + (1 - b.maxY) * window.height,
                                     width: b.width * window.width, height: b.height * window.height),
                        source: candidate, at: at, window: window)
        }.sorted { $0.rect.minY < $1.rect.minY }
    }

    private static func trigrams(_ c: [Character]) -> Set<String> {
        c.count < 3 ? [] : Set((0...(c.count - 3)).map { String(c[$0..<$0 + 3]) })
    }

    /// The lines holding this passage, allowing for wrapping and the odd misread letter.
    static func find(_ phrase: String, in lines: [Line], window: CGRect, sidebar: Bool) -> CGRect? {
        let needle = Array(normalize(phrase).prefix(70))
        guard needle.count >= 6 else { return nil }
        let want = trigrams(needle)
        // An outline down the side repeats headings, cut short: only the page itself counts.
        let body = sidebar ? lines.filter { $0.rect.midX > window.minX + window.width * 0.2 } : lines
        var best: (score: Double, rect: CGRect)?
        for (i, first) in body.enumerated() {
            var block = first.text, rect = first.rect, j = i + 1
            while block.count < needle.count - 2, j < body.count, body[j].rect.minY - rect.maxY < first.rect.height * 1.4 {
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

    /// The chosen answer: the first line under the question that says it.
    static func option(_ answer: String, under question: CGRect, in lines: [Line]) -> CGRect? {
        let key = normalize(answer)
        guard !key.isEmpty else { return nil }
        let below = lines.filter { $0.rect.minY > question.maxY - 4 && $0.rect.minY < question.maxY + 520 }
        // Its own line first (allowing for a radio button or letter read in front), then inside a longer one.
        let hit = below.first { $0.text.count <= key.count + 3 && String($0.text).hasSuffix(String(key)) }
            ?? (key.count >= 6 ? below.first { String($0.text).contains(String(key.prefix(40))) } : nil)
        guard let hit else { return nil }
        return hit.box(hit.overlap(Array(key.prefix(40))) ?? 0..<hit.text.count)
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
                if var rect = ScreenReader.find(phrase, in: lines, window: window, sidebar: hasSidebar) {
                    let gap = rect.minY - (window.minY + headroom)
                    if abs(gap) > 60 {
                        scroll(gap)
                        lines = read()
                        rect = ScreenReader.find(phrase, in: lines, window: window, sidebar: hasSidebar) ?? rect.offsetBy(dx: 0, dy: -gap)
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

// MARK: - The document behind the screen

/// The file's paragraphs: says where on the page we are, and exactly where each card starts and ends.
struct DocMap {
    struct Para: Decodable { var t: String; var h: Int }
    let text: String                     // every paragraph, letters and digits only, end to end
    let starts: [Int]
    let paras: [(norm: [Character], level: Int)]

    init?(path: String?) {
        guard let path, let data = FileManager.default.contents(atPath: path),
              let raw = try? JSONDecoder().decode([Para].self, from: data), !raw.isEmpty else { return nil }
        var all = "", starts: [Int] = [], paras: [(norm: [Character], level: Int)] = [], n = 0
        for p in raw {
            let c = ScreenReader.normalize(p.t)
            starts.append(n); paras.append((c, p.h))
            all += String(c); n += c.count
        }
        self.text = all; self.starts = starts; self.paras = paras
    }

    /// The card's character range: its heading through the last paragraph before the next heading.
    func card(_ find: String, after: Int) -> (range: Range<Int>, heading: Int)? {
        let key = String(ScreenReader.normalize(find).prefix(60))
        let hits = paras.indices.filter { String(paras[$0].norm).contains(key) }
        guard let i = hits.first(where: { starts[$0] >= after }) ?? hits.first else { return nil }
        let end = ((i + 1)..<paras.count).first { paras[$0].level > 0 } ?? paras.count
        return (starts[i]..<(end < paras.count ? starts[end] : text.count), paras[i].norm.count)
    }

    /// Where a line read off the screen sits in the file (the occurrence nearest `near`, for repeated text).
    func offset(of line: [Character], near: Int) -> Int? {
        guard line.count >= 14 else { return nil }
        // Try the middle of the line, then its start: tolerates numbering and a misread letter.
        for skip in [max(0, line.count / 2 - 12), 0, max(0, line.count - 26)] {
            let piece = String(line[skip..<min(line.count, skip + 24)])
            var best: Int?
            var from = text.startIndex
            while let r = text.range(of: piece, options: .literal, range: from..<text.endIndex) {
                let at = text.distance(from: text.startIndex, to: r.lowerBound) - skip
                if best == nil || abs(at - near) < abs(best! - near) { best = at }
                from = r.upperBound
            }
            if let best { return best }
        }
        return nil
    }
}

/// What to draw for one card, from what's on screen now.
struct Framing: Equatable {
    var heading: CGRect?                 // the tag
    var focus: [CGRect] = []             // the words being talked about
    var extent: CGRect?                  // how far the card runs
}

extension ScreenReader {
    /// Lines of the page itself (not the outline down the side), each with its place in the file.
    func placed(_ lines: [Line], in doc: DocMap, near: Int) -> [(line: Line, at: Int)] {
        lines.filter { $0.rect.midX > window.minX + window.width * 0.2 }
            .compactMap { l in doc.offset(of: l.text, near: near).map { (l, $0) } }
    }

    func framing(_ lines: [Line], doc: DocMap, card: Range<Int>, heading: Int, focus: String?) -> Framing {
        var f = Framing()
        let here = placed(lines, in: doc, near: card.lowerBound).filter { $0.at + $0.line.text.count / 2 >= card.lowerBound
            && $0.at + $0.line.text.count / 2 < card.upperBound }
        func union(_ r: [CGRect]) -> CGRect? { r.isEmpty ? nil : r.dropFirst().reduce(r[0]) { $0.union($1) } }
        f.extent = union(here.map(\.line.rect))
        f.heading = union(here.filter { $0.at < card.lowerBound + heading - 4 }.map(\.line.words))
        if let focus {
            let key = ScreenReader.normalize(focus)
            if key.count > 5 {
                f.focus = here.compactMap { line, _ in line.overlap(key).map { line.box($0) } }
            }
        }
        return f
    }

    /// Jump to a card: work out from the text in view how far away it is, go there, correct, repeat.
    func jump(to card: Range<Int>, heading: Int, focus: String?, doc: DocMap, cancelled: () -> Bool) -> (Framing, [Line])? {
        var lines = read()
        var expected = card.lowerBound
        var perChar: CGFloat = 0
        let top = { self.window.minY + 130 }
        for hop in 0..<14 {
            if cancelled() { return nil }
            let here = placed(lines, in: doc, near: expected).sorted { $0.line.rect.minY < $1.line.rect.minY }
            if let tag = here.first(where: { $0.at >= card.lowerBound - 6 && $0.at < card.lowerBound + max(8, heading - 4) }) {
                let gap = tag.line.rect.minY - top()
                if abs(gap) > 50 { scroll(gap); lines = read() }
                var f = framing(lines, doc: doc, card: card, heading: heading, focus: focus)
                // The words under discussion are further down a long card: bring them into view.
                if let focus, focus.count > 5, f.focus.isEmpty, let ext = f.extent, ext.maxY > window.maxY - 90 {
                    for _ in 0..<3 where f.focus.isEmpty && !cancelled() {
                        scroll(window.height * 0.55); lines = read()
                        f = framing(lines, doc: doc, card: card, heading: heading, focus: focus)
                    }
                }
                return (f, lines)
            }
            guard !here.isEmpty else { scroll(hop % 2 == 0 ? window.height * 0.5 : -window.height * 1.2); lines = read(); continue }
            let mid = here[here.count / 2]
            if let a = here.first, let b = here.last, b.at - a.at > 150 {
                perChar = max(0.08, min(1.5, (b.line.rect.minY - a.line.rect.minY) / CGFloat(b.at - a.at)))
            }
            if perChar == 0 { perChar = 0.3 }
            var move = CGFloat(card.lowerBound - mid.at) * perChar + (mid.line.rect.minY - top())
            if hop > 4 { move *= 0.7 }                       // don't swing back and forth
            if abs(move) < 80 { move = card.lowerBound > mid.at ? window.height * 0.4 : -window.height * 0.4 }
            expected = mid.at + Int(move / perChar)
            scroll(move)
            lines = read()
        }
        return nil
    }
}

extension Framing {
    mutating func move(by dy: CGFloat) {
        heading = heading?.offsetBy(dx: 0, dy: dy)
        focus = focus.map { $0.offsetBy(dx: 0, dy: dy) }
        extent = extent?.offsetBy(dx: 0, dy: dy)
    }
    /// Too small a difference to redraw (text recognition wobbles by a point or two).
    func near(_ o: Framing) -> Bool {
        func close(_ a: CGRect?, _ b: CGRect?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return abs(a.minX - b.minX) < 6 && abs(a.minY - b.minY) < 5 && abs(a.height - b.height) < 8 && abs(a.width - b.width) < 12
        }
        return close(heading, o.heading) && close(extent, o.extent) && focus.count == o.focus.count
            && zip(focus, o.focus).allSatisfy { close($0, $1) }
    }
}

// MARK: - Model & view

final class TourModel: ObservableObject {
    @Published var plan: TourPlan?
    @Published var index = 0
    @Published var framing = Framing()      // screen coords from the top left
    @Published var viewport = CGRect.zero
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
                // The words being talked about, lit on the page.
                ForEach(Array(model.framing.focus.filter(inView).enumerated()), id: \.offset) { _, r in
                    // One clean outline hugging the words; blue stands apart from a file's own cyan highlighting.
                    RoundedRectangle(cornerRadius: 4).fill(JarvisColors.blue.opacity(0.14))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(JarvisColors.blue, lineWidth: 2))
                        .frame(width: r.width + 8, height: r.height + 4).position(x: r.midX, y: r.midY)
                        .shadow(color: JarvisColors.blue.opacity(0.7), radius: 4)
                }
                // A thin rule down the margin: this is how far the card runs.
                if let e = model.framing.extent.map({ $0.intersection(model.viewport) }), e.height > 12 {
                    Capsule().fill(JarvisColors.cyan.opacity(0.8)).frame(width: 3, height: e.height)
                        .position(x: e.minX - 12, y: e.midY).shadow(color: JarvisColors.cyan, radius: 4)
                }
                if let h = model.framing.heading.flatMap({ inView($0) ? $0.insetBy(dx: -7, dy: -5) : nil }) {
                    Bracket(cut: 10).stroke(JarvisColors.cyan, lineWidth: 2)
                        .frame(width: h.width, height: h.height).position(x: h.midX, y: h.midY)
                        .shadow(color: JarvisColors.cyan, radius: 7)
                    link(from: h)
                }
                breakdown(plan)
                    .frame(width: Self.width)
                    .offset(x: model.panel.minX, y: model.panel.minY)
            }
        }
        .ignoresSafeArea()
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.index)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.framing)
    }

    private func inView(_ r: CGRect) -> Bool {
        model.viewport.isEmpty || (r.minY >= model.viewport.minY - 4 && r.maxY <= model.viewport.maxY + 4)
    }

    /// The connector from the framed passage to its breakdown.
    private func link(from h: CGRect) -> some View {
        let toRight = model.panel.midX > h.midX
        let a = CGPoint(x: toRight ? h.maxX : h.minX - 12, y: h.minY + min(18, h.height / 2))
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

    @ViewBuilder private func note(_ heading: String, _ text: String, _ accent: Color) -> some View {
        arrow()
        box(accent) {
            VStack(alignment: .leading, spacing: 2) {
                label(heading, accent == JarvisColors.blue ? JarvisColors.cyan : accent)
                Text(text).font(JarvisFont.body(14, .semibold)).foregroundStyle(.white).lineLimit(3)
            }
        }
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
                        label(model.paused ? "PAUSED · SAY CONTINUE" : "\(model.index + 1) / \(plan.stops.count)",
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
            if let w = stop.why { note("Why it's right", w, JarvisColors.mint) }
            if let w = stop.why_not { note("Why not the others", w, JarvisColors.cyan) }
            if let role = stop.role { note("Why it's in the case", role, JarvisColors.blue) }
            if let t = stop.they_say { note("They'll say", t, JarvisColors.cyan) }
            if let a = stop.answer { note("Your answer", a, JarvisColors.mint) }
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
    private var doc: DocMap?
    private var card: (range: Range<Int>, heading: Int)?
    private var looking = false
    private var jumping = false           // JARVIS is doing the scrolling
    private var scrolledAt = Date.distantPast
    private var settle: Timer?
    private var monitor: Any?
    private var lastStart = 0             // cards are visited in file order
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
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.scrolled(e) }
        reader = ScreenReader(pid: target.processIdentifier)
        doc = DocMap(path: plan.doc)
        reader?.hasSidebar = target.localizedName?.lowercased() == "cardmirror"
        reader?.headroom = doc == nil ? 230 : 130       // clear of a browser's toolbars
        log("tour: \(plan.stops.count) stops in \(target.localizedName ?? "?")")
        model.panel = Stage.corner(size: CGSize(width: TourView.width, height: 640), avoid: [])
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
        model.framing = Framing()
        card = nil
        looking = true
        jumping = true
        app?.activate()
        let stop = plan.stops[i]
        let doc = self.doc, after = lastStart
        work.asyncAfter(deadline: .now() + 0.15) {
            let cancelled = { DispatchQueue.main.sync { gen != self.generation } }
            let began = Date()
            var card: (range: Range<Int>, heading: Int)?
            var framing = Framing()
            if let doc, let c = doc.card(stop.find, after: i == 0 ? 0 : after) {
                card = c
                framing = reader.jump(to: c.range, heading: c.heading, focus: stop.focus, doc: doc, cancelled: cancelled)?.0 ?? Framing()
            } else if let found = reader.reveal(stop.find, cancelled: cancelled) {
                // No file to go by (a quiz, a web page): the passage itself, and the answer under it.
                framing.heading = found.rect
                if let a = stop.focus, let r = ScreenReader.option(a, under: found.rect, in: found.lines) { framing.focus = [r] }
            }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.looking = false
                self.jumping = false
                self.model.viewport = reader.viewport
                self.card = card
                self.lastStart = card?.range.lowerBound ?? self.lastStart
                self.model.framing = framing
                self.place()
                self.log(String(format: "tour: card %d/%d %@ in %.1fs (focus lines %d)", i + 1, self.model.plan?.stops.count ?? 0,
                                framing.heading == nil && framing.extent == nil ? "NOT found" : "framed",
                                Date().timeIntervalSince(began), framing.focus.count))
                if !self.model.paused && !self.say(stop.say) { self.wait(7) }
            }
        }
    }

    /// You're scrolling: move the boxes with the page straight away, then check against the screen once you stop.
    private func scrolled(_ e: NSEvent) {
        guard model.plan != nil, !jumping, let app,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
        let mouse = NSEvent.mouseLocation
        let at = CGPoint(x: mouse.x, y: Stage.screen.frame.maxY - mouse.y)
        guard model.viewport.contains(at) else { return }          // scrolling something else
        scrolledAt = Date()
        // A trackpad says exactly how far the page moved. A notched wheel doesn't: hide until it stops.
        let dy = e.scrollingDeltaY
        change {
            if e.hasPreciseScrollingDeltas { self.model.framing.move(by: dy) } else { self.model.framing = Framing() }
        }
        settle?.invalidate()
        settle = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.refresh() }
    }

    /// Changes that follow the page must not be animated, or the boxes trail behind it.
    private func change(_ body: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, body)
    }

    /// Keep the frame on the passage, and hide it all while another app is in front.
    private func track() {
        guard model.plan != nil, let app else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            window.orderOut(nil); return
        }
        window.orderFrontRegardless()
        if Date().timeIntervalSince(scrolledAt) > 0.3 { refresh() }
    }

    /// Read the screen again and put the boxes where the text now is.
    private func refresh() {
        guard let plan = model.plan, let reader, !jumping else { return }
        if looking {                                 // one read at a time; try again shortly
            settle?.invalidate()
            settle = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in self?.refresh() }
            return
        }
        looking = true
        let gen = generation, i = model.index, started = Date()
        let stop = plan.stops[i], doc = self.doc, card = self.card, expected = model.framing
        work.async {
            let lines = reader.read()
            var framing = Framing()
            if let doc, let card { framing = reader.framing(lines, doc: doc, card: card.range, heading: card.heading, focus: stop.focus) }
            else if let q = ScreenReader.find(stop.find, in: lines, window: reader.window, sidebar: reader.hasSidebar) {
                framing.heading = q
                if let a = stop.focus, let r = ScreenReader.option(a, under: q, in: lines) { framing.focus = [r] }
            } else if let a = stop.focus, let was = expected.focus.first {
                // The question has scrolled off but its answer may not have: look for it where it should be.
                let near = lines.filter { abs($0.rect.midY - was.midY) < 60 }
                if let r = ScreenReader.option(a, under: CGRect(x: 0, y: was.minY - 40, width: 1, height: 1), in: near) { framing.focus = [r] }
            }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.looking = false
                if self.scrolledAt > started { return }       // stale: the page has moved since
                self.model.viewport = reader.viewport
                // Nothing found and everything was out of view anyway: keep the positions for scrolling back.
                let gone = framing.heading == nil && framing.focus.isEmpty && framing.extent == nil
                let wasOut = !([expected.heading].compactMap { $0 } + expected.focus).contains { reader.viewport.intersects($0) }
                if !(gone && wasOut) && !framing.near(self.model.framing) { self.change { self.model.framing = framing } }
                self.place()
            }
        }
    }

    private func place() {
        guard model.plan != nil, let reader else { return }
        let win = reader.window
        let f = model.framing
        let card = [f.extent, f.heading].compactMap { $0 }.reduce(nil as CGRect?) { $0?.union($1) ?? $1 }
        let size = CGSize(width: TourView.width, height: 640)
        // Room to the left of the text (CardMirror's outline)? Sit there, covering none of it.
        let gutter = card.flatMap { c -> CGRect? in
            c.minX - win.minX >= size.width - 4 ? CGRect(x: max(Stage.bounds.minX, c.minX - size.width - 12),
                                                        y: max(win.minY + 110, Stage.bounds.minY), width: size.width, height: size.height) : nil
        }
        // Question answers go top right, as long as that hides nothing being pointed at.
        let right = CGRect(x: Stage.bounds.maxX - size.width - 6, y: Stage.bounds.minY + 14, width: size.width, height: 420)
        let answers = doc == nil && !([f.heading].compactMap { $0 } + f.focus).contains { $0.intersects(right) }
            ? CGRect(origin: right.origin, size: size) : nil
        let spot = answers ?? gutter ?? card.flatMap { c in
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
        looking = false             // a scroll in progress is abandoned
        jumping = false
        model.paused = true
        advance?.invalidate()
        advance = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in self?.end() }
    }

    func end() {
        generation += 1
        advance?.invalidate(); follow?.invalidate(); settle?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        jumping = false
        model.plan = nil
        model.framing = Framing()
        reader = nil; doc = nil; card = nil; lastStart = 0
        window.orderOut(nil)
    }
}
