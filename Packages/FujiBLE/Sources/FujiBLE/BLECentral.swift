import CoreBluetooth
import Dispatch
import Foundation
import Synchronization

public enum BLEState: Sendable, Equatable {
    case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn

    init(_ state: CBManagerState) {
        switch state {
        case .resetting: self = .resetting
        case .unsupported: self = .unsupported
        case .unauthorized: self = .unauthorized
        case .poweredOff: self = .poweredOff
        case .poweredOn: self = .poweredOn
        default: self = .unknown
        }
    }
}

/// A camera seen while scanning.
public struct DiscoveredCamera: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var advertisement: FujiAdvertisement
    public var rssi: Int
}

public enum BLECentralEvent: Sendable {
    case stateChanged(BLEState)
    /// The system relaunched the app and handed back these peripherals.
    case restored([UUID])
    case disconnected(UUID, BLEError?)
}

/// Owns the `CBCentralManager`. All CoreBluetooth callbacks arrive on this
/// actor's executor (the manager's queue), so state is touched without locks
/// or hops to the main thread. `GATTClient`s share the same executor.
public actor BLECentral {
    public nonisolated let queue: DispatchSerialQueue
    public nonisolated let events = Broadcaster<BLECentralEvent>()

    private let proxy: CentralProxy
    private var manager: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var clients: [UUID: GATTClient] = [:]
    private var pendingConnects: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var stateWaiters: [CheckedContinuation<Void, Error>] = []
    private var scanSink: AsyncStream<DiscoveredCamera>.Continuation?

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// - Parameter restoreIdentifier: enables state restoration; pass nil in tests.
    public init(restoreIdentifier: String? = "sb.moe.koko.central") {
        queue = DispatchSerialQueue(label: "sb.moe.koko.ble", qos: .userInitiated)
        proxy = CentralProxy()
        // Create the manager on its own queue so the first callbacks
        // (restoration, state) cannot run before the proxy knows us.
        queue.sync {
            self.assumeIsolated { central in
                central.proxy.central = central
                var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
                if let restoreIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
                central.manager = CBCentralManager(delegate: central.proxy, queue: central.queue, options: options)
            }
        }
    }

    public var state: BLEState { BLEState(manager?.state ?? .unknown) }

    /// Returns once Bluetooth is on; throws if it is off, denied or unsupported.
    public func waitUntilPoweredOn() async throws {
        switch state {
        case .poweredOn: return
        case .unauthorized: throw BLEError.unauthorized
        case .unsupported: throw BLEError.unsupported
        case .poweredOff: throw BLEError.poweredOff
        case .unknown, .resetting:
            try await withCheckedThrowingContinuation { stateWaiters.append($0) }
        }
    }

    // MARK: Scanning

    /// Fujifilm cameras in pairing / reconnect mode. Scanning stops when the
    /// consumer stops iterating.
    public func scan() throws -> AsyncStream<DiscoveredCamera> {
        guard let manager, manager.state == .poweredOn else { throw BLEError.poweredOff }
        scanSink?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: DiscoveredCamera.self, bufferingPolicy: .bufferingNewest(32))
        scanSink = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stopScan() }
        }
        // Service filter: keeps the scan alive in the background too.
        manager.scanForPeripherals(
            withServices: [FujiGATT.Advertised.secure, FujiGATT.Advertised.basicRemote, FujiGATT.Advertised.basicXApp, FujiGATT.SecurePair.service],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        return stream
    }

    public func stopScan() {
        manager?.stopScan()
        scanSink?.finish()
        scanSink = nil
    }

    // MARK: Connecting

    /// Connect to a known peripheral. Without a timeout: iOS keeps the request
    /// pending (across app suspension) until the camera shows up. Cancel the
    /// calling task to give up.
    public func connect(_ id: UUID) async throws -> GATTClient {
        guard let manager else { throw BLEError.unsupported }
        try await waitUntilPoweredOn()
        let peripheral: CBPeripheral
        if let known = peripherals[id] {
            peripheral = known
        } else if let retrieved = manager.retrievePeripherals(withIdentifiers: [id]).first {
            peripheral = retrieved
            peripherals[id] = retrieved
        } else {
            throw BLEError.unknownPeripheral
        }

        if peripheral.state != .connected {
            pendingConnects.removeValue(forKey: id)?.resume(throwing: CancellationError())
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    pendingConnects[id] = continuation
                    manager.connect(peripheral, options: [
                        CBConnectPeripheralOptionNotifyOnDisconnectionKey: false,
                    ])
                }
            } onCancel: {
                Task { await self.cancelPendingConnect(id) }
            }
        }

        let client = GATTClient(peripheral: PeripheralRef(peripheral: peripheral), queue: queue)
        clients[id] = client
        return client
    }

    /// Drop the connection (or a pending connect).
    public func disconnect(_ id: UUID) {
        guard let peripheral = peripherals[id] ?? manager?.retrievePeripherals(withIdentifiers: [id]).first else { return }
        manager?.cancelPeripheralConnection(peripheral)
    }

    public func isConnected(_ id: UUID) -> Bool {
        peripherals[id]?.state == .connected
    }

    private func cancelPendingConnect(_ id: UUID) {
        guard let continuation = pendingConnects.removeValue(forKey: id) else { return }
        if let peripheral = peripherals[id] { manager?.cancelPeripheralConnection(peripheral) }
        continuation.resume(throwing: CancellationError())
    }

    // MARK: Delegate callbacks (on `queue`)

    fileprivate func didUpdateState(_ cbState: CBManagerState) {
        let state = BLEState(cbState)
        events.yield(.stateChanged(state))
        switch state {
        case .poweredOn:
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.forEach { $0.resume() }
        case .poweredOff, .unauthorized, .unsupported:
            let error: BLEError = state == .poweredOff ? .poweredOff : state == .unauthorized ? .unauthorized : .unsupported
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.forEach { $0.resume(throwing: error) }
            // CoreBluetooth drops every connection and pending connect when powered off.
            for (id, continuation) in pendingConnects {
                continuation.resume(throwing: error)
                pendingConnects.removeValue(forKey: id)
            }
            for (id, client) in clients {
                client.didDisconnect(error)
                events.yield(.disconnected(id, error))
            }
            clients.removeAll()
            scanSink?.finish()
            scanSink = nil
        default:
            break
        }
    }

    fileprivate func willRestore(_ restored: [CBPeripheral]) {
        for peripheral in restored { peripherals[peripheral.identifier] = peripheral }
        events.yield(.restored(restored.map(\.identifier)))
    }

    fileprivate func didDiscover(_ peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard let sink = scanSink, let advertisement = FujiAdvertisement(advertisementData: advertisementData) else { return }
        peripherals[peripheral.identifier] = peripheral
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "FUJIFILM"
        sink.yield(DiscoveredCamera(id: peripheral.identifier, name: name, advertisement: advertisement, rssi: rssi.intValue))
    }

    fileprivate func didConnect(_ peripheral: CBPeripheral) {
        peripherals[peripheral.identifier] = peripheral
        pendingConnects.removeValue(forKey: peripheral.identifier)?.resume()
    }

    fileprivate func didFailToConnect(_ peripheral: CBPeripheral, error: Error?) {
        pendingConnects.removeValue(forKey: peripheral.identifier)?
            .resume(throwing: BLEError.disconnected(error?.localizedDescription ?? "connection failed"))
    }

    fileprivate func didDisconnect(_ peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let bleError = error.map { BLEError.disconnected($0.localizedDescription) }
        clients.removeValue(forKey: id)?.didDisconnect(bleError ?? .disconnected(nil))
        pendingConnects.removeValue(forKey: id)?.resume(throwing: bleError ?? .disconnected(nil))
        events.yield(.disconnected(id, bleError))
    }
}

/// NSObject delegate that forwards into the actor. Callbacks run on the
/// central's queue, which is the actor's executor, hence `assumeIsolated`.
private final class CentralProxy: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    // Written once inside `queue.sync` before any callback can run.
    unowned(unsafe) var central: BLECentral!

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        let state = manager.state
        central.assumeIsolated { $0.didUpdateState(state) }
    }

    func centralManager(_ manager: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = Unchecked((dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? [])
        central.assumeIsolated { $0.willRestore(restored.value) }
    }

    func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let args = Unchecked((peripheral, advertisementData, RSSI))
        central.assumeIsolated { $0.didDiscover(args.value.0, advertisementData: args.value.1, rssi: args.value.2) }
    }

    func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let p = Unchecked(peripheral)
        central.assumeIsolated { $0.didConnect(p.value) }
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let args = Unchecked((peripheral, error))
        central.assumeIsolated { $0.didFailToConnect(args.value.0, error: args.value.1) }
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let args = Unchecked((peripheral, error))
        central.assumeIsolated { $0.didDisconnect(args.value.0, error: args.value.1) }
    }
}

/// Carries CoreBluetooth objects into the actor; safe because the callback
/// already runs on the actor's executor.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
