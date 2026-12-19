#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import AppIntents

/// "Stop" button on the Live Activity: disconnect from the camera and stop
/// location until Koko is opened again. Runs in the app's process (launching
/// it in the background if needed); ending the activities here as well means
/// the button works even if the app can't act on it.
public struct StopKokoIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Stop Koko"
    public static let description = IntentDescription("Disconnects from the camera and stops sending locations until you open Koko again.")

    public init() {}

    public func perform() async throws -> some IntentResult {
        await KokoActivityControl.stop()
        for activity in Activity<CameraActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}

/// The app registers what "Stop" does; the extension leaves it unset.
@MainActor
public enum KokoActivityControl {
    public static var onStop: (@MainActor () async -> Void)?

    static func stop() async {
        await onStop?()
    }
}
#endif
