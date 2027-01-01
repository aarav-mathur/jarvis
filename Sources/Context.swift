import AppKit
import ApplicationServices

/// Snapshot of what the user is looking at when JARVIS is summoned.
struct ScreenContext {
    var appName = ""
    var bundleID = ""
    var windowTitle = ""
    var url = ""
    var selectedText = ""
    /// Extra lines JARVIS should know (e.g. what's on the teaching display).
    var notes: [String] = []

    var summary: String {
        var s = appName
        if !windowTitle.isEmpty { s += " — \(windowTitle)" }
        return s
    }

    var promptBlock: String {
        var lines: [String] = []
        if !appName.isEmpty { lines.append("Frontmost app: \(appName) (\(bundleID))") }
        if !windowTitle.isEmpty { lines.append("Focused window title: \(windowTitle)") }
        if !url.isEmpty { lines.append("Current browser URL: \(url)") }
        if !selectedText.isEmpty { lines.append("Selected text:\n\"\"\"\n\(selectedText.prefix(4000))\n\"\"\"") }
        lines += notes
        return lines.joined(separator: "\n")
    }
}

enum ContextCapture {
    static func capture(of target: NSRunningApplication? = nil) -> ScreenContext {
        var c = ScreenContext()
        guard let app = target ?? NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return c }
        c.appName = app.localizedName ?? ""
        c.bundleID = app.bundleIdentifier ?? ""

        if AXIsProcessTrusted() {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            if let win = attr(ax, kAXFocusedWindowAttribute) {
                c.windowTitle = (attr(win as! AXUIElement, kAXTitleAttribute) as? String) ?? ""
            }
            if let el = attr(ax, kAXFocusedUIElementAttribute) {
                c.selectedText = (attr(el as! AXUIElement, kAXSelectedTextAttribute) as? String) ?? ""
            }
        }
        c.url = browserURL(bundleID: c.bundleID, appName: c.appName)
        return c
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static let chromium: Set<String> = [
        "com.google.Chrome", "company.thebrowser.Browser", "com.brave.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
    ]

    private static func browserURL(bundleID: String, appName: String) -> String {
        let src: String
        if bundleID == "com.apple.Safari" {
            src = "tell application \"Safari\" to return URL of front document"
        } else if chromium.contains(bundleID) {
            src = "tell application id \"\(bundleID)\" to return URL of active tab of front window"
        } else {
            return ""
        }
        var err: NSDictionary?
        return NSAppleScript(source: src)?.executeAndReturnError(&err).stringValue ?? ""
    }
}
