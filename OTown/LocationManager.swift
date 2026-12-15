import Foundation
import CoreLocation
import Combine

@MainActor
final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var lastLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus
    @Published var locationError: String?

    private let manager = CLLocationManager()

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 15 // meters before firing another update
    }

    func requestWhenInUsePermission() {
        locationError = nil
        let status = manager.authorizationStatus
        authorizationStatus = status

        switch status {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
            if let current = manager.location {
                lastLocation = current
            }
        case .denied:
            locationError = "Location permission is denied. Enable it in Settings > Privacy & Security > Location Services."
        case .restricted:
            locationError = "Location access is restricted on this device."
        @unknown default:
            break
        }
    }

    func startUpdating() {
        requestWhenInUsePermission()
    }

    func stopUpdating() {
        manager.stopUpdatingLocation()
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                self.locationError = nil
                manager.startUpdatingLocation()
                if let current = manager.location {
                    self.lastLocation = current
                }
            case .denied:
                self.lastLocation = nil
                self.locationError = "Location permission is denied."
            case .restricted:
                self.lastLocation = nil
                self.locationError = "Location access is restricted."
            case .notDetermined:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            self.locationError = nil
            self.lastLocation = latest
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: Error
    ) {
        let clError = error as? CLError
        Task { @MainActor in
            // Ignore transient location-unknown errors while GPS acquires a fix
            if clError?.code == .locationUnknown {
                return
            }
            self.locationError = error.localizedDescription
        }
    }
}
