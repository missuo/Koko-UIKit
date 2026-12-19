import FujiPTP
import Foundation
import Observation

/// Koko as the "computer" for the camera's PC AutoSave and wireless tether
/// modes. Foreground only: it listens on the local network.
///
/// Needs the multicast entitlement on a device (UDP broadcast discovery).
@MainActor
@Observable
public final class AutoSaveService {
    public enum Phase: Equatable {
        case off
        /// Listening for cameras on the local network.
        case listening
        case registered(String)
        case connecting(String)
        case receiving(String, PTPTransport)
        case failed(String)
    }

    public struct Received: Identifiable, Hashable {
        public var id = UUID()
        public var filename: String
        public var at: Date
    }

    public private(set) var phase: Phase = .off
    public private(set) var received: [Received] = []

    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private let store: CameraStore
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var session: PTPSession?
    @ObservationIgnored private var camera: PairedCamera?

    public init(transfers: TransferManager, store: CameraStore, settings: Settings) {
        self.transfers = transfers
        self.store = store
        self.settings = settings
    }

    public var isRunning: Bool { task != nil }

    public func start() {
        guard task == nil else { return }
        transfers.register(self)
        task = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        task?.cancel()
        task = nil
        if let session {
            session.interrupt()
            Task { await session.close() }
            self.session = nil
        }
        phase = .off
    }

    private func run() async {
        while !Task.isCancelled {
            phase = .listening
            do {
                let result = try await PTPSession.discover(clientName: settings.deviceName, log: PTPLogBridge.forward)
                switch result {
                case .registered(let found):
                    Log.wifi.notice("registered with \(found.cameraModel) for PC AutoSave")
                    phase = .registered(found.cameraModel.isEmpty ? found.cameraName : found.cameraModel)
                    try await Task.sleep(for: .seconds(2))
                case .ready(let found):
                    try await serve(found)
                }
            } catch is CancellationError {
                return
            } catch {
                Log.wifi.error("AutoSave: \(error)")
                phase = .failed(CameraCoordinator.message(for: error))
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func serve(_ found: PTPDiscovery) async throws {
        let name = found.cameraModel.isEmpty ? (found.cameraName.isEmpty ? "Camera" : found.cameraName) : found.cameraModel
        phase = .connecting(name)
        let session = try await PTPSession.connect(discovered: found, clientName: settings.deviceName, log: PTPLogBridge.forward)
        self.session = session
        defer {
            self.session = nil
            Task { await session.close() }
        }
        camera = cameraRecord(named: name)
        phase = .receiving(name, found.transport)
        Log.wifi.notice("AutoSave session with \(name) (\(found.transport))")

        if found.transport == .autoSave {
            // The camera exposes the images it wants saved; take them all.
            let handles = try await session.objectHandles()
            try await enqueue(handles, session: session, deleteAfter: false)
        }
        await session.startEventPolling(every: .milliseconds(500))
        for await event in session.events {
            switch event {
            case .objectOffered(let handle):
                // Wireless tether: a new shot sits in camera RAM.
                try await enqueue([handle], session: session, deleteAfter: true)
            case .disconnected(let error):
                Log.wifi.info("AutoSave session ended: \(error)")
                return
            default:
                break
            }
            if Task.isCancelled { return }
        }
    }

    private func enqueue(_ handles: [UInt32], session: PTPSession, deleteAfter: Bool) async throws {
        guard let camera else { return }
        var infos: [PTPObjectInfo] = []
        for handle in handles {
            let info = try await session.objectInfo(handle)
            if !transfers.isImported(info, camera: camera) { infos.append(info) }
            received.insert(Received(filename: info.filename, at: .now), at: 0)
        }
        if received.count > 100 { received.removeLast(received.count - 100) }
        transfers.enqueue(infos, camera: camera, provider: self, deleteAfter: deleteAfter)
    }

    /// AutoSave cameras get their own record so the download index can tell them apart.
    private func cameraRecord(named name: String) -> PairedCamera {
        if let existing = store.cameras.first(where: { $0.model == name || $0.name == name }) { return existing }
        var camera = PairedCamera(id: UUID(), name: name, pairing: nil)
        camera.model = name
        store.upsert(camera)
        return camera
    }
}

extension AutoSaveService: TransferSessionProvider {
    public var transferProviderKey: String { "autosave" }

    public func acquireTransferSession() async throws -> PTPSession {
        guard let session else { throw PTPError(operation: "AutoSave session closed", code: -11) }
        return session
    }

    public func releaseTransferSession() {}
}
