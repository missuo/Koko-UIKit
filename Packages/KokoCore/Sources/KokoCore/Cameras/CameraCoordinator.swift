import CoreLocation
import FujiBLE
import FujiPTP
import Foundation
import Observation

/// Why a Wi-Fi session is open. The session stays up while any purpose holds it.
public enum WiFiPurpose: Hashable, Sendable {
    case gallery
    case remote
    case transfer
    case receive
}

/// Keeps the Bluetooth link to the active camera, answers its location
/// requests, and opens Wi-Fi (PTP/IP) sessions on demand.
///
///     BLE:  idle → waiting → handshaking → ready ─┐
///                    ▲                             │ disconnect
///                    └─────────────────────────────┘
///     WiFi: off → preparing → joining → connecting → ready ─┐
///            ▲                                               │ released / failed
///            └───────────────────────────────────────────────┘
@MainActor
@Observable
public final class CameraCoordinator {
    public enum BLEPhase: Equatable, Sendable {
        case idle
        case bluetoothUnavailable(String)
        /// A pending connect is armed; iOS connects when the camera wakes up.
        case waiting
        case handshaking(HandshakeStep)
        case ready
        case failed(String)
    }

    public enum WiFiPhase: Equatable, Sendable {
        case off
        case preparing
        case joining(String)
        case connecting
        case ready(PTPCameraState)
        case failed(String)
    }

    public private(set) var camera: PairedCamera?
    public private(set) var blePhase: BLEPhase = .idle
    public private(set) var wifiPhase: WiFiPhase = .off
    public private(set) var lastGeotagAt: Date?
    public private(set) var lastGeotagFix: GeoFix?
    public private(set) var geotagsSent = 0
    public private(set) var geotagsSkipped = 0
    public private(set) var connectedSince: Date?
    public private(set) var lastDisconnectAt: Date?
    public private(set) var sessionState: PTPSessionState?

    /// PTP events of the open Wi-Fi session, for galleries and transfers.
    @ObservationIgnored public let ptpEvents = Broadcaster<PTPEvent>(bufferingPolicy: .bufferingNewest(256))

    @ObservationIgnored private let central: BLECentral
    @ObservationIgnored private let store: CameraStore
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private let geotag: GeotagService
    @ObservationIgnored private var bleTask: Task<Void, Never>?
    @ObservationIgnored private var linkTask: Task<Void, Never>?
    @ObservationIgnored private(set) var link: FujiCameraLink?
    @ObservationIgnored private var session: PTPSession?
    @ObservationIgnored private var sessionOpening: Task<PTPSession, Error>?
    @ObservationIgnored private var sessionEventsTask: Task<Void, Never>?
    @ObservationIgnored private var wifiHolders: Set<WiFiPurpose> = []
    @ObservationIgnored private var idleCloseTask: Task<Void, Never>?
    @ObservationIgnored private var joinedSSID: String?

    public init(central: BLECentral, store: CameraStore, settings: Settings, geotag: GeotagService) {
        self.central = central
        self.store = store
        self.settings = settings
        self.geotag = geotag
    }

    public var isBluetoothReady: Bool { blePhase == .ready }
    public var hasWiFiSession: Bool { session != nil }

    // MARK: Bluetooth

    /// Make `camera` the active camera and keep a link to it.
    public func activate(_ camera: PairedCamera) {
        if self.camera?.id == camera.id, bleTask != nil {
            self.camera = camera
            return
        }
        deactivate()
        isStoppedByUser = false
        self.camera = camera
        store.setActive(camera.id)
        guard camera.usesBluetooth else { return }
        bleTask = Task { [weak self] in await self?.runBluetooth(cameraID: camera.id) }
    }

    /// Set by the Live Activity's Stop button: Bluetooth and location stay off
    /// until the app comes to the foreground again.
    public private(set) var isStoppedByUser = false

    public func stopUntilForeground() {
        guard let camera else { return }
        Log.ble.notice("stopped from the Live Activity")
        deactivate()
        self.camera = camera
        isStoppedByUser = true
    }

    public func resumeIfStopped() {
        guard isStoppedByUser, let camera else { return }
        isStoppedByUser = false
        Log.ble.notice("resuming after stop")
        activate(camera)
    }

    /// Take over a link the pairing flow just established.
    public func adopt(_ link: FujiCameraLink, for camera: PairedCamera) {
        deactivate()
        self.camera = camera
        store.setActive(camera.id)
        bleTask = Task { [weak self] in await self?.runBluetooth(cameraID: camera.id, initialLink: link) }
    }

    /// Drop the link and stop location updates.
    public func deactivate() {
        bleTask?.cancel()
        bleTask = nil
        linkTask?.cancel()
        linkTask = nil
        if let id = camera?.id { Task { await central.disconnect(id) } }
        link = nil
        blePhase = .idle
        connectedSince = nil
        geotag.stop()
        Task { await closeWiFi(reason: "camera deactivated") }
        camera = nil
    }

    /// Re-read settings that affect a live link (interval, time sync).
    public func applySettings() {
        guard let link else { return }
        let interval = UInt16(clamping: settings.geotagInterval)
        let zone: TimeZone? = settings.syncCameraTime ? .current : nil
        Task {
            await link.setTimeSyncZone(zone)
            try? await link.setGeotagSyncInterval(seconds: interval)
        }
        if settings.geotaggingEnabled, blePhase == .ready { geotag.start() } else if !settings.geotaggingEnabled { geotag.stop() }
    }

    private func runBluetooth(cameraID: UUID, initialLink: FujiCameraLink? = nil) async {
        var pendingLink = initialLink
        var failures = 0
        while !Task.isCancelled {
            guard let camera = store.camera(cameraID), let pairing = camera.pairing else { return }
            do {
                let link: FujiCameraLink
                if let adopted = pendingLink {
                    pendingLink = nil
                    link = adopted
                } else {
                    try await central.waitUntilPoweredOn()
                    blePhase = .waiting
                    Log.ble.info("waiting for \(camera.name)")
                    let client = try await central.connect(cameraID)
                    Log.ble.info("connected to \(camera.name)")
                    blePhase = .handshaking(.discoveringServices)
                    link = try await FujiCameraLink.establish(
                        client: client,
                        pairing: pairing,
                        clientName: settings.deviceName,
                        syncInterval: UInt16(clamping: settings.geotagInterval),
                        timeSyncZone: settings.syncCameraTime ? .current : nil,
                        log: { Log.ble.info($0) },
                        progress: { [weak self] step in Task { @MainActor in self?.blePhaseIfHandshaking(step) } }
                    )
                }
                failures = 0
                await linkReady(link, cameraID: cameraID)
                let reason = await link.client.waitForDisconnect()
                Log.ble.notice("disconnected from \(camera.name): \(reason)")
                linkLost()
                try await Task.sleep(for: .seconds(1))
            } catch is CancellationError {
                return
            } catch let error as BLEError {
                linkLost()
                switch error {
                case .poweredOff, .unauthorized, .unsupported:
                    blePhase = .bluetoothUnavailable(error.description)
                    await waitForBluetoothChange()
                case .unknownPeripheral:
                    blePhase = .failed("This camera needs to be paired again.")
                    return
                default:
                    failures += 1
                    blePhase = .failed(error.description)
                    Log.ble.error("link failed (\(failures)): \(error)")
                    await central.disconnect(cameraID)
                    try? await Task.sleep(for: .seconds(min(30, 2 * failures)))
                }
            } catch {
                linkLost()
                failures += 1
                blePhase = .failed(String(describing: error))
                try? await Task.sleep(for: .seconds(min(30, 2 * failures)))
            }
        }
    }

    private func blePhaseIfHandshaking(_ step: HandshakeStep) {
        if case .handshaking = blePhase { blePhase = .handshaking(step) }
    }

    private func waitForBluetoothChange() async {
        for await event in central.events.subscribe() {
            if case .stateChanged(.poweredOn) = event { return }
            if Task.isCancelled { return }
        }
    }

    private func linkReady(_ link: FujiCameraLink, cameraID: UUID) async {
        self.link = link
        blePhase = .ready
        connectedSince = .now
        store.update(cameraID) { $0.lastConnectedAt = .now }
        if settings.geotaggingEnabled { geotag.start() }
        // Answer right away with a recent fix: the camera only asks every interval.
        await answerGeotagRequest(link)

        let events = link.events.subscribe()
        linkTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .geotagRequested:
                    await self.answerGeotagRequest(link)
                case .timeRequested:
                    Log.ble.info("camera requested time")
                case .accessPointState(let value):
                    Log.ble.info("access point state \(value)")
                case .other(let n):
                    // Unmapped characteristics: logged to learn what the camera
                    // signals (e.g. "send to smartphone" from playback).
                    Log.ble.info("notify \(n.characteristic.uuidString) = \(n.value.map { String(format: "%02x", $0) }.joined())")
                }
            }
        }
        Task { [weak self] in
            let info = await link.deviceInfo()
            self?.store.update(cameraID) { $0.info = info }
            if let self, self.camera?.id == cameraID { self.camera = self.store.camera(cameraID) }
        }
    }

    private func linkLost() {
        linkTask?.cancel()
        linkTask = nil
        if link != nil { lastDisconnectAt = .now }
        link = nil
        connectedSince = nil
        geotag.stop()
    }

    private func answerGeotagRequest(_ link: FujiCameraLink) async {
        guard settings.geotaggingEnabled else { return }
        guard let fix = geotag.fix(maximumAge: settings.maximumFixAge, maximumAccuracy: settings.maximumAccuracy) else {
            geotagsSkipped += 1
            Log.geotag.debug("no usable fix for the camera")
            return
        }
        do {
            try await link.sendGeotag(fix)
            lastGeotagAt = .now
            lastGeotagFix = fix
            geotagsSent += 1
            Log.geotag.debug(String(format: "sent %.5f,%.5f", fix.latitude, fix.longitude))
        } catch {
            Log.geotag.error("sending location failed: \(error)")
        }
    }

    // MARK: Remote shutter (BLE)

    public func shutter(_ action: ShutterAction) async throws {
        guard let link else { throw BLEError.disconnected("camera not connected") }
        try await link.shutter(action)
    }

    // MARK: Wi-Fi

    /// Open (or share) the Wi-Fi session for `purpose`.
    public func acquireWiFi(_ purpose: WiFiPurpose) async throws -> PTPSession {
        wifiHolders.insert(purpose)
        idleCloseTask?.cancel()
        idleCloseTask = nil
        if let session { return session }
        if let opening = sessionOpening { return try await opening.value }

        let opening = Task { try await self.openWiFi() }
        sessionOpening = opening
        defer { sessionOpening = nil }
        do {
            let session = try await opening.value
            // Everyone who asked left while it opened: start the idle timer.
            if wifiHolders.isEmpty { scheduleIdleClose() }
            return session
        } catch {
            wifiHolders.remove(purpose)
            throw error
        }
    }

    /// Give up `purpose`'s claim; the session closes a little after the last one.
    public func releaseWiFi(_ purpose: WiFiPurpose) {
        wifiHolders.remove(purpose)
        guard wifiHolders.isEmpty, session != nil else { return }
        scheduleIdleClose()
    }

    private func scheduleIdleClose() {
        idleCloseTask?.cancel()
        idleCloseTask = Task { [weak self] in
            // Re-opening costs a Bluetooth trigger plus a join (~15 s), so keep the
            // session around between screens. Event polling keeps it alive.
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled, let self, self.wifiHolders.isEmpty else { return }
            await self.closeWiFi(reason: "idle")
        }
    }

    private func openWiFi() async throws -> PTPSession {
        guard let camera else { throw WiFiJoinError.notJoined("no camera selected") }
        let transport: PTPTransport
        var credentials = camera.wifi
        do {
            // Fast path: still on the camera's network from a moment ago.
            if link != nil, let ssid = credentials?.ssid, await WiFiJoiner.currentSSID() == ssid,
               let session = try? await reuseCameraNetwork(ssid: ssid) {
                return session
            }
            if let link {
                wifiPhase = .preparing
                credentials = try await link.prepareWiFi()
                store.update(camera.id) { $0.wifi = credentials }
                transport = .bluetoothHandoff
            } else {
                // Wi-Fi only: the camera's "Wireless communication" menu.
                transport = .wirelessCommunication
            }

            var interface: UInt32?
            if let credentials {
                wifiPhase = .joining(credentials.ssid)
                try await WiFiJoiner.join(credentials)
                joinedSSID = credentials.ssid
            } else if let ssid = await WiFiJoiner.currentSSID() {
                Log.wifi.info("using current network \(ssid)")
            }
            #if os(iOS) && !targetEnvironment(simulator)
            interface = try? await WiFiJoiner.wifiInterfaceIndex()
            if credentials != nil {
                // "Joined" only means associated; connecting before DHCP fails with EHOSTUNREACH.
                if let address = await WiFiJoiner.waitForAddress(interface: interface) {
                    Log.wifi.info("address \(address) on interface \(interface.map(String.init) ?? "en0")")
                } else {
                    Log.wifi.error("no IPv4 address on the camera network yet")
                }
            }
            #endif

            wifiPhase = .connecting
            let session = try await connectPTP(transport: transport, interface: interface)
            return try await adopt(session, camera: camera)
        } catch {
            Log.wifi.error("Wi-Fi session failed: \(error)")
            wifiPhase = .failed(Self.message(for: error))
            joinedSSID = nil
            throw error
        }
    }

    private func reuseCameraNetwork(ssid: String) async throws -> PTPSession {
        guard let camera else { throw WiFiJoinError.notJoined(ssid) }
        Log.wifi.info("still on \(ssid); connecting without a Bluetooth trigger")
        wifiPhase = .connecting
        var interface: UInt32?
        #if os(iOS) && !targetEnvironment(simulator)
        interface = try? await WiFiJoiner.wifiInterfaceIndex(timeout: .seconds(3))
        #endif
        let session = try await connectPTP(transport: .bluetoothHandoff, interface: interface, within: .seconds(4))
        joinedSSID = ssid
        return try await adopt(session, camera: camera)
    }

    private func adopt(_ session: PTPSession, camera: PairedCamera) async throws -> PTPSession {
        do {
            self.session = session
            let state = try await session.state
            sessionState = state
            wifiPhase = .ready(state.cameraState)
            if let name = await session.cameraName { store.update(camera.id) { $0.model = name } }
            Log.wifi.notice("PTP session open: \(state.cameraState)")
            startSessionEvents(session)
            await session.startEventPolling()
            return session
        } catch {
            self.session = nil
            await session.close()
            throw error
        }
    }

    /// The camera's PTP server can start after its access point, and iOS blocks
    /// local connections until the Local Network prompt is answered: retry
    /// "no device" failures for a while.
    private func connectPTP(transport: PTPTransport, interface: UInt32?, within window: Duration = .seconds(20)) async throws -> PTPSession {
        let deadline = ContinuousClock.now + window
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await PTPSession.connect(PTPConnectOptions(
                    host: settings.cameraHost,
                    transport: transport,
                    clientName: settings.deviceName,
                    configureSocket: WiFiJoiner.binding(toInterface: interface),
                    log: PTPLogBridge.forward
                ))
            } catch let error as PTPError where error.code == -1 && ContinuousClock.now < deadline {
                Log.wifi.info("camera not reachable yet (attempt \(attempt)); retrying")
                try await Task.sleep(for: .seconds(1))
            } catch let error as PTPError where error.code == -1 {
                throw WiFiJoinError.unreachable(settings.cameraHost)
            }
        }
    }

    private func startSessionEvents(_ session: PTPSession) {
        sessionEventsTask?.cancel()
        sessionEventsTask = Task { [weak self] in
            for await event in session.events {
                guard let self else { return }
                self.ptpEvents.yield(event)
                switch event {
                case .stateChanged(let state):
                    self.sessionState = state
                    if case .ready = self.wifiPhase { self.wifiPhase = .ready(state.cameraState) }
                case .disconnected(let error):
                    Log.wifi.notice("PTP session lost: \(error)")
                    await self.closeWiFi(reason: "lost", failure: error)
                    return
                default:
                    break
                }
            }
        }
    }

    /// Close the session and leave the camera network.
    public func closeWiFi(reason: String, failure: Error? = nil) async {
        idleCloseTask?.cancel()
        idleCloseTask = nil
        sessionEventsTask?.cancel()
        sessionEventsTask = nil
        wifiHolders.removeAll()
        if let session {
            self.session = nil
            await session.close()
            Log.wifi.info("PTP session closed (\(reason))")
        }
        sessionState = nil
        // Keep the saved network: removing it makes iOS ask "Join …?" every
        // time. The camera turns its access point off when the session ends.
        joinedSSID = nil
        wifiPhase = failure.map { .failed(Self.message(for: $0)) } ?? .off
    }

    static func message(for error: Error) -> String {
        switch error {
        case let error as BLEError: error.description
        case let error as WiFiJoinError: error.description
        case let error as PTPError: error.isConnectionLost ? "The camera closed the connection." : error.description
        default: error.localizedDescription
        }
    }
}

/// Routes libfuji / libpict log lines into Koko's logger.
public enum PTPLogBridge {
    public static let forward: @Sendable (PTPLogLevel, String) -> Void = { level, message in
        switch level {
        case .verbose: Log.ptp.debug(message)
        case .info: Log.ptp.info(message)
        case .error: Log.ptp.error(message)
        }
    }
}

extension CameraCoordinator: TransferSessionProvider {
    public var transferProviderKey: String { "camera:\(camera?.id.uuidString ?? "none")" }

    public func acquireTransferSession() async throws -> PTPSession {
        try await acquireWiFi(.transfer)
    }

    public func releaseTransferSession() {
        releaseWiFi(.transfer)
    }
}
