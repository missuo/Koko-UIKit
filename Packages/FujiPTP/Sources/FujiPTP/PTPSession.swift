import CFuji
import Dispatch
import Foundation
import Synchronization

/// How the camera's Wi-Fi was reached.
public enum PTPTransport: Sendable {
    /// Camera menu "Wireless communication" (no BLE involved).
    case wirelessCommunication
    /// Camera access point brought up over BLE by Koko (XApp-style handoff).
    case bluetoothHandoff

    var cValue: KokoTransport {
        switch self {
        case .wirelessCommunication: KOKO_TRANSPORT_WIRELESS_COMM
        case .bluetoothHandoff: KOKO_TRANSPORT_XAPP_WIRELESS_COMM
        }
    }
}

public enum PTPLogLevel: Sendable {
    case verbose, info, error
}

/// A failed libpict / libfuji call.
public struct PTPError: Error, Sendable, CustomStringConvertible {
    public let operation: String
    public let code: Int32

    public var name: String { String(cString: koko_ptp_error_name(code)) }
    public var description: String { "\(operation) failed: \(name) (\(code))" }
}

/// Options for opening a session.
public struct PTPConnectOptions: Sendable {
    public var host: String
    public var port: Int32
    public var transport: PTPTransport
    /// Shown on the camera's "registered devices" screen.
    public var clientName: String
    /// Extra seconds libpict waits for the TCP connect.
    public var connectTimeoutSeconds: Int32
    /// Applied to every socket before connect(), e.g. `SocketBinding.wifi(index:)`.
    public var configureSocket: (@Sendable (Int32) -> Int32)?
    public var log: (@Sendable (PTPLogLevel, String) -> Void)?

    public init(
        host: String,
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
/// libpict is blocking and keeps per-runtime state, so every C call runs on this
/// actor's dedicated serial queue (its executor). Swift callers just `await`;
/// the cooperative thread pool is never blocked.
public actor PTPSession {
    private let queue: DispatchSerialQueue
    private let bridge: CallbackBridge
    private var handle: OpaquePointer?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    private init(options: PTPConnectOptions) {
        queue = DispatchSerialQueue(label: "sb.moe.koko.ptp", qos: .userInitiated)
        bridge = CallbackBridge(log: options.log, configureSocket: options.configureSocket)
    }

    /// Connect to the camera and run libfuji's session setup.
    public static func connect(_ options: PTPConnectOptions) async throws -> PTPSession {
        let session = PTPSession(options: options)
        try await session.open(options)
        return session
    }

    private func open(_ options: PTPConnectOptions) throws {
        guard let handle = koko_ptp_new(bridge.callbacks, options.transport.cValue) else {
            throw PTPError(operation: "koko_ptp_new", code: -4)
        }
        self.handle = handle

        let rc = koko_ptp_connect(handle, options.host, options.port, options.connectTimeoutSeconds)
        guard rc == 0 else { throw PTPError(operation: "connect(\(options.host):\(options.port))", code: rc) }

        let setup = koko_ptp_setup(handle, options.clientName)
        guard setup == 0 else { throw PTPError(operation: "setup", code: setup) }
    }

    /// Camera model as reported during setup, e.g. "X-T5".
    public var cameraName: String? { bridge.cameraName }

    /// libfuji camera state after setup (FUJI_FULL_ACCESS, FUJI_REMOTE_ACCESS, …).
    public var cameraState: Int32 { handle.map { koko_ptp_camera_state($0) } ?? -1 }

    /// Number of objects in the current gallery view.
    public var objectCount: Int { handle.map { Int(koko_ptp_object_count($0)) } ?? 0 }

    /// Ask a running long operation (e.g. a download) to stop at its next check.
    /// Callable from any thread.
    public nonisolated func cancelCurrentOperation() {
        bridge.cancelled.store(true, ordering: .relaxed)
    }

    /// Close the PTP session and sockets. Idempotent.
    public func close() {
        guard let handle else { return }
        koko_ptp_free(handle)
        self.handle = nil
    }

    // Isolated so the C teardown runs on the PTP queue, like every other call.
    isolated deinit {
        if let handle { koko_ptp_free(handle) }
    }
}

/// Owns the C callback table. The `context` pointer handed to C is this object,
/// kept alive by the session that owns it.
private final class CallbackBridge: Sendable {
    let log: (@Sendable (PTPLogLevel, String) -> Void)?
    let configureSocket: (@Sendable (Int32) -> Int32)?
    let cancelled = Atomic<Bool>(false)
    private let name = Mutex<String?>(nil)

    init(log: (@Sendable (PTPLogLevel, String) -> Void)?, configureSocket: (@Sendable (Int32) -> Int32)?) {
        self.log = log
        self.configureSocket = configureSocket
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
            }
        )
    }
}
