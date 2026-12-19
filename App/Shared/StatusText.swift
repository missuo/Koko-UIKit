import FujiBLE
import FujiPTP
import KokoCore
import UIKit

/// User-facing wording for model states.
enum StatusText {
    static func ble(_ phase: CameraCoordinator.BLEPhase) -> (String, UIColor) {
        switch phase {
        case .idle: (String(localized: "Not connected"), .secondaryLabel)
        case .bluetoothUnavailable(let reason): (reason, .systemOrange)
        case .waiting: (String(localized: "Waiting for the camera — turn it on"), .secondaryLabel)
        case .handshaking(let step): (handshake(step), .systemBlue)
        case .ready: (String(localized: "Connected"), .systemGreen)
        case .failed(let message): (message, .systemRed)
        }
    }

    static func handshake(_ step: HandshakeStep) -> String {
        switch step {
        case .discoveringServices: String(localized: "Connecting…")
        case .bonding: String(localized: "Confirm pairing in the system alert…")
        case .sendingToken: String(localized: "Pairing…")
        case .identifying: String(localized: "Identifying…")
        case .subscribing: String(localized: "Subscribing…")
        case .configuring: String(localized: "Configuring…")
        case .ready: String(localized: "Connected")
        }
    }

    static func wifi(_ phase: CameraCoordinator.WiFiPhase) -> String? {
        switch phase {
        case .off: nil
        case .preparing: String(localized: "Turning on the camera's Wi-Fi…")
        case .joining: String(localized: "Joining the camera's Wi-Fi…")
        case .connecting: String(localized: "Connecting to the camera…")
        case .ready(let state): String(localized: "Wi-Fi: \(cameraState(state))")
        case .failed(let message): message
        }
    }

    static func cameraState(_ state: PTPCameraState) -> String {
        switch state {
        case .waitingForAccess: String(localized: "waiting for access")
        case .multipleTransfer: String(localized: "sending selected images")
        case .fullAccess: String(localized: "browsing")
        case .pcAutoSave: String(localized: "PC AutoSave")
        case .remoteAccess: String(localized: "remote")
        case .remoteImageView: String(localized: "remote viewer")
        case .unknown(let raw): String(localized: "mode \(raw)")
        }
    }

    static func geotag(_ status: GeotagService.Status) -> String {
        switch status {
        case .off: String(localized: "Location off")
        case .waitingForFix: String(localized: "Waiting for location fix")
        case .active: String(localized: "Location active")
        case .denied: String(localized: "Location access denied")
        case .foregroundOnly: String(localized: "Location only while Koko is open — allow “Always”")
        }
    }

    static func relative(_ date: Date?) -> String? {
        guard let date else { return nil }
        return date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }

    static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }
}

extension UIViewController {
    func presentError(_ message: String, title: String = String(localized: "Something went wrong")) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
        present(alert, animated: true)
    }
}
