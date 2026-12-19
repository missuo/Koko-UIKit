import Foundation
import Observation

public enum DownloadDestination: String, CaseIterable, Sendable {
    /// System photo library (keeps EXIF, pairs RAF with JPEG).
    case photos
    /// Koko's Documents folder (visible in the Files app).
    case files
}

/// User preferences, stored in UserDefaults.
@MainActor
@Observable
public final class Settings {
    @ObservationIgnored private let defaults: UserDefaults

    /// Name the camera shows for this phone.
    public var deviceName: String { didSet { defaults.set(deviceName, forKey: Keys.deviceName) } }
    public var geotaggingEnabled: Bool { didSet { defaults.set(geotaggingEnabled, forKey: Keys.geotagging) } }
    /// Seconds between the camera's location requests (Secure firmware).
    public var geotagInterval: Int { didSet { defaults.set(geotagInterval, forKey: Keys.geotagInterval) } }
    /// Fixes worse than this (metres) are not sent.
    public var maximumAccuracy: Double { didSet { defaults.set(maximumAccuracy, forKey: Keys.maximumAccuracy) } }
    /// Fixes older than this (seconds) are not sent.
    public var maximumFixAge: Double { didSet { defaults.set(maximumFixAge, forKey: Keys.maximumFixAge) } }
    public var syncCameraTime: Bool { didSet { defaults.set(syncCameraTime, forKey: Keys.syncTime) } }
    public var downloadDestination: DownloadDestination { didSet { defaults.set(downloadDestination.rawValue, forKey: Keys.destination) } }
    /// Ask the camera for a smartphone-sized JPEG instead of the original.
    public var downloadResized: Bool { didSet { defaults.set(downloadResized, forKey: Keys.resized) } }
    /// Save RAF files when present (paired with the JPEG in Photos).
    public var includeRAW: Bool { didSet { defaults.set(includeRAW, forKey: Keys.includeRAW) } }
    public var liveActivityEnabled: Bool { didSet { defaults.set(liveActivityEnabled, forKey: Keys.liveActivity) } }
    /// Developer: camera address for Wi-Fi sessions (vcam in the Simulator). Empty = 192.168.0.1.
    public var cameraHostOverride: String { didSet { defaults.set(cameraHostOverride, forKey: Keys.hostOverride) } }

    public var cameraHost: String {
        let trimmed = cameraHostOverride.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "192.168.0.1" : trimmed
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.deviceName: "Koko",
            Keys.geotagging: true,
            Keys.geotagInterval: 10,
            Keys.maximumAccuracy: 100.0,
            Keys.maximumFixAge: 120.0,
            Keys.syncTime: true,
            Keys.destination: DownloadDestination.photos.rawValue,
            Keys.resized: false,
            Keys.includeRAW: true,
            Keys.liveActivity: true,
            Keys.hostOverride: "",
        ])
        deviceName = defaults.string(forKey: Keys.deviceName) ?? "Koko"
        geotaggingEnabled = defaults.bool(forKey: Keys.geotagging)
        geotagInterval = defaults.integer(forKey: Keys.geotagInterval)
        maximumAccuracy = defaults.double(forKey: Keys.maximumAccuracy)
        maximumFixAge = defaults.double(forKey: Keys.maximumFixAge)
        syncCameraTime = defaults.bool(forKey: Keys.syncTime)
        downloadDestination = DownloadDestination(rawValue: defaults.string(forKey: Keys.destination) ?? "") ?? .photos
        downloadResized = defaults.bool(forKey: Keys.resized)
        includeRAW = defaults.bool(forKey: Keys.includeRAW)
        liveActivityEnabled = defaults.bool(forKey: Keys.liveActivity)
        cameraHostOverride = defaults.string(forKey: Keys.hostOverride) ?? ""
    }

    private enum Keys {
        static let deviceName = "deviceName"
        static let geotagging = "geotaggingEnabled"
        static let geotagInterval = "geotagInterval"
        static let maximumAccuracy = "maximumAccuracy"
        static let maximumFixAge = "maximumFixAge"
        static let syncTime = "syncCameraTime"
        static let destination = "downloadDestination"
        static let resized = "downloadResized"
        static let includeRAW = "includeRAW"
        static let liveActivity = "liveActivityEnabled"
        static let hostOverride = "KokoCameraHost"
    }
}
