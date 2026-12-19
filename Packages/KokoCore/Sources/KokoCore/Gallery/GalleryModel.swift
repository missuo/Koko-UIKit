import FujiPTP
import Foundation
import Observation

/// One day of photos in the gallery (newest day first, newest photo first).
public struct GallerySection: Hashable, Sendable {
    /// `yyyy-MM-dd`, "undated", or "unknown" while object info is still loading.
    public var id: String
    public var date: Date?
    public var handles: [UInt32]
}

/// Browses the camera's memory cards over a Wi-Fi session.
///
/// The last listing, thumbnails and EXIF are cached per camera, so the grid
/// shows at once (even before Wi-Fi is up) and only changes are fetched.
/// Thumbnails load newest-requested first; when nothing is on screen the
/// loader fills in object info for the rest so every photo lands in its day.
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

    public enum Filter: Sendable {
        case all
        /// Not yet downloaded to this phone.
        case new
    }

    public private(set) var phase: Phase = .idle
    /// Handles of the current card, newest first.
    public private(set) var handles: [UInt32] = []
    public private(set) var sections: [GallerySection] = []
    public var filter: Filter = .all {
        didSet { if filter != oldValue { rebuildSections() } }
    }
    public private(set) var storages: [PTPStorage] = []
    public private(set) var currentStorageID: Int32 = 0
    public private(set) var cameraState: PTPCameraState?
    /// Photos whose object info is still unknown (day grouping incomplete).
    public private(set) var pendingInfoCount = 0
    /// Not downloaded yet and not queued.
    public private(set) var newCount = 0

    @ObservationIgnored public private(set) var infos: [UInt32: PTPObjectInfo] = [:]
    @ObservationIgnored public private(set) var thumbnails: [UInt32: Data] = [:]
    /// Day sections changed (membership or order). Not called when a rebuild
    /// gives the same result.
    @ObservationIgnored public var onItemsLoaded: (([GallerySection]) -> Void)?
    /// Thumbnails or infos arrived for these handles; batched (~8 per second)
    /// so the grid reconfigures a few cells at a time, not one per arrival.
    @ObservationIgnored public var onItemsChanged: ((Set<UInt32>) -> Void)?
    @ObservationIgnored private var changed: Set<UInt32> = []
    @ObservationIgnored private var changeFlush: Task<Void, Never>?

    @ObservationIgnored private let coordinator: CameraCoordinator
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private var cache: GalleryCache?
    @ObservationIgnored private var session: PTPSession?
    @ObservationIgnored private var wanted: [UInt32] = []
    @ObservationIgnored private var missingInfo: [UInt32] = []
    @ObservationIgnored private var loader: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailOrder: [UInt32] = []
    @ObservationIgnored private let thumbnailLimit = 600
    @ObservationIgnored private var metadataCache: [UInt32: PhotoMetadata] = [:]
    @ObservationIgnored private var sectionRebuild: Task<Void, Never>?
    /// Reconnects after the camera dropped the session while the screen is open.
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectAttempts = 0
    @ObservationIgnored private var isOpen = false
    /// We hold a claim on the coordinator's Wi-Fi session (also while it opens).
    @ObservationIgnored private var holdsWiFi = false

    public init(coordinator: CameraCoordinator, transfers: TransferManager) {
        self.coordinator = coordinator
        self.transfers = transfers
    }

    public var camera: PairedCamera? { coordinator.camera }
    public var isConnected: Bool { session != nil }

    // MARK: Lifecycle

    public func open() async {
        guard session == nil else { return }
        isOpen = true
        showCachedListing()
        phase = .connecting
        holdsWiFi = true
        do {
            let session = try await coordinator.acquireWiFi(.gallery)
            guard isOpen else { return }   // left the screen while connecting
            self.session = session
            listenForEvents()
            try await reload()
            reconnectAttempts = 0
        } catch {
            holdsWiFi = false
            phase = .failed(CameraCoordinator.message(for: error))
        }
    }

    public func close() {
        isOpen = false
        reconnectTask?.cancel()
        reconnectTask = nil
        loader?.cancel()
        loader = nil
        eventsTask?.cancel()
        eventsTask = nil
        wanted.removeAll()
        cache?.saveNow()
        session = nil
        if holdsWiFi {
            holdsWiFi = false
            coordinator.releaseWiFi(.gallery)
        }
        phase = .idle
    }

    /// Show what we knew last time, before the camera answers.
    private func showCachedListing() {
        guard let camera else { return }
        if cache == nil { cache = GalleryCache(cameraID: camera.id) }
        guard let cache, handles.isEmpty, !cache.handles.isEmpty else { return }
        currentStorageID = cache.storageID
        infos = cache.infos
        handles = cache.handles.sorted(by: >)
        rebuildSections()
    }

    public func reload() async throws {
        guard let session, let camera else { return }
        if cache == nil { cache = GalleryCache(cameraID: camera.id) }
        guard let cache else { return }
        phase = .loading
        // Remote image view: browsing without it gets the session dropped ~30 s in.
        do {
            try await session.enterGallery()
        } catch let error as PTPError where error.isConnectionLost {
            throw error
        } catch {
            Log.ptp.info("enter gallery: \(error)")
        }
        storages = try await session.storages()
        currentStorageID = await session.currentStorageID
        let state = try await session.state
        cameraState = state.cameraState
        let fresh = try await session.objectHandles()
        cache.setHandles(fresh, storageID: currentStorageID)
        try await validateCache(session: session, cache: cache, handles: fresh)
        infos = cache.infos
        handles = fresh.sorted(by: >)
        missingInfo = handles.filter { infos[$0] == nil }.reversed()   // popLast → newest first
        phase = .loaded
        rebuildSections()
        startLoader()
    }

    /// Handles are positions: deleting a file shifts everything after it.
    /// Re-read a few cached handles; any mismatch drops the cached infos.
    private func validateCache(session: PTPSession, cache: GalleryCache, handles: [UInt32]) async throws {
        let cached = handles.filter { cache.infos[$0] != nil }
        guard let first = cached.first, let last = cached.last else { return }
        for handle in Set([first, last, cached[cached.count / 2]]) {
            let info = try await session.objectInfo(handle)
            if let old = cache.infos[handle], GalleryCache.identity(old) != GalleryCache.identity(info) {
                Log.ptp.info("gallery cache out of date (handle \(handle)); refreshing")
                cache.invalidateInfos()
                infos.removeAll()
                thumbnails.removeAll()
                thumbnailOrder.removeAll()
                return
            }
        }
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
                    self.sessionLost(error)
                    return
                default:
                    break
                }
            }
        }
    }

    /// The camera dropped the session. Stay on cached content and reconnect a
    /// few times (the phone is usually still on the camera's network, so this
    /// takes seconds); only then report the failure.
    private func sessionLost(_ error: Error) {
        loader?.cancel()
        loader = nil
        eventsTask?.cancel()
        eventsTask = nil
        session = nil
        if holdsWiFi {
            holdsWiFi = false
            coordinator.releaseWiFi(.gallery)
        }
        guard isOpen, reconnectAttempts < 3, reconnectTask == nil else {
            phase = .failed(CameraCoordinator.message(for: error))
            return
        }
        reconnectAttempts += 1
        Log.ptp.notice("gallery: session lost (\(error)); reconnect attempt \(self.reconnectAttempts)")
        phase = .connecting
        let delay = Duration.seconds(2 * reconnectAttempts)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.isOpen else { return }
            self.reconnectTask = nil
            await self.open()
        }
    }

    // MARK: Sections

    private func markChanged(_ handle: UInt32) {
        changed.insert(handle)
        guard changeFlush == nil else { return }
        changeFlush = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            self.changeFlush = nil
            let batch = self.changed
            self.changed.removeAll()
            if !batch.isEmpty { self.onItemsChanged?(batch) }
        }
    }

    /// Coalesce bursts of info arrivals into one rebuild (about once a second:
    /// each rebuild can move photos between days).
    private func scheduleSectionRebuild() {
        guard sectionRebuild == nil else { return }
        sectionRebuild = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.sectionRebuild = nil
            self?.rebuildSections()
        }
    }

    private func rebuildSections() {
        let calendar = Calendar.current
        var byDay: [String: (date: Date?, handles: [UInt32])] = [:]
        var order: [String] = []
        var pending = 0
        var fresh = 0
        func append(_ handle: UInt32, to key: String, date: Date?) {
            if byDay[key] == nil {
                byDay[key] = (date, [])
                order.append(key)
            }
            byDay[key]?.handles.append(handle)
        }
        for handle in handles {
            guard let info = infos[handle] else {
                pending += 1
                if filter == .all { append(handle, to: "unknown", date: nil) }
                continue
            }
            let imported = isImported(handle)
            if !imported && !isQueued(handle) { fresh += 1 }
            if filter == .new && imported { continue }
            if let c = info.captureDate, let year = c.year, let month = c.month, let day = c.day {
                let key = String(format: "%04d-%02d-%02d", year, month, day)
                append(handle, to: key, date: DateComponents(calendar: calendar, year: year, month: month, day: day).date)
            } else {
                append(handle, to: "undated", date: nil)
            }
        }
        let dated = order.filter { $0 != "unknown" && $0 != "undated" }.sorted(by: >)
        let rest = ["undated", "unknown"].filter { byDay[$0] != nil }
        let rebuilt = (dated + rest).compactMap { key in
            byDay[key].map { GallerySection(id: key, date: $0.date, handles: $0.handles) }
        }
        if pendingInfoCount != pending { pendingInfoCount = pending }
        if newCount != fresh { newCount = fresh }
        guard rebuilt != sections else { return }
        sections = rebuilt
        onItemsLoaded?(rebuilt)
    }

    /// Call after downloads change, so badges and the "new" filter update.
    public func refreshStatus() {
        rebuildSections()
        onItemsChanged?(Set(handles))
    }

    // MARK: Lazy loading

    /// Ask for a cell's info + thumbnail. Latest requests are served first.
    public func want(_ handle: UInt32) {
        if thumbnails[handle] != nil, infos[handle] != nil { return }
        if let info = infos[handle], let data = cache?.thumbnail(for: info) {
            storeThumbnail(data, for: handle)
            markChanged(handle)
            return
        }
        wanted.removeAll { $0 == handle }
        wanted.append(handle)
        startLoader()
    }

    public func unwant(_ handle: UInt32) {
        wanted.removeAll { $0 == handle }
    }

    /// Background info requests are paced: a camera asked for thousands of
    /// object infos back to back drops the connection (X-S20, ~1000 in 33 s).
    private static let backgroundGap = Duration.milliseconds(80)
    private static let backgroundBurst = 200
    private static let backgroundRest = Duration.seconds(2)

    private func startLoader() {
        guard loader == nil, session != nil else { return }
        loader = Task { [weak self] in
            var backgroundCount = 0
            while let self, !Task.isCancelled, let session = self.session {
                let handle: UInt32
                let wantsThumbnail: Bool
                if let next = self.wanted.popLast() {
                    handle = next
                    wantsThumbnail = true
                } else if let next = self.missingInfo.popLast() {
                    if self.infos[next] != nil { continue }
                    handle = next
                    wantsThumbnail = false
                    backgroundCount += 1
                    try? await Task.sleep(for: backgroundCount % Self.backgroundBurst == 0 ? Self.backgroundRest : Self.backgroundGap)
                    // Something came on screen while we waited: serve it first.
                    if !self.wanted.isEmpty {
                        self.missingInfo.append(next)
                        continue
                    }
                } else {
                    break
                }
                do {
                    var justRead = false
                    if self.infos[handle] == nil {
                        let info = try await session.objectInfo(handle)
                        if info.isFolder {
                            self.dropFolder(handle)
                            continue
                        }
                        self.infos[handle] = info
                        self.cache?.store(info)
                        self.scheduleSectionRebuild()
                        justRead = true
                    }
                    if wantsThumbnail, self.thumbnails[handle] == nil, let info = self.infos[handle] {
                        if let cached = self.cache?.thumbnail(for: info) {
                            self.storeThumbnail(cached, for: handle)
                        } else if let data = try await session.thumbnail(handle, afterInfo: justRead) {
                            self.storeThumbnail(data, for: handle)
                            self.cache?.storeThumbnail(data, for: info)
                        }
                    }
                    self.markChanged(handle)
                } catch let error as PTPError where error.isConnectionLost {
                    self.loader = nil
                    self.sessionLost(error)
                    return
                } catch {
                    Log.ptp.debug("gallery item \(handle): \(error)")
                }
            }
            self?.loader = nil
        }
    }

    /// Folders only show up once their info is read; take them out of the grid.
    private func dropFolder(_ handle: UInt32) {
        handles.removeAll { $0 == handle }
        cache?.remove(handle)
        scheduleSectionRebuild()
    }

    private func storeThumbnail(_ data: Data, for handle: UInt32) {
        if thumbnails[handle] == nil { thumbnailOrder.append(handle) }
        thumbnails[handle] = data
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

    /// Photos on the card not downloaded or queued yet (those with known info).
    public var newHandles: [UInt32] {
        handles.filter { infos[$0] != nil && !isImported($0) && !isQueued($0) }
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
                cache?.store(info)
                objects.append(info)
            }
        }
        transfers.enqueue(objects.filter { !$0.isFolder }, camera: camera, provider: coordinator)
        refreshStatus()
    }

    /// A screen-sized JPEG for the viewer, cached on disk.
    public func preview(_ handle: UInt32) async throws -> URL {
        guard let camera else { throw PTPError(operation: "no camera", code: -11) }
        let directory = URL.cachesDirectory.appending(path: "Previews/\(camera.id.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let info = infos[handle] {
            let url = directory.appending(path: "\(GalleryCache.identity(info)).jpg")
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
        }
        guard let session else { throw PTPError(operation: "not connected", code: -11) }
        let info = try await objectInfo(handle, session: session)
        let url = directory.appending(path: "\(GalleryCache.identity(info)).jpg")
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
        let partial = url.appendingPathExtension("part")
        _ = try await session.download(handle, to: partial, smartphoneSize: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: partial, to: url)
        return url
    }

    /// EXIF / GPS / film simulation, read from the head of the original file.
    public func metadata(_ handle: UInt32) async throws -> PhotoMetadata {
        if let cached = metadataCache[handle] { return cached }
        if let info = infos[handle], let stored = cache?.metadata(for: info) {
            metadataCache[handle] = stored
            return stored
        }
        guard let session else { throw PTPError(operation: "not connected", code: -11) }
        let info = try await objectInfo(handle, session: session)
        var head = try await session.readRange(handle, length: PhotoMetadataReader.headerLength)
        if let jpegOffset = PhotoMetadataReader.embeddedJPEGOffset(rafHeader: head) {
            head = try await session.readRange(handle, offset: jpegOffset, length: PhotoMetadataReader.headerLength)
        }
        let metadata = PhotoMetadataReader.read(jpeg: head)
        metadataCache[handle] = metadata
        if !metadata.isEmpty { cache?.storeMetadata(metadata, for: info) }
        return metadata
    }

    private func objectInfo(_ handle: UInt32, session: PTPSession) async throws -> PTPObjectInfo {
        if let cached = infos[handle] { return cached }
        let info = try await session.objectInfo(handle)
        infos[handle] = info
        cache?.store(info)
        return info
    }

    public func delete(_ handle: UInt32) async throws {
        guard let session else { return }
        try await session.deleteObject(handle)
        // Later handles shift down: re-list from the camera.
        cache?.invalidateInfos()
        infos.removeAll()
        thumbnails.removeAll()
        thumbnailOrder.removeAll()
        try await reload()
    }
}
