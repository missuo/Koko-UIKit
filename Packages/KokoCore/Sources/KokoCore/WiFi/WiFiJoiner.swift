import FujiBLE
import FujiPTP
import Foundation
import Network
#if os(iOS)
import NetworkExtension
#endif

public enum WiFiJoinError: Error, Sendable, CustomStringConvertible {
    case userDenied
    case notJoined(String)
    case noWiFiInterface
    case unsupported

    public var description: String {
        switch self {
        case .userDenied: "Joining the camera's Wi-Fi was declined"
        case .notJoined(let ssid): "Could not join \(ssid)"
        case .noWiFiInterface: "Wi-Fi is not available"
        case .unsupported: "Joining Wi-Fi networks is not supported here"
        }
    }
}

/// Joins camera access points and finds the Wi-Fi interface for socket binding.
public enum WiFiJoiner {
    /// Join (or confirm already joined) the camera's access point.
    ///
    /// `joinOnce` stays false: with true, iOS drops the network as soon as
    /// Koko leaves the foreground, which would kill background downloads.
    public static func join(_ credentials: WiFiCredentials) async throws {
        #if os(iOS)
        if await currentSSID() == credentials.ssid {
            Log.wifi.info("already on \(credentials.ssid)")
            return
        }
        let configuration = if let password = credentials.password {
            NEHotspotConfiguration(ssid: credentials.ssid, passphrase: password, isWEP: false)
        } else {
            NEHotspotConfiguration(ssid: credentials.ssid)
        }
        configuration.joinOnce = false
        Log.wifi.info("joining \(credentials.ssid)")
        do {
            try await NEHotspotConfigurationManager.shared.apply(configuration)
        } catch let error as NSError where error.domain == NEHotspotConfigurationErrorDomain {
            switch NEHotspotConfigurationError(rawValue: error.code) {
            case .alreadyAssociated: break
            case .userDenied: throw WiFiJoinError.userDenied
            default: throw WiFiJoinError.notJoined("\(credentials.ssid): \(error.localizedDescription)")
            }
        }
        // apply() can return before the association finished.
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await currentSSID() == credentials.ssid {
                Log.wifi.info("joined \(credentials.ssid)")
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw WiFiJoinError.notJoined(credentials.ssid)
        #else
        throw WiFiJoinError.unsupported
        #endif
    }

    /// Forget the camera network so the phone goes back to its usual Wi-Fi.
    public static func leave(ssid: String) {
        #if os(iOS)
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        Log.wifi.info("left \(ssid)")
        #endif
    }

    public static func currentSSID() async -> String? {
        #if os(iOS)
        await NEHotspotNetwork.fetchCurrent()?.ssid
        #else
        nil
        #endif
    }

    /// Index of the Wi-Fi interface once it has a usable path. Binding the
    /// PTP sockets to it keeps traffic off cellular: the camera network has
    /// no internet, so iOS would otherwise prefer cellular for new sockets.
    public static func wifiInterfaceIndex(timeout: Duration = .seconds(10)) async throws -> UInt32 {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        defer { monitor.cancel() }
        let index: UInt32? = try await withThrowingTaskGroup(of: UInt32?.self) { group in
            group.addTask {
                let paths = AsyncStream<NWPath> { continuation in
                    monitor.pathUpdateHandler = { continuation.yield($0) }
                    monitor.start(queue: DispatchQueue(label: "sb.moe.koko.path"))
                }
                for await path in paths where path.status == .satisfied {
                    if let wifi = path.availableInterfaces.first(where: { $0.type == .wifi }) {
                        return UInt32(wifi.index)
                    }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let index else { throw WiFiJoinError.noWiFiInterface }
        return index
    }

    /// Socket hook for `PTPConnectOptions.configureSocket`.
    public static func binding(toInterface index: UInt32?) -> (@Sendable (Int32) -> Int32)? {
        guard let index else { return nil }
        return SocketBinding.interface(index: index)
    }
}
