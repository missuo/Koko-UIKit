import CoreBluetooth
import Foundation

/// What Koko remembers to prove it is the paired phone.
public struct FujiPairing: Sendable, Codable, Hashable {
    public var variant: FujiVariant
    /// Basic: advertisement token (sent on every connect). Secure: serial (informational).
    public var identifier: [UInt8]

    public init(variant: FujiVariant, identifier: [UInt8]) {
        self.variant = variant
        self.identifier = identifier
    }

    public init(_ advertisement: FujiAdvertisement) {
        self.init(variant: advertisement.variant, identifier: advertisement.identifier)
    }
}

public struct CameraInfo: Sendable, Hashable, Codable {
    public var name: String?
    public var firmware: String?
    public var lensName: String?
    public var lensFirmware: String?

    public init(name: String? = nil, firmware: String? = nil, lensName: String? = nil, lensFirmware: String? = nil) {
        self.name = name
        self.firmware = firmware
        self.lensName = lensName
        self.lensFirmware = lensFirmware
    }
}

public struct WiFiCredentials: Sendable, Hashable, Codable {
    public var ssid: String
    /// nil when the camera's access point is open.
    public var password: String?

    public init(ssid: String, password: String?) {
        self.ssid = ssid
        self.password = password
    }
}

public enum HandshakeStep: Sendable, Equatable {
    case discoveringServices
    /// Secure: waiting for iOS bonding (the system pairing alert).
    case bonding
    case sendingToken
    case identifying
    case subscribing
    case configuring
    case ready
}

public enum FujiLinkEvent: Sendable {
    /// The camera asks for a location (it does so every sync interval).
    case geotagRequested
    /// The camera finished configuring and wants the time (handled automatically when enabled).
    case timeRequested
    /// Indication 1: Wi-Fi access point state (`1` = up, `2` = starting, `0` = idle).
    case accessPointState(UInt8)
    case other(GATTNotification)
}

/// A handshaken Fujifilm camera.
public actor FujiCameraLink {
    public nonisolated let client: GATTClient
    public nonisolated let pairing: FujiPairing
    public nonisolated let events = Broadcaster<FujiLinkEvent>(bufferingPolicy: .bufferingNewest(32))

    private let log: (@Sendable (String) -> Void)?
    private var pump: Task<Void, Never>?
    /// Reply to the camera's time request with this zone's wall clock (nil = don't).
    private var timeSyncZone: TimeZone?

    private init(client: GATTClient, pairing: FujiPairing, timeSyncZone: TimeZone?, log: (@Sendable (String) -> Void)?) {
        self.client = client
        self.pairing = pairing
        self.timeSyncZone = timeSyncZone
        self.log = log
    }

    // MARK: Handshake

    /// Run the pairing handshake on a freshly connected client.
    ///
    /// - Parameters:
    ///   - clientName: shown on the camera's paired-device list.
    ///   - syncInterval: Secure only: seconds between the camera's location requests.
    ///   - timeSyncZone: answer the camera's time request automatically (nil to skip).
    public static func establish(
        client: GATTClient,
        pairing: FujiPairing,
        clientName: String,
        syncInterval: UInt16 = 10,
        timeSyncZone: TimeZone? = .current,
        log: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (HandshakeStep) -> Void)? = nil
    ) async throws -> FujiCameraLink {
        let link = FujiCameraLink(client: client, pairing: pairing, timeSyncZone: timeSyncZone, log: log)
        do {
            try await link.handshake(clientName: clientName, syncInterval: syncInterval, progress: progress)
        } catch {
            await link.stop()
            throw error
        }
        return link
    }

    private func handshake(clientName: String, syncInterval: UInt16, progress: (@Sendable (HandshakeStep) -> Void)?) async throws {
        progress?(.discoveringServices)
        try await client.discover()
        log?("services: \(await client.serviceSummary())")
        // Listen before subscribing so the first request is not missed.
        startPump()

        switch pairing.variant {
        case .secure:
            try await secureHandshake(clientName: clientName, syncInterval: syncInterval, progress: progress)
        case .basic:
            try await basicHandshake(clientName: clientName, progress: progress)
        }
        progress?(.ready)
        log?("handshake complete (\(pairing.variant.rawValue))")
    }

    /// Secure firmware (furble `FujifilmSecure::_connect`):
    /// read STATUS (encrypted: triggers bonding) → write STATUS ack →
    /// identity → 13 subscriptions → geotag sync interval.
    private func secureHandshake(clientName: String, syncInterval: UInt16, progress: (@Sendable (HandshakeStep) -> Void)?) async throws {
        progress?(.bonding)
        // Generous timeout: the user has to tap "Pair" in the system alert.
        let status = try await client.read(FujiGATT.SecurePair.status, timeout: .seconds(90))
        log?("status \(status.hex)")
        guard let ack = FujiAdvertisement.secureAck(forStatus: status) else {
            throw BLEError.handshake("unexpected status \(status.hex)")
        }
        log?("→ write status ack \(ack.hex)")
        try await client.write(ack, to: FujiGATT.SecurePair.status)

        progress?(.identifying)
        log?("→ write identity \"\(clientName)\"")
        try await client.write(Data(clientName.utf8), to: FujiGATT.Pair.identity)

        progress?(.subscribing)
        log?("→ subscribe")
        let required: [CBUUID] = [
            FujiGATT.Config.indication1, FujiGATT.Config.indication2,
            FujiGATT.Config.notification1, FujiGATT.Config.geotagRequest,
        ]
        let optional: [CBUUID] = [
            FujiGATT.Not3.notification3, FujiGATT.NotX.wifiSSID, FujiGATT.NotX.notification5,
            FujiGATT.Config.notification6, FujiGATT.NotX.notification7, FujiGATT.NotX.notification8,
            FujiGATT.NotX.notification9, FujiGATT.NotX.notification10,
        ]
        for uuid in required {
            log?("→ subscribe \(uuid.uuidString)")
            try await client.setNotify(true, for: uuid)
        }
        for uuid in optional { await subscribeIfPossible(uuid) }
        try await client.setNotify(true, for: FujiGATT.NotX.geotagSyncInterval)

        progress?(.configuring)
        log?("→ write geotag sync interval \(syncInterval)s")
        try await client.write(FujiPackets.geotagSyncInterval(seconds: syncInterval), to: FujiGATT.NotX.geotagSyncInterval)
    }

    /// Basic firmware (furble `FujifilmBasic::_connect`):
    /// token → identity → IND1, IND2, NOT1, geotag request, IND3.
    private func basicHandshake(clientName: String, progress: (@Sendable (HandshakeStep) -> Void)?) async throws {
        progress?(.sendingToken)
        guard pairing.identifier.count == 4 else { throw BLEError.handshake("missing pairing token") }
        try await client.write(Data(pairing.identifier), to: FujiGATT.Pair.token)

        progress?(.identifying)
        try await client.write(Data(clientName.utf8), to: FujiGATT.Pair.identity)

        progress?(.subscribing)
        try await client.setNotify(true, for: FujiGATT.Config.indication1)
        try await client.setNotify(true, for: FujiGATT.Config.indication2)
        try await client.setNotify(true, for: FujiGATT.Config.notification1)
        try await client.setNotify(true, for: FujiGATT.Config.geotagRequest)
        await subscribeIfPossible(FujiGATT.Config.indication3)
    }

    private func subscribeIfPossible(_ uuid: CBUUID) async {
        guard await client.canNotify(uuid) else { return }
        do {
            try await client.setNotify(true, for: uuid)
        } catch {
            log?("optional subscription \(uuid) failed: \(error)")
        }
    }

    // MARK: Events

    private func startPump() {
        let source = client.notifications.subscribe()
        pump = Task { [weak self] in
            for await notification in source {
                guard let self else { return }
                await self.handle(notification)
            }
            self?.events.finish()
        }
    }

    private func handle(_ n: GATTNotification) async {
        let bytes = [UInt8](n.value)
        switch n.characteristic {
        case FujiGATT.Config.geotagRequest where bytes.starts(with: FujiGATT.Signal.geotagRequested):
            events.yield(.geotagRequested)
        case FujiGATT.Config.notification1 where bytes.starts(with: FujiGATT.Signal.configured):
            events.yield(.timeRequested)
            if let zone = timeSyncZone {
                do {
                    try await syncTime(.now, timeZone: zone)
                } catch {
                    log?("time sync failed: \(error)")
                }
            }
        case FujiGATT.Config.indication1:
            events.yield(.accessPointState(bytes.first ?? 0))
        default:
            events.yield(.other(n))
        }
    }

    public func setTimeSyncZone(_ zone: TimeZone?) {
        timeSyncZone = zone
    }

    public func stop() {
        pump?.cancel()
        pump = nil
    }

    // MARK: Features

    public func sendGeotag(_ fix: GeoFix) async throws {
        try await client.write(FujiPackets.geotag(fix), to: FujiGATT.Geotag.location)
    }

    /// Set the camera clock. libfuji sends the phone's local wall time.
    public func syncTime(_ date: Date = .now, timeZone: TimeZone = .current) async throws {
        try await client.write(FujiPackets.dateTime(date, timeZone: timeZone), to: FujiGATT.Time.dateTime)
        log?("time synced (\(timeZone.identifier))")
    }

    public func setGeotagSyncInterval(seconds: UInt16) async throws {
        guard pairing.variant == .secure else { return }
        try await client.write(FujiPackets.geotagSyncInterval(seconds: seconds), to: FujiGATT.NotX.geotagSyncInterval)
    }

    public func deviceInfo() async -> CameraInfo {
        func string(_ uuid: CBUUID) async -> String? {
            guard await client.has(uuid), let data = try? await client.read(uuid) else { return nil }
            let s = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        return CameraInfo(
            name: await string(FujiGATT.Standard.deviceName),
            firmware: await string(FujiGATT.Standard.firmwareRevision),
            lensName: await string(FujiGATT.Lens.name),
            lensFirmware: await string(FujiGATT.Lens.firmwareVersion)
        )
    }

    public func shutter(_ action: ShutterAction) async throws {
        try await client.write(FujiPackets.shutterCommand, to: FujiGATT.Shutter.command)
        try await client.write(FujiPackets.shutter(action), to: FujiGATT.Shutter.command)
    }

    /// Read the access-point credentials and ask the camera to start it.
    /// Returns once the camera reports the access point is up.
    public func prepareWiFi(timeout: Duration = .seconds(20)) async throws -> WiFiCredentials {
        let ssidData = try await client.read(FujiGATT.NotX.wifiSSID)
        let ssid = String(decoding: ssidData.prefix { $0 != 0 }, as: UTF8.self)
        guard !ssid.isEmpty else { throw BLEError.handshake("camera reported no Wi-Fi SSID") }
        var password: String?
        if await client.has(FujiGATT.NotX.wifiPassword), let data = try? await client.read(FujiGATT.NotX.wifiPassword) {
            let value = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            password = value.isEmpty ? nil : value
        }
        log?("wifi ssid \(ssid) password \(password == nil ? "none" : "set")")

        // Listen first: the indication can arrive right after the trigger.
        let states = events.subscribe()
        // XApp releases the shutter first, in case it was left half-pressed.
        try? await shutter(.release)
        try await Task.sleep(for: .milliseconds(300))
        try await client.write(Data(FujiGATT.Signal.wifiTrigger), to: FujiGATT.Shutter.wifiTrigger)

        // IND1 goes 2 (starting) → 1 (access point up); X-S20 takes ~8 s. libfuji
        // joins even without the signal, so a timeout only gets logged: the join
        // itself shows whether the access point is there.
        let ready = await firstSignal(within: timeout, [
            { [log] in
                for await event in states {
                    if case .accessPointState(let value) = event {
                        log?("access point state \(value)")
                        if value == 1 { return true }
                    }
                }
                return false
            },
            { [client, log] in
                guard await client.has(FujiGATT.NotX.notification9) else { return false }
                var last: UInt8?
                while !Task.isCancelled {
                    if let value = try? await client.read(FujiGATT.NotX.notification9), let first = value.first {
                        if first != last { log?("NOT9 \(value.hex)"); last = first }
                        if first == 1 { return true }
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                return false
            },
        ])
        if !ready { log?("no access-point-ready signal after \(timeout); joining anyway") }
        return WiFiCredentials(ssid: ssid, password: password)
    }
}

/// True as soon as any watcher reports true; false once `timeout` passes or
/// every watcher gave up. Watchers still running are cancelled, so one that
/// never returns (a notification listener) cannot hold the caller.
func firstSignal(within timeout: Duration, _ watchers: [@Sendable () async -> Bool]) async -> Bool {
    await withTaskGroup(of: Bool?.self) { group in
        for watcher in watchers { group.addTask { await watcher() } }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil   // timed out
        }
        var pending = watchers.count
        defer { group.cancelAll() }
        while let value = await group.next() {
            switch value {
            case true?: return true
            case nil: return false
            case false?:
                pending -= 1
                if pending == 0 { return false }
            }
        }
        return false
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
