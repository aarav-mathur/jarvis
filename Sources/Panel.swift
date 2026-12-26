import AppKit
import SwiftUI
import Combine

// MARK: - Model

final class JarvisModel: ObservableObject {
    enum Audio { case none, user, jarvis }
    @Published var busy = false               // JARVIS is working on something
    @Published var audio: Audio = .none       // who is talking right now
    @Published var visible = false
    @Published var level: Double = 0          // 0…1 — mic level while listening, voice level while speaking
    @Published var input = ""                 // only shown if the user starts typing
    @Published var acceptsTyping = false
    @Published var focusTick = 0

    @Published var muted = false              // mic off; JARVIS still works and talks

    var onMute: (() -> Void)?
    var onSubmit: ((String) -> Void)?
    var onTyping: (() -> Void)?
}

// MARK: - Geometry

struct IslandMetrics {
    var notchWidth: CGFloat     // 0 when the screen has no notch
    var barHeight: CGFloat      // menu-bar / notch height
    var hasNotch: Bool { notchWidth > 0 }
    static let wing: CGFloat = 40
    static let muteSlot: CGFloat = 26          // mute button, left of the orb
    static let typingHeight: CGFloat = 34
    static let typingWidth: CGFloat = 380
    static let windowWidth: CGFloat = 420
    var windowHeight: CGFloat { barHeight + IslandMetrics.typingHeight + 12 }

    static func forScreen(_ s: NSScreen) -> IslandMetrics {
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return IslandMetrics(notchWidth: r.minX - l.maxX, barHeight: s.safeAreaInsets.top)
        }
        return IslandMetrics(notchWidth: 0, barHeight: 30)
    }
}

// MARK: - Window (non-interactive overlay at the top of the screen)

final class JarvisPanel: NSPanel {
    let model: JarvisModel
    private var host: NSHostingView<IslandView>!
    private let muteWindow: MuteWindow
    private var muteVisibility: AnyCancellable?

    init(model: JarvisModel) {
        self.model = model
        muteWindow = MuteWindow(model: model)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)   // above the menu bar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        ignoresMouseEvents = true
        canHide = false                 // ⌘H / "hide others" must never take the bubble away
        layout()
        orderFrontRegardless()          // stays in place for good; invisible while idle
        // The button shows only while the bubble does. Like the bubble, its window stays in place and is just made
        // invisible: taking it off screen and back is how it got lost.
        muteWindow.orderFrontRegardless()
        muteVisibility = model.$visible.sink { [weak muteWindow] visible in
            muteWindow?.alphaValue = visible ? 1 : 0
            muteWindow?.ignoresMouseEvents = !visible
            if visible { muteWindow?.orderFrontRegardless() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.layout() }
    }

    override var canBecomeKey: Bool { model.acceptsTyping }
    override var canBecomeMain: Bool { false }

    private var screen0: NSScreen { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0] }

    func layout() {
        let s = screen0
        let m = IslandMetrics.forScreen(s)
        let centerX: CGFloat
        if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea, m.hasNotch {
            centerX = s.frame.minX + (l.maxX + r.minX) / 2
        } else {
            centerX = s.frame.midX
        }
        let top = m.hasNotch ? s.frame.maxY : s.visibleFrame.maxY - 6
        setFrame(NSRect(x: centerX - IslandMetrics.windowWidth / 2, y: top - m.windowHeight,
                        width: IslandMetrics.windowWidth, height: m.windowHeight), display: true)
        let view = IslandView(model: model, metrics: m)
        if host == nil {
            host = NSHostingView(rootView: view)
            contentView = host
        } else {
            host.rootView = view
        }
        // Its own small window over the left wing, so the rest of the menu bar stays click-through.
        let notchLeft = centerX - m.notchWidth / 2 - (m.hasNotch ? 0 : 4)
        muteWindow.setFrame(NSRect(x: notchLeft - IslandMetrics.wing - IslandMetrics.muteSlot + 4,
                                   y: top - m.barHeight + (m.barHeight - 22) / 2, width: 22, height: 22), display: true)
    }

    override func close() {
        muteWindow.close()
        super.close()
    }

    func show(typing: Bool) {
        if !typing && isKeyWindow {
            // Hand keyboard focus back to the user's app (so JARVIS's keystrokes land there, not here).
            resignKey()
            orderOut(nil)
        }
        model.acceptsTyping = typing
        orderFrontRegardless()
        if typing { makeKey(); model.focusTick += 1 }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { model.visible = true }
    }

    /// Show without changing keyboard focus.
    func ensureShown() {
        orderFrontRegardless()
        if !model.visible {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { model.visible = true }
        }
    }

    /// Give keyboard focus back to the user's app (so typing/keystrokes land there, not in JARVIS).
    func releaseFocus() {
        guard isKeyWindow else { model.acceptsTyping = false; return }
        resignKey()
        orderOut(nil)
        model.acceptsTyping = false
        orderFrontRegardless()
    }

    /// The window stays ordered in (it draws nothing while idle), so showing it never depends on macOS
    /// bringing it back.
    func hide() {
        if isKeyWindow { resignKey() }
        model.acceptsTyping = false
        withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) {
            model.visible = false
            model.input = ""
        }
    }

    /// What the window server says, not what we think: is the bubble's window really on screen?
    var isOnScreen: Bool { Self.onScreen(self) && Self.onScreen(muteWindow) }

    private static func onScreen(_ w: NSWindow) -> Bool {
        guard w.windowNumber > 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.windowNumber))
                  as? [[String: Any]] else { return false }
        return list.first?[kCGWindowIsOnscreen as String] as? Bool ?? false
    }
}

// MARK: - Mute button

final class MuteWindow: NSPanel {
    init(model: JarvisModel) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        canHide = false
        contentView = FirstClickHost(rootView: MuteButton(model: model))
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Reacts to the first click even though JARVIS is never the active app.
final class FirstClickHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct MuteButton: View {
    @ObservedObject var model: JarvisModel
    var body: some View {
        Image(systemName: model.muted ? "mic.slash.fill" : "mic.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(model.muted ? 1 : 0.65))
            .frame(width: 22, height: 22)
            .background(Circle().fill(model.muted ? Color(red: 0.9, green: 0.2, blue: 0.25) : Color(white: 0.16)))
            .contentShape(Rectangle())
            .onTapGesture { model.onMute?() }
            .help(model.muted ? "Unmute JARVIS" : "Mute JARVIS")
    }
}

// MARK: - Colors

enum JarvisColors {
    static let cyan = Color(red: 0.0, green: 0.82, blue: 1.0)
    static let mint = Color(red: 0.2, green: 1.0, blue: 0.72)
    static let blue = Color(red: 0.15, green: 0.45, blue: 1.0)
    static let green = Color(red: 0.25, green: 0.95, blue: 0.45)
    static let gradient = LinearGradient(colors: [cyan, mint], startPoint: .bottom, endPoint: .top)
    /// You talking.
    static let user = LinearGradient(colors: [mint, green], startPoint: .bottom, endPoint: .top)
    /// JARVIS talking.
    static let jarvis = LinearGradient(colors: [blue, cyan], startPoint: .bottom, endPoint: .top)
}

// MARK: - Island

struct IslandShape: Shape {
    var bottomRadius: CGFloat
    var flare: CGFloat      // concave "ears" that blend into the top edge like the hardware notch
    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in r: CGRect) -> Path {
        var p = Path()
        let br = min(bottomRadius, r.height / 2, r.width / 2)
        p.move(to: CGPoint(x: r.minX - flare, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY + flare), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - br))
        p.addQuadCurve(to: CGPoint(x: r.minX + br, y: r.maxY), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - br, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY - br), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + flare))
        p.addQuadCurve(to: CGPoint(x: r.maxX + flare, y: r.minY), control: CGPoint(x: r.maxX, y: r.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var model: JarvisModel
    let metrics: IslandMetrics
    @FocusState private var focused: Bool

    private var typing: Bool { !model.input.isEmpty }

    private var width: CGFloat {
        guard model.visible else { return max(metrics.notchWidth, 0) }
        return typing ? max(IslandMetrics.typingWidth, compact) : compact
    }
    private var compact: CGFloat {
        metrics.notchWidth + IslandMetrics.wing * 2 + IslandMetrics.muteSlot + (metrics.hasNotch ? 0 : 8)
    }
    /// The left side is wider (mute button), so the compact bubble sits slightly left of centre.
    private var shift: CGFloat { -IslandMetrics.muteSlot / 2 }

    private var height: CGFloat {
        guard model.visible else { return metrics.hasNotch ? metrics.barHeight : 0 }
        return metrics.barHeight + (typing ? IslandMetrics.typingHeight : 0)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if metrics.hasNotch {
                    IslandShape(bottomRadius: typing ? 18 : 12, flare: 6).fill(Color.black)
                } else {
                    RoundedRectangle(cornerRadius: typing ? 18 : height / 2, style: .continuous).fill(Color.black)
                        .overlay(RoundedRectangle(cornerRadius: typing ? 18 : height / 2, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 0.5))
                }
            }
            .frame(width: width, height: height)
            .offset(x: typing || !model.visible ? 0 : shift)
            .opacity(model.visible ? 1 : 0)

            if model.visible {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: IslandMetrics.muteSlot, height: 1)
                        OrbIcon(busy: model.busy, audio: model.audio, level: model.level)
                            .frame(width: IslandMetrics.wing, height: metrics.barHeight)
                        Spacer().frame(width: metrics.notchWidth + (metrics.hasNotch ? 0 : 8))
                        ZStack {
                            switch model.audio {
                            case .user:
                                Waveform(level: model.level, fill: JarvisColors.user, glow: JarvisColors.green)
                                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                            case .jarvis:
                                Waveform(level: model.level, fill: JarvisColors.jarvis, glow: JarvisColors.cyan)
                                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                            case .none:
                                if model.busy {
                                    Ellipsis().transition(.scale(scale: 0.4).combined(with: .opacity))
                                }
                            }
                        }
                        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.audio)
                        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.busy)
                        .frame(width: IslandMetrics.wing, height: metrics.barHeight)
                    }
                    .frame(width: compact, height: metrics.barHeight)
                    .offset(x: shift)

                    if typing {
                        Text(model.input)
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(width: width - 36, height: IslandMetrics.typingHeight, alignment: .leading)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .top)))
            }

            // Invisible field that captures typing (only when summoned with the hotkey).
            TextField("", text: $model.input)
                .textFieldStyle(.plain)
                .focused($focused)
                .opacity(0.001)
                .frame(width: 1, height: 1)
                .onSubmit {
                    let t = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    model.onSubmit?(t)
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { model.input = "" }
                }
                .onChange(of: model.input) {
                    if !model.input.isEmpty { model.onTyping?() }
                }
        }
        .frame(width: IslandMetrics.windowWidth, height: metrics.windowHeight, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: typing)
        .animation(.easeInOut(duration: 0.2), value: model.audio)
        .onChange(of: model.focusTick) { focused = true }
    }
}

// MARK: - Pieces

/// JARVIS's mark: a rotating blue-green arc reactor ring with a glowing core.
/// Spins fast whenever JARVIS is working (even while you or it are talking); tints to whoever is speaking.
struct OrbIcon: View {
    let busy: Bool
    let audio: JarvisModel.Audio
    let level: Double

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let speed = busy ? 3.2 : 0.9
            let pulse = 1 + (audio != .none ? level * 0.22 : 0.04 * sin(t * 2))
            let accent = audio == .user ? JarvisColors.green : (audio == .jarvis ? JarvisColors.blue : JarvisColors.mint)
            ZStack {
                Circle()
                    .stroke(AngularGradient(colors: [JarvisColors.cyan, accent, JarvisColors.blue.opacity(0.15),
                                                     JarvisColors.cyan],
                                            center: .center), lineWidth: 2)
                    .rotationEffect(.radians(t * speed))
                // "Working" comet arc — only while busy.
                Circle()
                    .trim(from: 0.0, to: busy ? 0.42 : 0.22)
                    .stroke(accent.opacity(busy ? 1 : 0.7), style: StrokeStyle(lineWidth: busy ? 1.6 : 1.1, lineCap: .round))
                    .rotationEffect(.radians(-t * speed * 1.7))
                    .padding(3.5)
                Circle()
                    .fill(RadialGradient(colors: [.white, JarvisColors.cyan, JarvisColors.cyan.opacity(0)],
                                         center: .center, startRadius: 0, endRadius: 4.5))
                    .frame(width: 9, height: 9)
            }
            .frame(width: 17, height: 17)
            .scaleEffect(pulse)
            .shadow(color: accent.opacity(0.75), radius: busy ? 5 : 4)
            .animation(.easeInOut(duration: 0.3), value: audio)
        }
    }
}

/// Animated sound bars driven by the live audio level.
struct Waveform: View {
    let level: Double
    let fill: LinearGradient
    let glow: Color
    private let bars = 5

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<bars, id: \.self) { i in
                    let shape = [0.55, 0.85, 1.0, 0.8, 0.6][i]
                    let wobble = 0.5 + 0.5 * sin(t * 10 + Double(i) * 1.4)
                    let amp = 0.12 + min(level * 1.3, 1) * (0.45 + 0.55 * wobble)
                    Capsule()
                        .fill(fill)
                        .frame(width: 3, height: max(3, 16 * shape * amp))
                }
            }
            .shadow(color: glow.opacity(0.6), radius: 3)
        }
    }
}

/// Three pulsing dots while JARVIS is thinking.
struct Ellipsis: View {
    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3.5) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = 0.5 + 0.5 * sin(t * 5 - Double(i) * 0.9)
                    Circle()
                        .fill(JarvisColors.gradient)
                        .frame(width: 4.5, height: 4.5)
                        .opacity(0.3 + 0.7 * phase)
                        .scaleEffect(0.75 + 0.35 * phase)
                }
            }
            .shadow(color: JarvisColors.mint.opacity(0.6), radius: 3)
        }
    }
}
