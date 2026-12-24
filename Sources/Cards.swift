import AppKit
import SwiftUI

/// The visual side of an answer: a holographic card under the menu bar.
/// Filled by JARVIS itself, or by the `card` / `places` tools dropping JSON into ~/.jarvis/cards.
struct Card: Decodable {
    struct Item: Decodable { var icon: String?; var title: String; var detail: String?; var value: String?; var url: String? }
    var title: String
    var subtitle: String?
    var icon: String?
    var items: [Item] = []
}

final class CardModel: ObservableObject {
    @Published var card: Card?
    @Published var shown = false
    var hovering = false
}

struct CardView: View {
    @ObservedObject var model: CardModel
    var close: () -> Void
    var open: (String) -> Void

    static func symbol(_ name: String?) -> String {
        guard let name, NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil else { return "sparkle" }
        return name
    }

    var body: some View {
        if let card = model.card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().stroke(AngularGradient(colors: [JarvisColors.cyan, JarvisColors.mint, JarvisColors.blue.opacity(0.2),
                                                                 JarvisColors.cyan], center: .center), lineWidth: 2)
                        Image(systemName: Self.symbol(card.icon)).font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(JarvisColors.gradient)
                    }
                    .frame(width: 34, height: 34).shadow(color: JarvisColors.cyan.opacity(0.7), radius: 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title.uppercased()).font(JarvisFont.head(12)).tracking(1.4)
                            .foregroundStyle(.white).lineLimit(1)
                        if let s = card.subtitle {
                            Text(s).font(JarvisFont.body(12.5)).foregroundStyle(JarvisColors.cyan.opacity(0.85)).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                        .frame(width: 20, height: 20).contentShape(Rectangle()).onTapGesture(perform: close)
                }
                if !card.items.isEmpty {
                    LinearGradient(colors: [JarvisColors.cyan, .clear], startPoint: .leading, endPoint: .trailing).frame(height: 1)
                }
                ForEach(Array(card.items.prefix(8).enumerated()), id: \.offset) { _, item in row(item) }
            }
            .padding(14)
            .frame(width: 340)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(red: 0.01, green: 0.04, blue: 0.08).opacity(0.96)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(LinearGradient(colors: [JarvisColors.cyan.opacity(0.9), JarvisColors.blue.opacity(0.25), JarvisColors.mint.opacity(0.6)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            .shadow(color: JarvisColors.cyan.opacity(0.35), radius: 12)
            .padding(16)
            .opacity(model.shown ? 1 : 0)
            .offset(x: model.shown ? 0 : 60)
            .onHover { model.hovering = $0 }
        }
    }

    private func row(_ item: Card.Item) -> some View {
        HStack(spacing: 10) {
            Image(systemName: Self.symbol(item.icon)).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(JarvisColors.gradient)
                .frame(width: 26, height: 26)
                .background(Circle().fill(JarvisColors.cyan.opacity(0.12)))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(JarvisFont.body(14, .semibold)).foregroundStyle(.white).lineLimit(2)
                if let d = item.detail, !d.isEmpty {
                    Text(d).font(JarvisFont.body(12)).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if let v = item.value, !v.isEmpty {
                Text(v).font(JarvisFont.body(13.5, .bold)).foregroundStyle(JarvisColors.mint)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if let u = item.url, !u.isEmpty { open(u) } }
    }
}

final class CardPanel: NSPanel {
    private let model = CardModel()
    private var host: NSView!
    private var expiry: Timer?
    private var poll: Timer?
    /// Space already taken (the live trace).
    var occupied: () -> CGRect? = { nil }
    private let inbox = NSHomeDirectory() + "/.jarvis/cards"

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
        host = FirstClickHost(rootView: CardView(model: model, close: { [weak self] in self?.dismiss() }, open: { url in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: NSHomeDirectory() + "/.jarvis/bin/chrome")
            p.arguments = ["open", url]
            try? p.run()
        }))
        contentView = host
    }
    override var canBecomeKey: Bool { false }

    /// Watch for cards written by the tools.
    func start() {
        try? FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        poll = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, let names = try? FileManager.default.contentsOfDirectory(atPath: self.inbox) else { return }
            for name in names.sorted() where name.hasSuffix(".json") {
                let path = self.inbox + "/" + name
                let data = FileManager.default.contents(atPath: path)
                try? FileManager.default.removeItem(atPath: path)
                if let data, let card = try? JSONDecoder().decode(Card.self, from: data) { self.show(card) }
            }
        }
    }

    func show(_ card: Card) {
        model.card = card
        model.shown = false
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        // Beside what you're looking at; top right if the window fills the screen.
        let taken = [occupied()].compactMap { $0 }
        let spot = (Stage.focus ?? Stage.frontWindow()).flatMap { Stage.beside($0, size: size, avoid: taken, gap: 2) }
            ?? CGRect(x: Stage.bounds.maxX - size.width, y: Stage.bounds.minY, width: size.width, height: size.height)
        setFrame(Stage.cocoa(spot), display: true)
        orderFrontRegardless()
        DispatchQueue.main.async { withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.model.shown = true } }
        arm(35)
    }

    /// Goes away by itself, but not while the pointer is on it.
    private func arm(_ seconds: TimeInterval) {
        expiry?.invalidate()
        expiry = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.model.hovering { self.arm(10) } else { self.dismiss() }
        }
    }

    func dismiss() {
        expiry?.invalidate()
        withAnimation(.easeIn(duration: 0.2)) { model.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.model.shown else { return }
            self.orderOut(nil)
        }
    }
}
