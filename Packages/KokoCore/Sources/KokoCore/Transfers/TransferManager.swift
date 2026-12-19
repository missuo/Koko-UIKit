import FujiPTP
import Foundation
import Observation

/// Something that can hand out a PTP session for downloading.
@MainActor
public protocol TransferSessionProvider: AnyObject {
    var transferProviderKey: String { get }
    func acquireTransferSession() async throws -> PTPSession
    func releaseTransferSession()
}

public struct TransferJob: Identifiable, Sendable, Hashable, Codable {
    public enum State: Sendable, Hashable, Codable {
        case queued
        case downloading(Double)
        case saving
        case completed
        case skipped
        case failed(String)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .completed, .skipped, .failed, .cancelled: true
            default: false
            }
        }
    }

    public var id = UUID()
    public var cameraID: UUID
    public var cameraName: String
    public var providerKey: String
    public var info: PTPObjectInfo
    public var smartphoneSize: Bool
    /// Remove from the camera after saving (wireless tether keeps shots in camera RAM).
    public var deleteAfter: Bool
    public var state: State = .queued
}

/// The download queue. One download at a time (PTP has one channel);
/// finished files go to Photos or Files and into the `DownloadIndex`.
@MainActor
@Observable
public final class TransferManager {
    public private(set) var jobs: [TransferJob] = []
    /// Progress of the current batch, for the Live Activity.
    public private(set) var batchCompleted = 0
    public private(set) var batchTotal = 0
    public private(set) var isRunning = false
    /// Last error that stopped the queue (e.g. camera unreachable).
    public private(set) var lastError: String?

    @ObservationIgnored public let index: DownloadIndex
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private var providerList: [TransferSessionProvider] = []
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var currentJobID: UUID?
    @ObservationIgnored private var currentDownload: Task<PTPObjectInfo, Error>?
    @ObservationIgnored private let queueFile: URL
    @ObservationIgnored private let tempDirectory: URL

    public init(settings: Settings, index: DownloadIndex, directory: URL = URL.applicationSupportDirectory) {
        self.settings = settings
        self.index = index
        queueFile = directory.appending(path: "transfer-queue.json")
        tempDirectory = URL.cachesDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        restoreQueue()
    }

    public var pendingCount: Int { jobs.count { !$0.state.isFinished } }
    public var currentJob: TransferJob? { jobs.first { $0.id == currentJobID } }

    // MARK: Providers

    /// Providers are matched by their current key (the coordinator's key
    /// follows the active camera).
    public func register(_ provider: TransferSessionProvider) {
        guard !providerList.contains(where: { $0 === provider }) else { return }
        providerList.append(provider)
    }

    public func unregister(_ provider: TransferSessionProvider) {
        providerList.removeAll { $0 === provider }
    }

    private func provider(for key: String) -> TransferSessionProvider? {
        providerList.first { $0.transferProviderKey == key }
    }

    // MARK: Queue

    public func isImported(_ info: PTPObjectInfo, camera: PairedCamera) -> Bool {
        index.contains(cameraKey: camera.indexKey, info: info)
    }

    public func isQueued(_ info: PTPObjectInfo, cameraID: UUID) -> Bool {
        jobs.contains { $0.cameraID == cameraID && $0.info.handle == info.handle && !$0.state.isFinished }
    }

    /// Queue files for download. RAW files are dropped when the setting says so.
    public func enqueue(_ objects: [PTPObjectInfo], camera: PairedCamera, provider: TransferSessionProvider, deleteAfter: Bool = false) {
        register(provider)
        var added = 0
        for info in objects {
            if info.isFolder { continue }
            if info.isRAW && !settings.includeRAW { continue }
            if isQueued(info, cameraID: camera.id) { continue }
            jobs.append(TransferJob(
                cameraID: camera.id, cameraName: camera.name, providerKey: provider.transferProviderKey,
                info: info, smartphoneSize: settings.downloadResized && !info.isRAW && !info.isVideo, deleteAfter: deleteAfter
            ))
            added += 1
        }
        guard added > 0 else { return }
        batchTotal += added
        lastError = nil
        saveQueue()
        start()
    }

    public func cancel(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), !jobs[i].state.isFinished else { return }
        if currentJobID == id {
            currentDownload?.cancel()
        } else {
            jobs[i].state = .cancelled
            batchTotal = max(0, batchTotal - 1)
        }
        saveQueue()
    }

    public func cancelAll() {
        for i in jobs.indices where jobs[i].state == .queued { jobs[i].state = .cancelled }
        currentDownload?.cancel()
        batchTotal = batchCompleted
        saveQueue()
    }

    public func retryFailed() {
        var count = 0
        for i in jobs.indices {
            switch jobs[i].state {
            case .failed, .cancelled:
                jobs[i].state = .queued
                count += 1
            default: break
            }
        }
        batchTotal += count
        lastError = nil
        saveQueue()
        start()
    }

    public func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
        saveQueue()
    }

    /// Start (or resume after a restart) working through the queue.
    public func start() {
        guard runner == nil, jobs.contains(where: { $0.state == .queued }) else { return }
        isRunning = true
        runner = Task { [weak self] in
            await self?.run()
            self?.runner = nil
            self?.isRunning = false
            self?.currentJobID = nil
            if self?.pendingCount == 0 {
                self?.batchCompleted = 0
                self?.batchTotal = 0
            }
        }
    }

    // MARK: Runner

    private func run() async {
        var acquired: [String: PTPSession] = [:]
        defer {
            for key in acquired.keys { provider(for: key)?.releaseTransferSession() }
        }

        while let job = nextJob() {
            guard let provider = provider(for: job.providerKey) else {
                lastError = "Connect to \(job.cameraName) to continue."
                return
            }
            let session: PTPSession
            if let existing = acquired[job.providerKey] {
                session = existing
            } else {
                do {
                    session = try await provider.acquireTransferSession()
                    acquired[job.providerKey] = session
                } catch {
                    lastError = CameraCoordinator.message(for: error)
                    Log.transfer.error("no session for transfers: \(error)")
                    return
                }
            }

            guard let primary = primaryJob(for: job) else { continue }
            let companion = companionJob(for: primary)
            do {
                try await process(primary, companion: companion, session: session)
            } catch let error as PTPError where error.isConnectionLost {
                lastError = CameraCoordinator.message(for: error)
                setState(primary.id, .queued)
                if let companion { setState(companion.id, .queued) }
                acquired.removeValue(forKey: job.providerKey)
                provider.releaseTransferSession()
                return
            } catch {
                Log.transfer.error("\(primary.info.filename): \(error)")
            }
            saveQueue()
        }
    }

    private func nextJob() -> TransferJob? {
        jobs.first { $0.state == .queued }
    }

    /// A RAW with a queued JPEG of the same name is handled through the JPEG.
    private func primaryJob(for job: TransferJob) -> TransferJob? {
        guard job.info.isRAW,
              let jpeg = jobs.first(where: { $0.state == .queued && $0.cameraID == job.cameraID && !$0.info.isRAW && !$0.info.isVideo && $0.info.baseName == job.info.baseName })
        else { return job }
        return jpeg
    }

    private func companionJob(for primary: TransferJob) -> TransferJob? {
        guard !primary.info.isRAW, !primary.info.isVideo, settings.downloadDestination == .photos else { return nil }
        return jobs.first { $0.id != primary.id && $0.state == .queued && $0.cameraID == primary.cameraID && $0.info.isRAW && $0.info.baseName == primary.info.baseName }
    }

    private func process(_ primary: TransferJob, companion: TransferJob?, session: PTPSession) async throws {
        let cameraKey = primary.cameraID.uuidString
        let primaryDone = index.contains(cameraKey: cameraKey, info: primary.info)
        let companionDone = companion.map { index.contains(cameraKey: cameraKey, info: $0.info) } ?? true
        if primaryDone && companionDone {
            finish(primary.id, .skipped)
            if let companion { finish(companion.id, .skipped) }
            return
        }

        var primaryFile: URL?
        var companionFile: URL?
        do {
            if !primaryDone { primaryFile = try await download(primary, session: session) }
            if let companion, !companionDone { companionFile = try await download(companion, session: session) }

            setState(primary.id, .saving)
            if let companion { setState(companion.id, .saving) }
            let destination: String
            switch settings.downloadDestination {
            case .photos:
                if let main = primaryFile ?? companionFile {
                    let alternate = primaryFile != nil ? companionFile : nil
                    destination = try await MediaSaver.saveToPhotos(primary: main, alternate: alternate, isVideo: primary.info.isVideo)
                } else {
                    destination = ""
                }
            case .files:
                var paths: [String] = []
                for file in [primaryFile, companionFile].compactMap({ $0 }) {
                    paths.append(try MediaSaver.saveToFiles(file, folder: primary.cameraName))
                }
                destination = paths.joined(separator: ",")
            }

            index.record(cameraKey: cameraKey, info: primary.info, destination: destination)
            if let companion { index.record(cameraKey: cameraKey, info: companion.info, destination: destination) }
            for job in [primary, companion].compactMap({ $0 }) where job.deleteAfter {
                try? await session.deleteObject(job.info.handle)
            }
            finish(primary.id, .completed)
            if let companion { finish(companion.id, .completed) }
            Log.transfer.info("saved \(primary.info.filename)\(companion.map { " + \($0.info.filename)" } ?? "")")
        } catch is CancellationError {
            cleanup(primaryFile, companionFile)
            finish(primary.id, .cancelled)
            if let companion { setState(companion.id, .queued) }
        } catch let error as PTPError where error.isConnectionLost {
            cleanup(primaryFile, companionFile)
            throw error
        } catch {
            cleanup(primaryFile, companionFile)
            let message = CameraCoordinator.message(for: error)
            finish(primary.id, .failed(message))
            if let companion { finish(companion.id, .failed(message)) }
            if error is MediaSaveError { lastError = message }
            throw error
        }
    }

    private func download(_ job: TransferJob, session: PTPSession) async throws -> URL {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let name = job.info.filename.isEmpty ? "object-\(job.info.handle)" : job.info.filename
        let file = tempDirectory.appending(path: "\(UUID().uuidString)-\(name)")
        currentJobID = job.id
        setState(job.id, .downloading(0))
        defer { currentDownload = nil }

        let jobID = job.id
        let reporter = ProgressThrottle { [weak self] fraction in
            Task { @MainActor in self?.updateProgress(jobID, fraction) }
        }
        let task = Task {
            try await session.download(job.info.handle, to: file, smartphoneSize: job.smartphoneSize) { written, total in
                reporter.report(written: written, total: total > 0 ? total : job.info.size)
            }
        }
        currentDownload = task
        do {
            _ = try await task.value
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        // The camera's resized JPEG keeps the original name.
        let finalURL = tempDirectory.appending(path: name)
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: file, to: finalURL)
        return finalURL
    }

    private func updateProgress(_ id: UUID, _ fraction: Double) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), case .downloading = jobs[i].state else { return }
        jobs[i].state = .downloading(fraction)
    }

    private func setState(_ id: UUID, _ state: TransferJob.State) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = state
    }

    private func finish(_ id: UUID, _ state: TransferJob.State) {
        setState(id, state)
        if state == .completed || state == .skipped { batchCompleted += 1 }
    }

    private func cleanup(_ files: URL?...) {
        for file in files.compactMap({ $0 }) { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Persistence

    private func saveQueue() {
        let pending = jobs.filter { !$0.state.isFinished }.map { job -> TransferJob in
            var job = job
            job.state = .queued
            return job
        }
        do {
            if pending.isEmpty {
                try? FileManager.default.removeItem(at: queueFile)
            } else {
                try FileManager.default.createDirectory(at: queueFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(pending).write(to: queueFile, options: .atomic)
            }
        } catch {
            Log.transfer.error("saving queue failed: \(error)")
        }
    }

    private func restoreQueue() {
        guard let data = try? Data(contentsOf: queueFile),
              let restored = try? JSONDecoder().decode([TransferJob].self, from: data) else { return }
        jobs = restored
        batchTotal = restored.count
        Log.transfer.info("restored \(restored.count) queued transfers")
    }
}

/// Limits progress callbacks (which arrive per 1 MB chunk) to ~10 per second.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now - .seconds(1)
    private let sink: @Sendable (Double) -> Void

    init(_ sink: @escaping @Sendable (Double) -> Void) { self.sink = sink }

    func report(written: Int64, total: Int64) {
        let now = ContinuousClock.now
        let fire: Bool = lock.withLock {
            guard now - last >= .milliseconds(100) || written >= total else { return false }
            last = now
            return true
        }
        if fire { sink(total > 0 ? min(1, Double(written) / Double(total)) : 0) }
    }
}
