import CFuji
import Dispatch
import Foundation
import Synchronization

/// Options for opening a session.
public struct PTPConnectOptions: Sendable {
    public var host: String
    public var port: Int32
    public var transport: PTPTransport
    /// Shown on the camera's "registered devices" screen.
    public var clientName: String
    /// Extra seconds libpict waits for the TCP connect.
    public var connectTimeoutSeconds: Int32
    /// Applied to every socket before connect(), e.g. `SocketBinding.interface(index:)`.
    public var configureSocket: (@Sendable (Int32) -> Int32)?
    public var log: (@Sendable (PTPLogLevel, String) -> Void)?

    public init(
        host: String = "192.168.0.1",
        port: Int32 = 55740,
        transport: PTPTransport,
        clientName: String,
        connectTimeoutSeconds: Int32 = 3,
        configureSocket: (@Sendable (Int32) -> Int32)? = nil,
        log: (@Sendable (PTPLogLevel, String) -> Void)? = nil
    ) {
        self.host = host
        self.port = port
        self.transport = transport
        self.clientName = clientName
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.configureSocket = configureSocket
        self.log = log
    }
}

/// One PTP/IP session with a Fujifilm camera.
///
/// libpict is blocking and keeps per-runtime state (one shared I/O buffer), so
/// every C call runs on this actor's dedicated serial queue (its executor).
/// Swift callers just `await`; the cooperative thread pool is never blocked.
public actor PTPSession {
    private let queue: DispatchSerialQueue
    private let bridge: CallbackBridge
    private var handle: OpaquePointer?
    private var lastState: PTPSessionState?
    private var pollTask: Task<Void, Never>?
    private var liveViewTask: Task<Void, Never>?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Camera events. Single consumer; events before the first iteration are buffered.
    public nonisolated let events: AsyncStream<PTPEvent>

    private init(configureSocket: (@Sendable (Int32) -> Int32)?, log: (@Sendable (PTPLogLevel, String) -> Void)?) {
        queue = DispatchSerialQueue(label: "sb.moe.koko.ptp", qos: .userInitiated)
        let (stream, continuation) = AsyncStream.makeStream(of: PTPEvent.self, bufferingPolicy: .bufferingNewest(256))
        events = stream
        bridge = CallbackBridge(log: log, configureSocket: configureSocket, events: continuation)
    }

    // MARK: Opening

    /// Connect to the camera and run session setup. Cancelling the calling task
    /// aborts a pending "press OK on the camera" wait.
    public static func connect(_ options: PTPConnectOptions) async throws -> PTPSession {
        let session = PTPSession(configureSocket: options.configureSocket, log: options.log)
        do {
            try await withTaskCancellationHandler {
                try await session.open(options)
            } onCancel: {
                session.interrupt()
            }
        } catch {
            await session.close()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return session
    }

    /// Wait for a camera in "PC AutoSave" or "Wireless tether shooting" mode to
    /// show up on the local network. Cancel the task to stop.
    public static func discover(
        clientName: String,
        configureSocket: (@Sendable (Int32) -> Int32)? = nil,
        log: (@Sendable (PTPLogLevel, String) -> Void)? = nil
    ) async throws -> DiscoveryResult {
        let session = PTPSession(configureSocket: configureSocket, log: log)
        defer { Task { await session.close() } }
        return try await withTaskCancellationHandler {
            try await session.runDiscovery(clientName: clientName)
        } onCancel: {
            session.cancelCurrentOperation()
        }
    }

    public enum DiscoveryResult: Sendable {
        /// The camera registered Koko as its AutoSave computer; it connects on its own next time.
        case registered(PTPDiscovery)
        /// The camera waits for a PTP/IP session: pass this to `connect(discovered:)`.
        case ready(PTPDiscovery)
    }

    /// Open a session to a camera returned by `discover`.
    public static func connect(
        discovered: PTPDiscovery,
        clientName: String,
        configureSocket: (@Sendable (Int32) -> Int32)? = nil,
        log: (@Sendable (PTPLogLevel, String) -> Void)? = nil
    ) async throws -> PTPSession {
        // The camera needs a moment between the invite and the PTP/IP connect.
        try await Task.sleep(for: .seconds(1))
        return try await connect(PTPConnectOptions(
            host: discovered.host, port: discovered.port, transport: discovered.transport, clientName: clientName,
            connectTimeoutSeconds: 3, configureSocket: configureSocket, log: log
        ))
    }

    private func open(_ options: PTPConnectOptions) throws {
        guard let handle = koko_ptp_new(bridge.callbacks, options.transport.cValue) else {
            throw PTPError(operation: "koko_ptp_new", code: -4)
        }
        self.handle = handle
        bridge.handleBits.store(Int(bitPattern: UnsafeRawPointer(handle)), ordering: .relaxed)

        try check(koko_ptp_connect(handle, options.host, options.port, options.connectTimeoutSeconds), "connect(\(options.host):\(options.port))")
        try check(koko_ptp_setup(handle, options.clientName), "setup")
        publishStateIfChanged()
    }

    private func runDiscovery(clientName: String) throws -> DiscoveryResult {
        guard let handle = koko_ptp_new(bridge.callbacks, KOKO_TRANSPORT_AUTOSAVE) else {
            throw PTPError(operation: "koko_ptp_new", code: -4)
        }
        self.handle = handle
        var out = KokoDiscovery()
        let rc = koko_ptp_discover(handle, clientName, &out)
        if rc == Int32(KOKO_DISCOVER_CANCELLED.rawValue) || bridge.cancelled.load(ordering: .relaxed) {
            throw CancellationError()
        }
        guard rc > 0 else { throw PTPError(operation: "discover", code: rc) }
        let found = PTPDiscovery(
            transport: PTPTransport(out.transport),
            host: Self.string(&out.camera_ip),
            port: out.camera_port,
            cameraName: Self.string(&out.camera_name),
            cameraModel: Self.string(&out.camera_model)
        )
        return rc == Int32(KOKO_DISCOVER_REGISTERED.rawValue) ? .registered(found) : .ready(found)
    }

    // MARK: State

    /// Camera model as reported during setup, e.g. "X-T5".
    public var cameraName: String? { bridge.cameraName }

    public var state: PTPSessionState {
        get throws {
            let handle = try requireHandle()
            var s = KokoState()
            koko_ptp_state(handle, &s)
            return PTPSessionState(s)
        }
    }

    /// Number of objects in the current gallery view.
    public var objectCount: Int { (try? state.objectCount) ?? 0 }

    /// Poll the camera's event list once. Changes arrive on `events`.
    public func pollEvents() throws {
        let handle = try requireHandle()
        try check(koko_ptp_poll_events(handle), "poll events")
        publishStateIfChanged()
    }

    /// Poll events in the background every `interval` until `stopEventPolling`
    /// or the connection fails (which emits `.disconnected`).
    public func startEventPolling(every interval: Duration = .milliseconds(700)) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.pollOnce()
            }
        }
    }

    public func stopEventPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func pollOnce() {
        guard let handle, liveViewTask == nil else { return } // live view polls on its own
        let rc = koko_ptp_poll_events(handle)
        if rc != 0 {
            fail(PTPError(operation: "poll events", code: rc, responseCode: koko_ptp_last_response_code(handle)))
            return
        }
        publishStateIfChanged()
    }

    // MARK: Storage

    public func storages() throws -> [PTPStorage] {
        let handle = try requireHandle()
        var cards = [KokoCard](repeating: KokoCard(), count: 2)
        let n = Int(koko_ptp_cards(handle, &cards, 2))
        return cards.prefix(n).map { card in
            var card = card
            return PTPStorage(id: card.id, name: Self.string(&card.name), objectCount: Int(card.object_count))
        }
    }

    public var currentStorageID: Int32 { handle.map { koko_ptp_current_card($0) } ?? 0 }

    public func switchStorage(to id: Int32) throws {
        let handle = try requireHandle()
        try check(koko_ptp_switch_card(handle, id), "switch card")
        publishStateIfChanged()
    }

    /// Object handles of the current view, in camera order (oldest first).
    public func objectHandles() throws -> [UInt32] {
        let handle = try requireHandle()
        var result: [UInt32] = []
        var index: Int32 = 0
        while true {
            let h = koko_ptp_handle_at(handle, index)
            if h < 0 { break }
            result.append(UInt32(h))
            index += 1
        }
        return result
    }

    /// Standard PTP handle list (tether sessions).
    public func listAllHandles() throws -> [UInt32] {
        let handle = try requireHandle()
        var buffer = [UInt32](repeating: 0, count: 4096)
        let n = koko_ptp_list_handles(handle, &buffer, Int32(buffer.count))
        if n < 0 { throw error(n, "list handles") }
        return Array(buffer.prefix(Int(min(n, Int32(buffer.count)))))
    }

    // MARK: Objects

    public func objectInfo(_ objectHandle: UInt32) throws -> PTPObjectInfo {
        let handle = try requireHandle()
        var info = KokoObjectInfo()
        try check(koko_ptp_object_info(handle, objectHandle, &info), "object info")
        return PTPObjectInfo(info)
    }

    /// The camera's JPEG thumbnail, or nil if it has none.
    /// Pass `afterInfo` when `objectInfo` for the same handle was the last
    /// request, to skip the second GetObjectInfo the camera would otherwise get.
    public func thumbnail(_ objectHandle: UInt32, afterInfo: Bool = false) throws -> Data? {
        let handle = try requireHandle()
        var data: UnsafePointer<UInt8>?
        var length: UInt32 = 0
        let rc = afterInfo
            ? koko_ptp_thumbnail_after_info(handle, objectHandle, &data, &length)
            : koko_ptp_thumbnail(handle, objectHandle, &data, &length)
        try check(rc, "thumbnail")
        guard let data, length > 0 else { return nil }
        return Data(bytes: data, count: Int(length))
    }

    /// Put the camera in remote image view before browsing (see koko_ptp_enter_gallery).
    public func enterGallery() throws {
        let handle = try requireHandle()
        try check(koko_ptp_enter_gallery(handle), "enter gallery")
    }

    /// Bytes of the original file, e.g. its header for EXIF.
    public func readRange(_ objectHandle: UInt32, offset: UInt32 = 0, length: UInt32) throws -> Data {
        let handle = try requireHandle()
        var data: UnsafePointer<UInt8>?
        var read: UInt32 = 0
        try check(koko_ptp_read_range(handle, objectHandle, offset, length, &data, &read), "read range")
        guard let data, read > 0 else { return Data() }
        return Data(bytes: data, count: Int(read))
    }

    /// Download an object into `fileURL` (created or truncated). Cancelling the
    /// task stops the transfer at the next chunk.
    public func download(
        _ objectHandle: UInt32,
        to fileURL: URL,
        smartphoneSize: Bool = false,
        progress: (@Sendable (_ written: Int64, _ total: Int64) -> Void)? = nil
    ) async throws -> PTPObjectInfo {
        let handle = try requireHandle()
        FileManager.default.createFile(atPath: fileURL.path(percentEncoded: false), contents: nil)
        let file = try FileHandle(forWritingTo: fileURL)
        defer { try? file.close() }

        let sink = DownloadSink(file: file, progress: progress)
        bridge.cancelled.store(false, ordering: .relaxed)
        var info = KokoObjectInfo()
        let bridge = self.bridge
        let rc = await withTaskCancellationHandler {
            withExtendedLifetime(sink) {
                koko_ptp_download(handle, objectHandle, smartphoneSize, &info, { context, data, length, _, total in
                    guard let context, let data else { return 1 }
                    let sink = Unmanaged<DownloadSink>.fromOpaque(context).takeUnretainedValue()
                    return sink.append(data, Int(length), total: Int64(total)) ? 0 : 1
                }, Unmanaged.passUnretained(sink).toOpaque())
            }
        } onCancel: {
            bridge.cancelled.store(true, ordering: .relaxed)
        }
        let wasCancelled = bridge.cancelled.load(ordering: .relaxed)
        bridge.cancelled.store(false, ordering: .relaxed)
        if let writeError = sink.writeError { throw writeError }
        if wasCancelled && rc != 0 { throw CancellationError() }
        try check(rc, "download")
        publishStateIfChanged()
        return PTPObjectInfo(info)
    }

    public func deleteObject(_ objectHandle: UInt32) throws {
        let handle = try requireHandle()
        try check(koko_ptp_delete_object(handle, objectHandle), "delete object")
    }

    // MARK: Remote

    /// Live view JPEG frames. Enters remote mode now and returns to the gallery
    /// when the consumer stops. Events keep flowing meanwhile.
    public func liveView() throws -> AsyncThrowingStream<Data, Error> {
        let handle = try requireHandle()
        guard liveViewTask == nil else { throw PTPError(operation: "live view already running", code: -6) }
        try check(koko_ptp_start_liveview(handle), "start live view")
        publishStateIfChanged()

        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2))
        liveViewTask = Task { [weak self] in
            await self?.runLiveView(continuation)
        }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.endLiveView() }
        }
        return stream
    }

    private func runLiveView(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) async {
        var frames = 0
        while !Task.isCancelled, let handle {
            var data: UnsafePointer<UInt8>?
            var length: UInt32 = 0
            let rc = koko_ptp_read_liveview_frame(handle, &data, &length)
            if Task.isCancelled { break }
            if rc != 0 {
                let error = PTPError(operation: "live view frame", code: rc)
                continuation.finish(throwing: error)
                fail(error)
                return
            }
            if let data, length > 0 {
                continuation.yield(Data(bytes: data, count: Int(length)))
            }
            frames += 1
            if frames % 8 == 0 {
                let rc = koko_ptp_poll_events(handle)
                if rc != 0 {
                    let error = PTPError(operation: "poll events", code: rc)
                    continuation.finish(throwing: error)
                    fail(error)
                    return
                }
                publishStateIfChanged()
            }
            // Let queued calls (capture, property changes) in between frames.
            await Task.yield()
        }
        continuation.finish()
    }

    private func endLiveView() {
        guard let task = liveViewTask else { return }
        task.cancel()
        liveViewTask = nil
        if let handle {
            let rc = koko_ptp_stop_liveview(handle)
            if rc != 0 { bridge.log?(.error, "stop live view: \(String(cString: koko_ptp_error_name(rc)))") }
            publishStateIfChanged()
        }
    }

    /// Stop live view explicitly (the stream finishes).
    public func stopLiveView() {
        endLiveView()
    }

    public func capture() throws {
        let handle = try requireHandle()
        try check(koko_ptp_capture(handle), "capture")
    }

    public func propertyDescriptor(_ code: UInt16) throws -> PTPPropertyDescriptor {
        let handle = try requireHandle()
        var desc = KokoPropDesc()
        try check(koko_ptp_prop_desc(handle, code, &desc), String(format: "prop desc 0x%04X", code))
        return PTPPropertyDescriptor(desc)
    }

    public func propertyValue(_ code: UInt16) throws -> UInt32 {
        let handle = try requireHandle()
        var value: UInt32 = 0
        try check(koko_ptp_get_prop(handle, code, &value), String(format: "get prop 0x%04X", code))
        return value
    }

    /// Set a property. `dataType` 0 looks it up from the descriptor first.
    public func setProperty(_ code: UInt16, to value: UInt32, dataType: UInt16 = 0) throws {
        let handle = try requireHandle()
        try check(koko_ptp_set_prop(handle, code, dataType, value), String(format: "set prop 0x%04X", code))
    }

    // MARK: Closing

    /// Make blocked I/O return immediately (callable from any thread). The
    /// session must still be closed afterwards.
    public nonisolated func interrupt() {
        bridge.cancelled.store(true, ordering: .relaxed)
        let bits = bridge.handleBits.load(ordering: .relaxed)
        if bits != 0, let raw = UnsafeMutableRawPointer(bitPattern: bits) {
            koko_ptp_interrupt(OpaquePointer(raw))
        }
    }

    /// Ask a running long operation (e.g. a download) to stop at its next check.
    public nonisolated func cancelCurrentOperation() {
        bridge.cancelled.store(true, ordering: .relaxed)
    }

    /// Close the PTP session and sockets. Idempotent.
    public func close() {
        pollTask?.cancel()
        pollTask = nil
        liveViewTask?.cancel()
        liveViewTask = nil
        if let handle {
            bridge.handleBits.store(0, ordering: .relaxed)
            koko_ptp_free(handle)
            self.handle = nil
        }
        bridge.events.finish()
    }

    // Isolated so the C teardown runs on the PTP queue, like every other call.
    isolated deinit {
        pollTask?.cancel()
        if let handle { koko_ptp_free(handle) }
        bridge.events.finish()
    }

    // MARK: Helpers

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw PTPError(operation: "session closed", code: -11) }
        return handle
    }

    private func check(_ rc: Int32, _ operation: @autoclosure () -> String) throws {
        guard rc != 0 else { return }
        throw error(rc, operation())
    }

    private func error(_ rc: Int32, _ operation: String) -> PTPError {
        PTPError(operation: operation, code: rc, responseCode: handle.map { koko_ptp_last_response_code($0) } ?? 0)
    }

    private func fail(_ error: PTPError) {
        bridge.events.yield(.disconnected(error))
        pollTask?.cancel()
        pollTask = nil
    }

    private func publishStateIfChanged() {
        guard let state = try? state, state != lastState else { return }
        lastState = state
        bridge.events.yield(.stateChanged(state))
    }

    private static func string<T>(_ tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// Collects download chunks into a file. Only touched on the PTP queue.
private final class DownloadSink: @unchecked Sendable {
    let file: FileHandle
    let progress: (@Sendable (Int64, Int64) -> Void)?
    var written: Int64 = 0
    var writeError: Error?

    init(file: FileHandle, progress: (@Sendable (Int64, Int64) -> Void)?) {
        self.file = file
        self.progress = progress
    }

    func append(_ bytes: UnsafePointer<UInt8>, _ count: Int, total: Int64) -> Bool {
        do {
            try file.write(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
        } catch {
            writeError = error
            return false
        }
        written += Int64(count)
        progress?(written, total)
        return true
    }
}

/// Owns the C callback table. The `context` pointer handed to C is this object,
/// kept alive by the session that owns it.
private final class CallbackBridge: Sendable {
    let log: (@Sendable (PTPLogLevel, String) -> Void)?
    let configureSocket: (@Sendable (Int32) -> Int32)?
    let events: AsyncStream<PTPEvent>.Continuation
    let cancelled = Atomic<Bool>(false)
    /// The C handle, for `interrupt()` from other threads. 0 when closed.
    let handleBits = Atomic<Int>(0)
    private let name = Mutex<String?>(nil)

    init(log: (@Sendable (PTPLogLevel, String) -> Void)?, configureSocket: (@Sendable (Int32) -> Int32)?,
         events: AsyncStream<PTPEvent>.Continuation) {
        self.log = log
        self.configureSocket = configureSocket
        self.events = events
    }

    var cameraName: String? { name.withLock { $0 } }

    var callbacks: KokoPTPCallbacks {
        KokoPTPCallbacks(
            context: Unmanaged.passUnretained(self).toOpaque(),
            log: { context, level, message in
                guard let context, let message else { return }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                let mapped: PTPLogLevel = switch level {
                case KOKO_LOG_ERROR: .error
                case KOKO_LOG_INFO: .info
                default: .verbose
                }
                bridge.log?(mapped, String(cString: message))
            },
            is_cancelled: { context in
                guard let context else { return 0 }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                return bridge.cancelled.load(ordering: .relaxed) ? 1 : 0
            },
            configure_socket: { context, fd in
                guard let context else { return 0 }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                return bridge.configureSocket?(fd) ?? 0
            },
            camera_name: { context, cName in
                guard let context, let cName else { return }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                let value = String(cString: cName)
                bridge.name.withLock { $0 = value }
            },
            property_changed: { context, code, value in
                guard let context else { return }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                bridge.events.yield(.propertyChanged(code: code, value: value))
            },
            object_offered: { context, objectHandle in
                guard let context else { return }
                let bridge = Unmanaged<CallbackBridge>.fromOpaque(context).takeUnretainedValue()
                bridge.events.yield(.objectOffered(handle: objectHandle))
            }
        )
    }
}
