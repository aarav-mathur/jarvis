import Foundation

/// Tells your voice apart from JARVIS's own coming back through the speakers: we know what it's saying,
/// so words that aren't in it must be yours.
enum Echo {
    private static let commands: Set<String> = ["stop", "wait", "quiet", "pause", "jarvis", "hold", "hang", "question"]

    /// Heard with JARVIS silent: enough to be someone talking to it, not a stray noise.
    static func meant(_ text: String) -> Bool {
        let w = words(text)
        return w.count >= 2 || w.contains(where: commands.contains)
    }

    /// Little words are no evidence either way: they turn up in mishearings of anything.
    private static let filler: Set<String> = ["a", "an", "and", "the", "of", "to", "in", "on", "at", "is", "it", "so", "or", "um", "uh"]

    /// Consonant outline ("chopped" and "chaap" are both ch-p…), which survives a misheard vowel.
    private static func skeleton(_ w: String) -> String {
        var out = String(w.prefix(1))
        for c in w.dropFirst() where !"aeiouyw'".contains(c) && c != out.last { out.append(c) }
        return out
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
    }

    /// The recognizer rarely transcribes a voice exactly, so near misses count as JARVIS's words too.
    private static func close(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if min(a.count, b.count) >= 3 && (a.hasPrefix(b) || b.hasPrefix(a)) { return true }   // "sub" / "subway"
        let k = skeleton(a), l = skeleton(b)
        if min(k.count, l.count) >= 2 && (k.hasPrefix(l) || l.hasPrefix(k)) && a.first == b.first { return true }
        guard a.count > 3, b.count > 3, abs(a.count - b.count) <= 3 else { return false }
        if a.prefix(4) == b.prefix(4) { return true }
        let x = Array(a), y = Array(b)
        var row = Array(0...y.count)
        for i in 1...x.count {
            var diagonal = row[0]; row[0] = i
            for j in 1...y.count {
                let next = min(row[j] + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
                diagonal = row[j]; row[j] = next
            }
        }
        return row[y.count] <= max(1, min(a.count, b.count) / 3)
    }

    /// What you said over JARVIS, or nil if everything heard so far is just JARVIS.
    static func interjection(heard: String, spoken: String) -> String? {
        let h = words(heard), vocabulary = Set(words(spoken))
        let novel = h.map { w in
            w.count > 1 && !filler.contains(w) && !w.contains(where: \.isNumber) && !vocabulary.contains { close(w, $0) }
        }
        for i in h.indices where novel[i] {
            // One clear command word, or two unfamiliar words close together (one alone is a mishearing).
            if commands.contains(h[i]) || novel[(i + 1)..<min(i + 3, h.count)].contains(true) {
                return h[i...].joined(separator: " ")
            }
        }
        return nil
    }
}
