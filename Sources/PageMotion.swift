import ScreenCaptureKit
import CoreMedia

/// How far the page in a window has really moved, measured from its picture, many times a second.
/// Swipe distance isn't that: at the end of a page you can swipe as much as you like and nothing moves.
/// This also covers mouse wheels, keys and the scroll bar.
final class PageMotion: NSObject, SCStreamOutput {
    /// Points the content moved since the last frame (positive = down). Called on the main thread.
    var onMove: (CGFloat) -> Void = { _ in }

    private static let columns = 48
    private var stream: SCStream?
    private var previous: [UInt8] = []          // rows × columns, grey
    private var height = 0
    private let queue = DispatchQueue(label: "jarvis.motion")

    /// `area`: the part of the main screen that scrolls, in points from the top left. The screen itself is
    /// watched (without JARVIS's drawings): a window's own picture can be blank where the page is, as in
    /// full-screen Chrome.
    func start(area: CGRect) {
        stop()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let self, let content, let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { return }
            let mine = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let config = SCStreamConfiguration()
            config.sourceRect = area
            config.width = PageMotion.columns * 4
            config.height = Int(area.height)                          // one row per point
            config.scalesToFit = true
            config.preservesAspectRatio = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.showsCursor = false
            let stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: []),
                                  configuration: config, delegate: nil)
            self.queue.async { self.previous = [] }
            try? stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            stream.startCapture { _ in }
            DispatchQueue.main.async { self.stream = stream }
        }
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let image = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return }
        let rows = CVPixelBufferGetHeight(image), stride = CVPixelBufferGetBytesPerRow(image), step = CVPixelBufferGetWidth(image) / PageMotion.columns
        var grey = [UInt8](repeating: 0, count: rows * PageMotion.columns)
        for y in 0..<rows {
            for x in 0..<PageMotion.columns {
                grey[y * PageMotion.columns + x] = base[y * stride + x * step * 4 + 1]        // green
            }
        }
        defer { previous = grey; height = rows }
        guard previous.count == grey.count, rows == height else { return }
        let moved = PageMotion.shift(from: previous, to: grey, rows: rows)
        if moved != 0 { DispatchQueue.main.async { self.onMove(CGFloat(moved)) } }
    }

    /// The vertical offset that best turns one picture into the other, or 0 if none clearly does.
    static func shift(from old: [UInt8], to new: [UInt8], rows: Int) -> Int {
        let w = columns
        // Average difference per pixel, over the pixels that differ from the page's background at all:
        // mostly-white pages would otherwise look alike at any offset.
        func error(_ s: Int) -> Double {
            var total = 0, counted = 0
            var y = max(0, s)
            while y < rows + min(0, s) {
                let a = y * w, b = (y - s) * w
                for x in 0..<w {
                    let d = abs(Int(new[a + x]) - Int(old[b + x]))
                    if d > 8 || abs(Int(new[a + x]) - Int(new[y * w])) > 8 { total += d; counted += 1 }
                }
                y += 1
            }
            return counted < 40 ? .infinity : Double(total) / Double(counted)
        }
        let still = error(0)
        guard still.isFinite, still > 6 else { return 0 }           // nothing moved
        var best = (shift: 0, error: still)
        // Nearest first, so that among equally good answers (repeating layouts) the smallest movement wins.
        for distance in 1...min(320, rows * 2 / 3) {
            for s in [distance, -distance] {
                let e = error(s)
                if e < best.error * 0.9 { best = (s, e) }
            }
        }
        return best.error < still * 0.5 ? best.shift : 0
    }
}
