import AppKit
import SwiftUI

/// Drawing on the screen itself: arrows, boxes and click ripples over the thing being talked about, each with a
/// reason beside it. The `mark` and `chrome` tools drop JSON into ~/.jarvis/marks.
/// All coordinates are screen points from the top-left of the main screen.

struct Mark: Decodable, Identifiable {
    var type: String                  // arrow | box | tap | clear
    var from: [Double]?
    var to: [Double]?
    var rect: [Double]?
    var area: [Double]?               // the whole thing being worked on (a chess board): keep text off it
    var label: String?
    var why: String?
    var app: String?                  // only draw while this app is in front
    var ttl: Double?
    var id = UUID()
    private enum CodingKeys: String, CodingKey { case type, from, to, rect, area, label, why, app, ttl }

    static func point(_ a: [Double]?) -> CGPoint? { a.flatMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil } }
    static func box(_ a: [Double]?) -> CGRect? { a.flatMap { $0.count >= 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil } }

    /// What's being pointed at.
    var target: CGRect {
        if let r = Mark.box(rect) { return r }
        if let a = Mark.point(from), let b = Mark.point(to) {
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).insetBy(dx: -24, dy: -24)
        }
        let p = Mark.point(to) ?? Mark.point(from) ?? .zero
        return CGRect(x: p.x - 24, y: p.y - 24, width: 48, height: 48)
    }
}

// MARK: - Where things should go

/// Shared by everything JARVIS draws, so nothing sits on top of what you're looking at.
enum Stage {
    /// What JARVIS is currently pointing at.
    static var focus: CGRect?

    static var screen: NSScreen { NSScreen.screens[0] }

    /// The usable part of the screen, top-left coordinates.
    static var bounds: CGRect {
        let f = screen.frame, v = screen.visibleFrame
        return CGRect(x: v.minX, y: f.maxY - v.maxY, width: v.width, height: v.height)
    }

    static func cocoa(_ r: CGRect) -> NSRect {
        NSRect(x: r.minX, y: screen.frame.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// Where the current explanation box is.
    static var note: CGRect?

    /// The explanation goes outside the whole subject (a board), not just the square pointed at.
    static func noteSpot(for mark: Mark) -> CGRect? {
        let why = mark.why ?? ""
        guard mark.type != "tap", !why.isEmpty || !(mark.label ?? "").isEmpty else { return nil }
        let size = CGSize(width: 250, height: 62 + CGFloat(min(4, why.count / 32 + 1)) * 18)
        return beside(Mark.box(mark.area) ?? mark.target, size: size, gap: 26) ?? beside(mark.target, size: size, gap: 26)
            ?? corner(size: size, avoid: [mark.target])
    }

    /// The front app's main window.
    static func frontWindow() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]] else { return nil }
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
            && (w[kCGWindowLayer as String] as? Int) == 0 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
               r.width > 200, r.height > 150 { return r }
        }
        return nil
    }

    /// A spot of this size right beside `anchor` (right, left, below, above) that covers neither it nor `avoid`.
    static func beside(_ anchor: CGRect, size: CGSize, avoid: [CGRect] = [], gap: CGFloat = 14) -> CGRect? {
        let b = bounds
        func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(v, hi)) }
        let y = clamp(anchor.minY, b.minY, b.maxY - size.height)
        let x = clamp(anchor.midX - size.width / 2, b.minX, b.maxX - size.width)
        let spots = [CGPoint(x: anchor.maxX + gap, y: y), CGPoint(x: anchor.minX - gap - size.width, y: y),
                     CGPoint(x: x, y: anchor.maxY + gap), CGPoint(x: x, y: anchor.minY - gap - size.height)]
        return spots.map { CGRect(origin: $0, size: size) }.first { r in
            b.insetBy(dx: -1, dy: -1).contains(r) && !r.intersects(anchor) && !avoid.contains { r.intersects($0) }
        }
    }

    /// The screen corner that hides the least of `avoid`.
    static func corner(size: CGSize, avoid: [CGRect]) -> CGRect {
        let b = bounds
        let spots = [CGPoint(x: b.maxX - size.width, y: b.maxY - size.height), CGPoint(x: b.minX, y: b.maxY - size.height),
                     CGPoint(x: b.maxX - size.width, y: b.minY), CGPoint(x: b.minX, y: b.minY)]
        func covered(_ r: CGRect) -> CGFloat {
            avoid.reduce(0) { let i = r.intersection($1); return $0 + (i.isNull ? 0 : i.width * i.height) }
        }
        return spots.map { CGRect(origin: $0, size: size) }.min { covered($0) < covered($1) }!
    }
}

// MARK: - Views

private struct Line: Shape {
    var from: CGPoint, to: CGPoint
    func path(in r: CGRect) -> Path { var p = Path(); p.move(to: from); p.addLine(to: to); return p }
}

private struct Head: Shape {
    var from: CGPoint, to: CGPoint
    func path(in r: CGRect) -> Path {
        let a = atan2(to.y - from.y, to.x - from.x), l: CGFloat = 22, spread: CGFloat = 0.48
        var p = Path()
        p.move(to: to)
        p.addLine(to: CGPoint(x: to.x - l * cos(a - spread), y: to.y - l * sin(a - spread)))
        p.addLine(to: CGPoint(x: to.x - l * cos(a + spread), y: to.y - l * sin(a + spread)))
        p.closeSubpath()
        return p
    }
}

private struct Callout: View {
    let label: String
    let why: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("J.A.R.V.I.S").font(JarvisFont.head(7.5)).tracking(2).foregroundStyle(JarvisColors.cyan)
            if !label.isEmpty { Text(label).font(JarvisFont.head(14)).foregroundStyle(.white).lineLimit(2) }
            if !why.isEmpty {
                Text(why).font(JarvisFont.body(14)).foregroundStyle(.white.opacity(0.85))
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 250, alignment: .leading)
        .background(Bracket().fill(Color(red: 0.0, green: 0.05, blue: 0.1).opacity(0.94)))
        .overlay(Bracket().stroke(JarvisColors.cyan, lineWidth: 1))
        .shadow(color: JarvisColors.cyan.opacity(0.5), radius: 9)
    }
}

private struct MarkView: View {
    let mark: Mark
    let origin: CGPoint              // top-left of the overlay window
    @State private var drawn: CGFloat = 0

    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch mark.type {
            case "arrow": arrow
            case "box": box
            case "tap": tap
            default: EmptyView()
            }
            if mark.type != "tap", !(mark.label ?? "").isEmpty || !(mark.why ?? "").isEmpty { callout }
        }
        .onAppear { withAnimation(.easeOut(duration: 0.45)) { drawn = 1 } }
    }

    @ViewBuilder private var arrow: some View {
        if let a = Mark.point(mark.from), let b = Mark.point(mark.to) {
            let from = local(a), to = local(b)
            let angle = atan2(to.y - from.y, to.x - from.x)
            let neck = CGPoint(x: to.x - 16 * cos(angle), y: to.y - 16 * sin(angle))
            Circle().stroke(JarvisColors.mint, lineWidth: 2.5).frame(width: 34, height: 34).position(from)
                .shadow(color: JarvisColors.mint, radius: 6)
            Line(from: from, to: neck).trim(from: 0, to: drawn)
                .stroke(LinearGradient(colors: [JarvisColors.mint, JarvisColors.cyan], startPoint: .top, endPoint: .bottom),
                        style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .shadow(color: JarvisColors.cyan, radius: 8)
            Head(from: from, to: to).fill(JarvisColors.cyan).opacity(drawn).shadow(color: JarvisColors.cyan, radius: 8)
        }
    }

    @ViewBuilder private var box: some View {
        let r = mark.target.insetBy(dx: -6, dy: -6).offsetBy(dx: -origin.x, dy: -origin.y)
        Bracket(cut: 12).trim(from: 0, to: drawn)
            .stroke(JarvisColors.cyan, lineWidth: 2.5)
            .frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
            .shadow(color: JarvisColors.cyan, radius: 9)
    }

    private var tap: some View {
        let p = local(Mark.point(mark.to) ?? .zero)
        return ZStack {
            Circle().stroke(JarvisColors.cyan, lineWidth: 2).frame(width: 60, height: 60)
                .scaleEffect(0.3 + 0.9 * drawn).opacity(1 - Double(drawn) * 0.6)
            Circle().fill(JarvisColors.mint).frame(width: 11, height: 11)
            if let l = mark.label, !l.isEmpty {
                Text(l).font(JarvisFont.body(12.5, .bold)).foregroundStyle(.white).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Bracket(cut: 5).fill(Color(red: 0.0, green: 0.1, blue: 0.16).opacity(0.94)))
                    .overlay(Bracket(cut: 5).stroke(JarvisColors.cyan.opacity(0.8), lineWidth: 0.8))
                    .fixedSize().offset(y: 30)
            }
        }
        .shadow(color: JarvisColors.cyan, radius: 6)
        .position(p)
    }

    /// The reason, beside the thing (outside the whole board or area), tied to it with a leader line.
    private var callout: some View {
        let why = mark.why ?? ""
        let spot = Stage.noteSpot(for: mark) ?? .zero
        let tip = Mark.point(mark.to) ?? CGPoint(x: mark.target.midX, y: mark.target.midY)
        let edge = CGPoint(x: max(spot.minX, min(tip.x, spot.maxX)), y: max(spot.minY, min(tip.y, spot.maxY)))
        let r = spot.offsetBy(dx: -origin.x, dy: -origin.y)
        return ZStack(alignment: .topLeading) {
            Line(from: local(edge), to: local(tip)).trim(from: 0, to: drawn)
                .stroke(JarvisColors.cyan.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
            Callout(label: mark.label ?? "", why: why).opacity(drawn).position(x: r.midX, y: r.midY)
        }
    }
}

final class OverlayModel: ObservableObject {
    @Published var marks: [Mark] = []
    var origin = CGPoint.zero
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(model.marks) { MarkView(mark: $0, origin: model.origin) }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Window

final class Overlay: NSPanel {
    private let model = OverlayModel()
    private var poll: Timer?
    private let inbox = NSHomeDirectory() + "/.jarvis/marks"
    /// Something new is being pointed at: the panels should make room.
    var onFocus: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        canHide = false
        ignoresMouseEvents = true
        sharingType = .none                    // JARVIS's own screenshots shouldn't see its drawings
        contentView = NSHostingView(rootView: OverlayView(model: model))
    }
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }

    func start() {
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, abs(e.scrollingDeltaY) > 2, self.model.marks.contains(where: { $0.type != "tap" }) else { return }
            self.clear()
        }
        try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        poll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let names = try? FileManager.default.contentsOfDirectory(atPath: self.inbox) else { return }
            for name in names.sorted() where name.hasSuffix(".json") {
                let path = self.inbox + "/" + name
                let data = FileManager.default.contents(atPath: path)
                try? FileManager.default.removeItem(atPath: path)
                if let data, let mark = try? JSONDecoder().decode(Mark.self, from: data) { self.add(mark) }
            }
        }
        // Drawings belong to what was on screen: switching apps removes them.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let front = NSWorkspace.shared.frontmostApplication?.localizedName
            for m in self.model.marks where m.app != nil && m.app != front { self.remove(m.id) }
        }
    }

    func add(_ mark: Mark) {
        if mark.type == "clear" { clear(); return }
        if let app = mark.app, NSWorkspace.shared.frontmostApplication?.localizedName != app { return }
        let screen = Stage.screen.frame
        setFrame(screen, display: true)
        model.origin = .zero
        orderFrontRegardless()
        // One explanation at a time; click ripples come and go on their own.
        if mark.type != "tap" {
            model.marks.removeAll { $0.type != "tap" }
            Stage.focus = Mark.box(mark.area) ?? mark.target
            Stage.note = Stage.noteSpot(for: mark)
        }
        model.marks.append(mark)
        if mark.type != "tap" { onFocus?() }
        DispatchQueue.main.asyncAfter(deadline: .now() + (mark.ttl ?? (mark.type == "tap" ? 1.4 : 12))) { [weak self] in
            self?.remove(mark.id)
        }
    }

    private func remove(_ id: UUID) {
        guard model.marks.contains(where: { $0.id == id }) else { return }
        withAnimation(.easeIn(duration: 0.25)) { model.marks.removeAll { $0.id == id } }
        if !model.marks.contains(where: { $0.type != "tap" }) { Stage.focus = nil; Stage.note = nil }
        if model.marks.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if self?.model.marks.isEmpty == true { self?.orderOut(nil) }
            }
        }
    }

    func clear() {
        model.marks = []
        Stage.focus = nil
        Stage.note = nil
        orderOut(nil)
    }
}
