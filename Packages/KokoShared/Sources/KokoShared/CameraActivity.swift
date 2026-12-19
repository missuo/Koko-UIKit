import Foundation

#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Content of the Live Activity. The one definition shared by app and extension
/// (DESIGN.md §8.2).
///
/// Only semantic state lives here. Relative times ("12 s ago") are rendered by
/// the widget from `lastFixAt`, so the app never pushes just to tick a clock.
public struct CameraActivityState: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Hashable, Sendable {
        /// Connected; the camera is receiving locations.
        case geotagging
        /// Connected, but no location fix good enough to send yet.
        case waitingForFix
        /// Downloading photos over Wi-Fi.
        case transferring
        /// The user paused geotagging.
        case paused
    }

    public struct Transfer: Codable, Hashable, Sendable {
        public var completed: Int
        public var total: Int

        public init(completed: Int, total: Int) {
            self.completed = completed
            self.total = total
        }

        public var fraction: Double { total > 0 ? Double(completed) / Double(total) : 0 }
    }

    public var phase: Phase
    public var lastFixAt: Date?
    public var placeName: String?
    public var transfer: Transfer?

    public init(phase: Phase, lastFixAt: Date? = nil, placeName: String? = nil, transfer: Transfer? = nil) {
        self.phase = phase
        self.lastFixAt = lastFixAt
        self.placeName = placeName
        self.transfer = transfer
    }
}

#if canImport(ActivityKit) && os(iOS)
public struct CameraActivityAttributes: ActivityAttributes {
    public typealias ContentState = CameraActivityState

    /// Fixed for the lifetime of the activity.
    public var cameraID: UUID
    public var cameraName: String

    public init(cameraID: UUID, cameraName: String) {
        self.cameraID = cameraID
        self.cameraName = cameraName
    }
}
#endif
