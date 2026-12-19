import FujiBLE
import FujiPTP
import Darwin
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
    case unreachable(String)

    public var description: String {
        switch self {
        case .userDenied: "Joining the camera's Wi-Fi was declined"
        case .notJoined(let ssid): "Could not join \(ssid). If the camera's Wi-Fi screen is still open, press BACK on the camera and try again."
        case .noWiFiInterface: "Wi-Fi is not available"
        case .unsupported: "Joining Wi-Fi networks is not supported here"
        case .unreachable(let host): "Joined the camera's Wi-Fi but couldn't reach it at \(host). Check that Koko is allowed in Settings › Privacy & Security › Local Network, then try again."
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
        // apply() can return before the association finished; cameras can be slow.
        let deadline = ContinuousClock.now + .seconds(30)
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
    /// The IPv4 address the phone has on an interface (by index, else en0), if any.
    public static func ipv4Address(interface index: UInt32?) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        let ifName: String
        if let index, if_indextoname(index, &name) != nil {
            ifName = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        } else {
            ifName = "en0"
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == ifName else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if !value.hasPrefix("169.254.") { return value }
        }
        return nil
    }

    /// Wait until DHCP on the camera network gave the phone an address.
    public static func waitForAddress(interface index: UInt32?, timeout: Duration = .seconds(15)) async -> String? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let address = ipv4Address(interface: index) { return address }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    public static func binding(toInterface index: UInt32?) -> (@Sendable (Int32) -> Int32)? {
        guard let index else { return nil }
        return SocketBinding.interface(index: index)
    }
}
