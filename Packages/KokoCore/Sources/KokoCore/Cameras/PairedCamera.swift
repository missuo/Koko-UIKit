import FujiBLE
import Foundation

/// A camera Koko has paired with over Bluetooth (or added for Wi-Fi only).
public struct PairedCamera: Codable, Sendable, Hashable, Identifiable {
    /// CoreBluetooth peripheral identifier (stable per phone), or a random id for Wi-Fi-only cameras.
    public var id: UUID
    /// User-visible name ("X-S20"); starts as the advertised name.
    public var name: String
    /// nil for cameras used only through the camera's own Wi-Fi menu.
    public var pairing: FujiPairing?
    public var info: CameraInfo?
    /// Last access-point credentials the camera handed over (lets Koko rejoin
    /// faster and supports Wi-Fi-only use).
    public var wifi: WiFiCredentials?
    public var addedAt: Date
    public var lastConnectedAt: Date?
    /// Model as reported by PTP ("X-S20"), once a Wi-Fi session happened.
    public var model: String?

    public init(id: UUID, name: String, pairing: FujiPairing?, addedAt: Date = .now) {
        self.id = id
        self.name = name
        self.pairing = pairing
        self.addedAt = addedAt
    }

    public var usesBluetooth: Bool { pairing != nil }
    /// Stable key for the download index: the model plus id.
    public var indexKey: String { id.uuidString }
}
