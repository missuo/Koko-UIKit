import CoreLocation
import FujiBLE
import Foundation
import MapKit
import Observation

/// Supplies locations for the camera while a camera link is up.
///
/// Uses the async CoreLocation API: `CLServiceSession` holds the "Always"
/// authorization goal, `CLBackgroundActivitySession` keeps updates flowing
/// in the background, `CLLocationUpdate.liveUpdates` delivers fixes.
/// Coordinates stay WGS-84 (no GCJ-02 shifting): cameras store WGS-84.
@MainActor
@Observable
public final class GeotagService {
    public enum Status: Equatable, Sendable {
        case off
        case waitingForFix
        case active
        case denied
        /// Running, but location is limited to while-in-use.
        case foregroundOnly
    }

    public private(set) var status: Status = .off
    public private(set) var latestLocation: CLLocation?
    public private(set) var placeName: String?

    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored private var serviceSession: CLServiceSession?
    @ObservationIgnored private var backgroundSession: CLBackgroundActivitySession?
    #endif
    @ObservationIgnored private var lastGeocoded: CLLocation?
    @ObservationIgnored private var geocodeTask: Task<Void, Never>?
    @ObservationIgnored private let manager = CLLocationManager()

    public init() {}

    public var isRunning: Bool { updatesTask != nil }

    /// Begin receiving locations. Prompts for authorization the first time.
    public func start() {
        guard updatesTask == nil else { return }
        Log.geotag.info("location updates start")
        #if os(iOS)
        serviceSession = CLServiceSession(authorization: .always)
        backgroundSession = CLBackgroundActivitySession()
        #endif
        status = .waitingForFix
        // Seed with the system's cached fix; `fix(...)` checks its age.
        if let cached = manager.location { accept(cached) }

        updatesTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
                    guard let self, !Task.isCancelled else { return }
                    self.handle(update)
                }
            } catch {
                Log.geotag.error("location updates failed: \(error)")
            }
        }
    }

    public func stop() {
        guard updatesTask != nil else { return }
        Log.geotag.info("location updates stop")
        updatesTask?.cancel()
        updatesTask = nil
        geocodeTask?.cancel()
        #if os(iOS)
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
        #endif
        status = .off
    }

    /// A fix good enough to give the camera, or nil.
    public func fix(maximumAge: TimeInterval, maximumAccuracy: CLLocationAccuracy, now: Date = .now) -> GeoFix? {
        guard let location = latestLocation else { return nil }
        guard now.timeIntervalSince(location.timestamp) <= maximumAge else { return nil }
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= maximumAccuracy else { return nil }
        return GeoFix(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.verticalAccuracy >= 0 ? location.altitude : 0,
            timestamp: location.timestamp
        )
    }

    private func handle(_ update: CLLocationUpdate) {
        if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
            status = .denied
            return
        }
        if let location = update.location {
            accept(location)
            #if os(iOS)
            status = manager.authorizationStatus == .authorizedWhenInUse ? .foregroundOnly : .active
            #else
            status = .active
            #endif
        } else if update.locationUnavailable, status != .denied {
            status = .waitingForFix
        }
    }

    private func accept(_ location: CLLocation) {
        if let latest = latestLocation, latest.timestamp > location.timestamp { return }
        latestLocation = location
        reverseGeocodeIfNeeded(location)
    }

    /// Place names are for the UI and Live Activity only; refresh when the
    /// phone moved more than 1 km.
    private func reverseGeocodeIfNeeded(_ location: CLLocation) {
        if let last = lastGeocoded, last.distance(from: location) < 1_000 { return }
        guard geocodeTask == nil, location.horizontalAccuracy >= 0, location.horizontalAccuracy < 500 else { return }
        lastGeocoded = location
        geocodeTask = Task { [weak self] in
            defer { self?.geocodeTask = nil }
            guard let request = MKReverseGeocodingRequest(location: location) else { return }
            do {
                let items = try await request.mapItems
                guard let self, let item = items.first else { return }
                self.placeName = item.addressRepresentations?.cityName ?? item.name
            } catch {
                Log.geotag.debug("reverse geocoding failed: \(error)")
            }
        }
    }
}
