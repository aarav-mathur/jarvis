// readscreen — all the text in the front window, in one call: capture, recognise, scroll, repeat, scroll back.
//   readscreen          the whole window top to bottom as far as it scrolls (from where it is now)
//   readscreen --here   only what's visible now, each line with its screen point (for clicking: cliclick c:x,y)
import AppKit
import Vision

func frontWindow() -> (id: CGWindowID, frame: CGRect, app: String)? {
    guard let app = NSWorkspace.shared.frontmostApplication,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return nil }
    for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier && (w[kCGWindowLayer as String] as? Int) == 0 {
        if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
           r.width > 300, r.height > 250, let id = w[kCGWindowNumber as String] as? CGWindowID {
            return (id, r, app.localizedName ?? "")
        }
    }
    return nil
}

guard let window = frontWindow() else { print("ERROR: no window in front"); exit(1) }

func read() -> [(text: String, x: Int, y: Int)] {
    let shot = NSTemporaryDirectory() + "readscreen-\(getpid()).png"
    defer { try? FileManager.default.removeItem(atPath: shot) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-o", "-l", String(window.id), shot]
    guard (try? p.run()) != nil else { return [] }
    p.waitUntilExit()
    guard let image = NSImage(contentsOfFile: shot)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: image).perform([request])
    // Measured from the picture: in full screen it can be taller than the window says (toolbars included).
    let height = CGFloat(image.height) * window.frame.width / CGFloat(image.width)
    let f = CGRect(x: window.frame.minX, y: window.frame.maxY - height, width: window.frame.width, height: height)
    return (request.results ?? []).sorted {
        abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.006 ? $0.boundingBox.midY > $1.boundingBox.midY
                                                              : $0.boundingBox.minX < $1.boundingBox.minX
    }.compactMap { o in
        o.topCandidates(1).first.map {
            ($0.string, Int(f.minX + o.boundingBox.midX * f.width), Int(f.minY + (1 - o.boundingBox.midY) * f.height))
        }
    }
}

func scroll(_ points: CGFloat) {
    let at = CGPoint(x: window.frame.midX, y: window.frame.midY)
    CGWarpMouseCursorPosition(at)
    var left = points
    while abs(left) > 1 {
        let step = max(-400, min(400, left))
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-step), wheel2: 0, wheel3: 0)
        e?.location = at
        e?.post(tap: .cghidEventTap)
        left -= step
        usleep(20_000)
    }
    usleep(350_000)
}

var page = read()
if page.isEmpty { print("ERROR: couldn't read the window"); exit(1) }
print("WINDOW: \(window.app)")
if CommandLine.arguments.contains("--here") {
    for l in page { print("\(l.x),\(l.y)\t\(l.text)") }
    exit(0)
}
var seen = Set<String>()
var scrolled: CGFloat = 0
var last: [String] = []
for _ in 0..<10 {
    let texts = page.map(\.text)
    if texts == last { break }                       // the bottom
    for t in texts where t.count < 4 || !seen.contains(t) { print(t) }
    seen.formUnion(texts)
    last = texts
    let step = window.frame.height * 0.7
    scroll(step)
    page = read()
    if page.map(\.text) != texts { scrolled += step }
}
if scrolled > 0 { scroll(-scrolled) }                // leave the window where it was
