import FujiPTP
import Foundation
import Observation

/// "Send to smartphone" from the camera's playback menu (multiple transfer):
/// whenever the camera offers an image on the open session, download it.
@MainActor
@Observable
public final class ReceiveService {
    public private(set) var receivedCount = 0
    public private(set) var isWaiting = false

    @ObservationIgnored private let coordinator: CameraCoordinator
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var holding = false

    public init(coordinator: CameraCoordinator, transfers: TransferManager) {
        self.coordinator = coordinator
        self.transfers = transfers
        listen()
    }

    /// Open a session explicitly and wait for the camera's offers.
    public func begin() async throws {
        isWaiting = true
        let session = try await coordinator.acquireWiFi(.receive)
        holding = true
        // The first offer can arrive during setup, before anyone listened.
        if try await session.state.cameraState == .multipleTransfer {
            await offered(1, session: session)
        }
    }

    public func end() {
        isWaiting = false
        if holding {
            holding = false
            coordinator.releaseWiFi(.receive)
        }
    }

    private func listen() {
        let events = coordinator.ptpEvents.subscribe()
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if case .objectOffered(let handle) = event,
                   let session = try? await self.coordinator.acquireWiFi(.receive) {
                    await self.offered(handle, session: session)
                    if !self.holding { self.coordinator.releaseWiFi(.receive) }
                }
            }
        }
    }

    private func offered(_ handle: UInt32, session: PTPSession) async {
        guard let camera = coordinator.camera else { return }
        do {
            let info = try await session.objectInfo(handle)
            Log.transfer.info("camera offers \(info.filename)")
            transfers.enqueue([info], camera: camera, provider: coordinator)
            receivedCount += 1
        } catch {
            Log.transfer.error("offered object \(handle): \(error)")
        }
    }
}
