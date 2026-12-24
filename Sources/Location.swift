import CoreLocation

/// Keeps ~/.jarvis/location.json current so `places` knows where "here" is.
final class LocationKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestWhenInUseAuthorization()
        update()
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.update() }
    }

    private func update() { manager.requestLocation() }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Log.write("location permission: \(m.authorizationStatus.rawValue)")
        update()
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate,
              let d = try? JSONSerialization.data(withJSONObject: ["lat": c.latitude, "lon": c.longitude]) else { return }
        try? d.write(to: URL(fileURLWithPath: Brain.workDir + "/location.json"), options: .atomic)
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        Log.write("location unavailable: \(error.localizedDescription)")
    }
}
