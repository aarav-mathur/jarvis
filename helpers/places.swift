// places — instant map lookups (Apple Maps data) for JARVIS. No browser, no API key.
//   places near "Name or address" [--what "restaurants"] [--miles 37] [--from "City, ST"]
//   places near here [--what "coffee"]
// --miles is how far the user said the place is from them; it picks between same-named places.
import CoreLocation
import Foundation
import MapKit

let usage = "usage: places near <name|address|here> [--what KIND] [--like KIND] [--miles N] [--from PLACE]"
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
let what = flag("--what"), like = flag("--like"), milesHint = flag("--miles").flatMap(Double.init), fromName = flag("--from")
guard args.first == "near", args.count > 1 else { print(usage); exit(2) }
let target = args.dropFirst().joined(separator: " ")

let meters = 1609.344
func miles(_ a: CLLocation, _ b: CLLocation) -> Double { a.distance(from: b) / meters }
func location(_ i: MKMapItem) -> CLLocation {
    CLLocation(latitude: i.placemark.coordinate.latitude, longitude: i.placemark.coordinate.longitude)
}
func describe(_ i: MKMapItem) -> String {
    let p = i.placemark
    let street = [p.subThoroughfare, p.thoroughfare].compactMap { $0 }.joined(separator: " ")
    let kind = i.pointOfInterestCategory?.rawValue.replacingOccurrences(of: "MKPOICategory", with: "") ?? ""
    return [i.name ?? "?", kind, [street, p.locality ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")]
        .filter { !$0.isEmpty }.joined(separator: " | ")
}

func wait(_ done: () -> Bool) {
    let limit = Date().addingTimeInterval(10)
    while !done() && Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
}
func run(_ search: MKLocalSearch) -> [MKMapItem] {
    var out: [MKMapItem]?
    search.start { r, e in
        if let e = e as? MKError, e.code != .placemarkNotFound { FileHandle.standardError.write("maps: \(e.localizedDescription)\n".data(using: .utf8)!) }
        out = r?.mapItems ?? []
    }
    wait { out != nil }
    return out ?? []
}
func search(_ q: String, around c: CLLocation?, radiusMiles: Double, strict: Bool = false) -> [MKMapItem] {
    let r = MKLocalSearch.Request()
    r.naturalLanguageQuery = q
    if let c { r.region = MKCoordinateRegion(center: c.coordinate, latitudinalMeters: radiusMiles * 2 * meters,
                                             longitudinalMeters: radiusMiles * 2 * meters) }
    if strict, c != nil, #available(macOS 15.0, *) { r.regionPriority = .required }
    return run(MKLocalSearch(request: r))
}
func geocode(_ s: String) -> CLLocation? {
    var out: CLLocation?; var finished = false
    CLGeocoder().geocodeAddressString(s) { p, _ in out = p?.first?.location; finished = true }
    wait { finished }
    return out
}

// Where the user is: --from, else what the JARVIS app last saved.
var here: CLLocation?
if let fromName { here = geocode(fromName) }
if here == nil,
   let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/.jarvis/location.json"),
   let o = try? JSONSerialization.jsonObject(with: d) as? [String: Double], let lat = o["lat"], let lon = o["lon"] {
    here = CLLocation(latitude: lat, longitude: lon)
}

/// Letter-pair overlap, so a misheard name ("Dudka") still ranks the close one first.
func similarity(_ a: String, _ b: String) -> Double {
    func pairs(_ s: String) -> Set<String> {
        let c = Array(s.lowercased().filter { $0.isLetter || $0.isNumber })
        return Set(c.indices.dropLast().map { String(c[$0...($0 + 1)]) })
    }
    let x = pairs(a), y = pairs(b)
    return x.isEmpty || y.isEmpty ? 0 : 2 * Double(x.intersection(y).count) / Double(x.count + y.count)
}

/// "Dudka Indian Cuisine" is told apart by "Dudka"; the other words match half the restaurants around.
let generic: Set<String> = ["the", "indian", "cuisine", "restaurant", "cafe", "bar", "grill", "kitchen", "house",
                            "food", "of", "and"]
func distinct(_ s: String) -> [String] {
    let w = s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    let d = w.filter { !generic.contains($0) }
    return d.isEmpty ? w : d
}
func nameMatch(_ candidate: String, _ asked: String) -> Double {
    let want = distinct(asked), have = distinct(candidate)
    return want.map { w in have.map { similarity(w, $0) }.max() ?? 0 }.reduce(0, +) / Double(max(want.count, 1))
}
/// The point `d` miles from `c` on compass bearing `deg`.
func offset(_ c: CLLocation, miles d: Double, bearing deg: Double) -> CLLocation {
    let lat = c.coordinate.latitude, rad = deg * .pi / 180
    return CLLocation(latitude: lat + d * cos(rad) / 69,
                      longitude: c.coordinate.longitude + d * sin(rad) / (69 * cos(lat * .pi / 180)))
}

var anchor: CLLocation
var anchorName = "you"
if ["here", "me", "my location"].contains(target.lowercased()) {
    guard let here else { print("Location unknown. Ask which city the user is in, then use --from."); exit(1) }
    anchor = here
} else {
    let radius = max(60, (milesHint ?? 0) * 1.5)
    // Only places within reach of the user: a same-named spot on another continent is never what they meant.
    func local(_ q: String) -> [MKMapItem] {
        search(q, around: here, radiusMiles: radius, strict: true)
            .filter { i in here.map { miles($0, location(i)) <= max(100, radius * 1.5) } ?? true }
    }
    var found = local(target)
    let words = target.split(separator: " ")
    // Misheard or misspelt: widen the net, then let spelling and distance rank what comes back.
    if !found.contains(where: { nameMatch($0.name ?? "", target) > 0.75 }) {
        if words.count > 1 { found += local(words.dropFirst().joined(separator: " ")) }
        found += local(target + " restaurant")
        if let like { found += local(like) }
        // "It's 37 miles from here": the direction is unknown, so look all the way round at that distance.
        if let here, let d = milesHint, d > 8 {
            for bearing in stride(from: 0.0, to: 360, by: 45) {
                found += search(like ?? target, around: offset(here, miles: d, bearing: bearing),
                                radiusMiles: d * 0.4, strict: true)
            }
        }
    }
    func score(_ i: MKMapItem) -> Double {
        var s = nameMatch(i.name ?? "", target) * 3
        if let here {
            let d = miles(here, location(i))
            s -= milesHint.map { abs(d - $0) / max($0, 10) } ?? min(d / 100, 2)
        }
        return s
    }
    var seen = Set<String>()
    let ranked = found.filter { seen.insert(describe($0)).inserted }.sorted { score($0) > score($1) }
    if let best = ranked.first {
        anchor = location(best)
        anchorName = best.name ?? target
        if nameMatch(best.name ?? "", target) < 0.45 {
            print("WEAK MATCH: nothing clearly called \"\(target)\". Say so, name your guess, and ask them to confirm or spell it.")
        }
        print("PLACE: \(describe(best))" + (here.map { String(format: " | %.0f miles from user", miles($0, anchor)) } ?? ""))
        if ranked.count > 1 {
            print("Other possible matches: " + ranked.dropFirst().prefix(3).map { i in
                describe(i) + (here.map { String(format: " (%.0f mi)", miles($0, location(i))) } ?? "") }.joined(separator: "; "))
        }
    } else if let a = geocode(target), here.map({ miles($0, a) <= max(100, radius * 1.5) }) ?? true {
        anchor = a
        anchorName = target
        print("PLACE: \(target)")
    } else {
        print("Nothing like \"\(target)\" nearby. Retry once with --like \"<kind of place, e.g. Indian restaurant>\" or another spelling; else ask the user."); exit(1)
    }
}

let items: [MKMapItem]
if let what {
    items = search(what, around: anchor, radiusMiles: 3)
} else {
    let r = MKLocalPointsOfInterestRequest(center: anchor.coordinate, radius: 1600)
    r.pointOfInterestFilter = MKPointOfInterestFilter(including: [.restaurant, .cafe, .bakery, .park, .museum,
        .movieTheater, .theater, .amusementPark, .aquarium, .zoo, .winery, .library, .beach, .nationalPark])
    items = run(MKLocalSearch(request: r))
}
let nearby = items.map { ($0, miles(anchor, location($0))) }.filter { $0.1 > 0.01 && $0.1 < 15 }.sorted { $0.1 < $1.1 }
print("\nNEARBY \(what ?? "places") (closest first):")
if nearby.isEmpty { print("none found") }
for (i, d) in nearby.prefix(12) { print(String(format: "- %.1f mi | ", d) + describe(i)) }
let q = (what ?? "things to do").addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "places"
print(String(format: "\nMAP: https://www.google.com/maps/search/%@/@%.5f,%.5f,15z", q, anchor.coordinate.latitude, anchor.coordinate.longitude))

// Put the same results on screen as a card (the app picks it up).
func symbol(_ i: MKMapItem) -> String {
    switch i.pointOfInterestCategory {
    case .restaurant?: return "fork.knife"
    case .cafe?, .bakery?: return "cup.and.saucer.fill"
    case .park?, .nationalPark?, .beach?: return "leaf.fill"
    case .museum?, .library?: return "building.columns.fill"
    case .movieTheater?, .theater?: return "film.fill"
    case .amusementPark?, .aquarium?, .zoo?: return "ticket.fill"
    default: return "mappin"
    }
}
if !nearby.isEmpty {
    let rows: [[String: String]] = nearby.prefix(6).map { i, d in
        let query = ((i.name ?? "") + " " + (i.placemark.title ?? "")).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return ["icon": symbol(i), "title": i.name ?? "?", "detail": [i.placemark.thoroughfare, i.placemark.locality].compactMap { $0 }.joined(separator: ", "),
                "value": String(format: "%.1f mi", d), "url": "https://www.google.com/maps/search/" + query]
    }
    let card: [String: Any] = ["title": what ?? "Nearby", "subtitle": "Near " + anchorName, "icon": "mappin.and.ellipse", "items": rows]
    let box = NSHomeDirectory() + "/.jarvis/cards"
    try? FileManager.default.createDirectory(atPath: box, withIntermediateDirectories: true)
    if let d = try? JSONSerialization.data(withJSONObject: card) {
        try? d.write(to: URL(fileURLWithPath: box + "/places.json"), options: .atomic)
    }
}
