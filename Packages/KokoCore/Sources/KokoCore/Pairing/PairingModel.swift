import FujiBLE
import Foundation
import Observation

/// Scan → pick a camera → handshake → saved and active.
@MainActor
@Observable
public final class PairingModel {
    public enum Phase: Equatable {
        case idle
        case scanning
        case connecting(String)
        case handshaking(HandshakeStep)
        case paired(PairedCamera)
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    /// Cameras currently advertising, strongest signal first.
    public private(set) var cameras: [DiscoveredCamera] = []

    @ObservationIgnored private let central: BLECentral
    @ObservationIgnored private let store: CameraStore
    @ObservationIgnored private let coordinator: CameraCoordinator
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pairTask: Task<Void, Never>?
    @ObservationIgnored private var lastSeen: [UUID: Date] = [:]

    public init(central: BLECentral, store: CameraStore, coordinator: CameraCoordinator, settings: Settings) {
        self.central = central
        self.store = store
        self.coordinator = coordinator
        self.settings = settings
    }

    public func startScanning() {
        guard scanTask == nil else { return }
        phase = .scanning
        cameras = []
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.central.waitUntilPoweredOn()
                let stream = try await self.central.scan()
                // Drop cameras not heard from for a while.
                let pruner = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(2))
                        self?.prune()
                    }
                }
                defer { pruner.cancel() }
                for await camera in stream {
                    self.seen(camera)
                }
            } catch {
                self.phase = .failed(CameraCoordinator.message(for: error))
            }
        }
    }

    public func stopScanning() {
        scanTask?.cancel()
        scanTask = nil
        Task { await central.stopScan() }
    }

    public func cancel() {
        stopScanning()
        pairTask?.cancel()
        pairTask = nil
        if case .paired = phase { return }
        phase = .idle
    }

    private func seen(_ camera: DiscoveredCamera) {
        lastSeen[camera.id] = .now
        if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
            cameras[index] = camera
        } else {
            cameras.append(camera)
        }
        cameras.sort { $0.rssi > $1.rssi }
    }

    private func prune() {
        let cutoff = Date.now.addingTimeInterval(-6)
        cameras.removeAll { (lastSeen[$0.id] ?? .distantPast) < cutoff }
    }

    public func pair(_ discovered: DiscoveredCamera) {
        stopScanning()
        pairTask?.cancel()
        phase = .connecting(discovered.name)
        pairTask = Task { [weak self] in
            guard let self else { return }
            let pairing = FujiPairing(discovered.advertisement)
            Log.ble.info("pairing \(discovered.name) variant=\(pairing.variant.rawValue) rssi=\(discovered.rssi)")
            var handshaking = false
            do {
                let client = try await withTimeout(.seconds(20)) { [central] in
                    try await central.connect(discovered.id)
                }
                self.phase = .handshaking(.discoveringServices)
                handshaking = true
                let link = try await FujiCameraLink.establish(
                    client: client,
                    pairing: pairing,
                    clientName: self.settings.deviceName,
                    syncInterval: UInt16(clamping: self.settings.geotagInterval),
                    timeSyncZone: self.settings.syncCameraTime ? .current : nil,
                    log: { Log.ble.info($0) },
                    progress: { [weak self] step in Task { @MainActor in self?.phase = .handshaking(step) } }
                )
                let info = await link.deviceInfo()
                var camera = self.store.camera(discovered.id) ?? PairedCamera(id: discovered.id, name: info.name ?? discovered.name, pairing: pairing)
                camera.pairing = pairing
                camera.info = info
                camera.lastConnectedAt = .now
                self.store.upsert(camera)
                self.coordinator.adopt(link, for: camera)
                Log.ble.notice("paired \(camera.name) (\(pairing.variant.rawValue))")
                self.phase = .paired(camera)
            } catch is CancellationError {
                await self.central.disconnect(discovered.id)
            } catch {
                await self.central.disconnect(discovered.id)
                Log.ble.error("pairing failed: \(error)")
                if handshaking, case BLEError.disconnected = error {
                    // Typical cause: iOS still holds keys from an earlier pairing that
                    // the camera dropped when it re-entered pairing registration.
                    self.phase = .failed(String(localized: "The camera closed the connection. Open iOS Settings › Bluetooth, tap ⓘ next to the camera and choose Forget This Device. Then delete the phone from the camera's pairing list, start Pairing Registration again and retry."))
                } else {
                    self.phase = .failed(CameraCoordinator.message(for: error))
                }
            }
        }
    }

    /// A camera used only through its own Wi-Fi menu (no Bluetooth).
    public func addWiFiOnlyCamera(name: String, ssid: String?, password: String?) -> PairedCamera {
        var camera = PairedCamera(id: UUID(), name: name.isEmpty ? "FUJIFILM" : name, pairing: nil)
        if let ssid, !ssid.isEmpty {
            camera.wifi = WiFiCredentials(ssid: ssid, password: password?.isEmpty == false ? password : nil)
        }
        store.upsert(camera)
        coordinator.activate(camera)
        return camera
    }
}

struct TimedOut: Error, CustomStringConvertible {
    var description: String { "The camera did not respond in time." }
}

func withTimeout<T: Sendable>(_ duration: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw TimedOut()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
