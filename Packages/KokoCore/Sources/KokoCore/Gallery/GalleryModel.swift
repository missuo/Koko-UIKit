import FujiPTP
import Foundation
import Observation

/// Browses the camera's memory cards over a Wi-Fi session.
///
/// Object info and thumbnails load lazily, newest-requested first, so a
/// fast scroll never waits behind cells that already left the screen.
@MainActor
@Observable
public final class GalleryModel {
    public enum Phase: Equatable {
        case idle
        case connecting
        case loading
        case loaded
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    /// Handles of the current card, newest first.
    public private(set) var handles: [UInt32] = []
    public private(set) var storages: [PTPStorage] = []
    public private(set) var currentStorageID: Int32 = 0
    /// Bumped when a thumbnail or info arrives; cells reload for that handle.
    public private(set) var revision = 0
    public private(set) var cameraState: PTPCameraState?

    @ObservationIgnored public private(set) var infos: [UInt32: PTPObjectInfo] = [:]
    @ObservationIgnored public private(set) var thumbnails: [UInt32: Data] = [:]
    @ObservationIgnored public var onItemsLoaded: (([UInt32]) -> Void)?

    @ObservationIgnored private let coordinator: CameraCoordinator
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private var session: PTPSession?
    @ObservationIgnored private var wanted: [UInt32] = []
    @ObservationIgnored private var loader: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailOrder: [UInt32] = []
    @ObservationIgnored private let thumbnailLimit = 600

    public init(coordinator: CameraCoordinator, transfers: TransferManager) {
        self.coordinator = coordinator
        self.transfers = transfers
    }

    public var camera: PairedCamera? { coordinator.camera }

    // MARK: Lifecycle

    public func open() async {
        guard session == nil else { return }
        phase = .connecting
        do {
            let session = try await coordinator.acquireWiFi(.gallery)
            self.session = session
            listenForEvents()
            try await reload()
        } catch {
            phase = .failed(CameraCoordinator.message(for: error))
        }
    }

    public func close() {
        loader?.cancel()
        loader = nil
        eventsTask?.cancel()
        eventsTask = nil
        wanted.removeAll()
        if session != nil {
            session = nil
            coordinator.releaseWiFi(.gallery)
        }
        phase = .idle
    }

    public func reload() async throws {
        guard let session else { return }
        phase = .loading
        storages = try await session.storages()
        currentStorageID = await session.currentStorageID
        let state = try await session.state
        cameraState = state.cameraState
        handles = try await session.objectHandles().reversed()
        phase = .loaded
        onItemsLoaded?(handles)
    }

    public func switchStorage(to id: Int32) async {
        guard let session, id != currentStorageID else { return }
        do {
            try await session.switchStorage(to: id)
            infos.removeAll()
            thumbnails.removeAll()
            thumbnailOrder.removeAll()
            try await reload()
        } catch {
            phase = .failed(CameraCoordinator.message(for: error))
        }
    }

    private func listenForEvents() {
        let events = coordinator.ptpEvents.subscribe()
        eventsTask = Task { [weak self] in
            var lastCount: Int?
            for await event in events {
                guard let self else { return }
                switch event {
                case .stateChanged(let state):
                    self.cameraState = state.cameraState
                    if let count = state.objectCount, lastCount != nil, count != lastCount {
                        try? await self.reload()
                    }
                    lastCount = state.objectCount
                case .disconnected(let error):
                    self.session = nil
                    self.phase = .failed(CameraCoordinator.message(for: error))
                    return
                default:
                    break
                }
            }
        }
    }

    // MARK: Lazy loading

    /// Ask for a cell's info + thumbnail. Latest requests are served first.
    public func want(_ handle: UInt32) {
        if thumbnails[handle] != nil, infos[handle] != nil { return }
        wanted.removeAll { $0 == handle }
        wanted.append(handle)
        startLoader()
    }

    public func unwant(_ handle: UInt32) {
        wanted.removeAll { $0 == handle }
    }

    /// Folders only show up once their info is read; take them out of the grid.
    private func dropFolder(_ handle: UInt32) {
        handles.removeAll { $0 == handle }
        onItemsLoaded?(handles)
    }

    private func startLoader() {
        guard loader == nil, session != nil else { return }
        loader = Task { [weak self] in
            while let self, !Task.isCancelled, let handle = self.wanted.popLast(), let session = self.session {
                do {
                    if self.infos[handle] == nil {
                        let info = try await session.objectInfo(handle)
                        if info.isFolder {
                            self.dropFolder(handle)
                            continue
                        }
                        self.infos[handle] = info
                    }
                    if self.thumbnails[handle] == nil, let data = try await session.thumbnail(handle) {
                        self.storeThumbnail(data, for: handle)
                    }
                    self.revision &+= 1
                } catch let error as PTPError where error.isConnectionLost {
                    self.phase = .failed(CameraCoordinator.message(for: error))
                    break
                } catch {
                    Log.ptp.debug("thumbnail \(handle): \(error)")
                }
            }
            self?.loader = nil
        }
    }

    private func storeThumbnail(_ data: Data, for handle: UInt32) {
        thumbnails[handle] = data
        thumbnailOrder.append(handle)
        if thumbnailOrder.count > thumbnailLimit {
            let evicted = thumbnailOrder.removeFirst()
            thumbnails.removeValue(forKey: evicted)
        }
    }

    // MARK: Status

    public func isImported(_ handle: UInt32) -> Bool {
        guard let camera, let info = infos[handle] else { return false }
        return transfers.isImported(info, camera: camera)
    }

    public func isQueued(_ handle: UInt32) -> Bool {
        guard let camera, let info = infos[handle] else { return false }
        return transfers.isQueued(info, cameraID: camera.id)
    }

    // MARK: Actions

    /// Queue downloads; fetches missing object info first.
    public func download(_ selection: [UInt32]) async {
        guard let session, let camera else { return }
        var objects: [PTPObjectInfo] = []
        for handle in selection {
            if let info = infos[handle] {
                objects.append(info)
            } else if let info = try? await session.objectInfo(handle) {
                infos[handle] = info
                objects.append(info)
            }
        }
        transfers.enqueue(objects, camera: camera, provider: coordinator)
    }

    /// A screen-sized JPEG for the viewer, cached on disk.
    public func preview(_ handle: UInt32) async throws -> URL {
        guard let session, let camera else { throw PTPError(operation: "session closed", code: -11) }
        let directory = URL.cachesDirectory.appending(path: "Previews/\(camera.id.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let info: PTPObjectInfo
        if let cached = infos[handle] {
            info = cached
        } else {
            info = try await session.objectInfo(handle)
            infos[handle] = info
        }
        let url = directory.appending(path: "\(handle)-\(info.size).jpg")
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
        let partial = url.appendingPathExtension("part")
        _ = try await session.download(handle, to: partial, smartphoneSize: true)
        try FileManager.default.moveItem(at: partial, to: url)
        return url
    }

    public func delete(_ handle: UInt32) async throws {
        guard let session else { return }
        try await session.deleteObject(handle)
        handles.removeAll { $0 == handle }
        infos.removeValue(forKey: handle)
        thumbnails.removeValue(forKey: handle)
        onItemsLoaded?(handles)
    }
}
