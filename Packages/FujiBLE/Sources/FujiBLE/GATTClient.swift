import CoreBluetooth
import Foundation

/// A characteristic value change pushed by the camera.
public struct GATTNotification: Sendable {
    public var characteristic: CBUUID
    public var value: Data
}

/// `CBPeripheral` is only ever touched on the BLE queue; this box lets it
/// cross between the actors that share that queue.
struct PeripheralRef: @unchecked Sendable {
    let peripheral: CBPeripheral
}

/// async/await over one connected peripheral's GATT database.
///
/// Shares `BLECentral`'s executor, so CoreBluetooth callbacks are handled
/// without hops. Every operation has a timeout; all pending operations fail
/// when the link drops.
public actor GATTClient {
    public nonisolated let id: UUID
    public nonisolated let notifications = Broadcaster<GATTNotification>(bufferingPolicy: .bufferingNewest(128))

    private let peripheral: CBPeripheral
    private let proxy: PeripheralProxy
    private let queue: DispatchSerialQueue
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var disconnectError: BLEError?
    private var nextID: UInt64 = 0

    private var discovery: CheckedContinuation<Void, Error>?
    private var servicesLeft = 0
    private var reads: [CBUUID: [(UInt64, CheckedContinuation<Data, Error>)]] = [:]
    private var writes: [CBUUID: [(UInt64, CheckedContinuation<Void, Error>)]] = [:]
    private var notifyChanges: [CBUUID: [(UInt64, CheckedContinuation<Void, Error>)]] = [:]
    private var disconnectWaiters: [CheckedContinuation<BLEError, Never>] = []

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(peripheral ref: PeripheralRef, queue: DispatchSerialQueue) {
        self.peripheral = ref.peripheral
        self.id = ref.peripheral.identifier
        self.queue = queue
        self.proxy = PeripheralProxy()
        proxy.client = self
        ref.peripheral.delegate = proxy
    }

    public var name: String? { peripheral.name }
    public var isConnected: Bool { disconnectError == nil && peripheral.state == .connected }

    // MARK: Discovery

    /// Discover every service and characteristic. Required before other calls.
    public func discover(timeout: Duration = .seconds(15)) async throws {
        try checkConnected()
        try await withTimeout(timeout, "service discovery") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.discovery = continuation
                self.peripheral.discoverServices(nil)
            }
        } onTimeout: { client in
            client.discovery?.resume(throwing: BLEError.timeout("service discovery"))
            client.discovery = nil
        }
    }

    public func has(_ uuid: CBUUID) -> Bool { characteristics[uuid] != nil }

    /// "svc8[chr8 chr8 …] …" with the first 8 hex digits of each UUID, for logs.
    public func serviceSummary() -> String {
        func short(_ uuid: CBUUID) -> String { String(uuid.uuidString.prefix(8)).lowercased() }
        return (peripheral.services ?? []).map { service in
            let chars = (service.characteristics ?? []).map { c in
                var flags = ""
                if c.properties.contains(.read) { flags += "r" }
                if c.properties.contains(.write) { flags += "w" }
                if c.properties.contains(.writeWithoutResponse) { flags += "W" }
                if c.properties.contains(.notify) { flags += "n" }
                if c.properties.contains(.indicate) { flags += "i" }
                return "\(short(c.uuid)):\(flags)"
            }
            return "\(short(service.uuid))[\(chars.joined(separator: " "))]"
        }.joined(separator: " ")
    }

    public func canNotify(_ uuid: CBUUID) -> Bool {
        guard let c = characteristics[uuid] else { return false }
        return c.properties.contains(.notify) || c.properties.contains(.indicate)
    }

    // MARK: Operations

    public func read(_ uuid: CBUUID, timeout: Duration = .seconds(10)) async throws -> Data {
        let characteristic = try characteristic(uuid)
        let opID = makeID()
        return try await withTimeout(timeout, "read \(uuid)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                self.reads[uuid, default: []].append((opID, continuation))
                self.peripheral.readValue(for: characteristic)
            }
        } onTimeout: { client in
            client.fail(&client.reads, uuid, opID, BLEError.timeout("read \(uuid)"))
        }
    }

    public func write(_ data: Data, to uuid: CBUUID, withResponse: Bool = true, timeout: Duration = .seconds(10)) async throws {
        let characteristic = try characteristic(uuid)
        guard withResponse else {
            peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
            return
        }
        let opID = makeID()
        try await withTimeout(timeout, "write \(uuid)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.writes[uuid, default: []].append((opID, continuation))
                self.peripheral.writeValue(data, for: characteristic, type: .withResponse)
            }
        } onTimeout: { client in
            client.fail(&client.writes, uuid, opID, BLEError.timeout("write \(uuid)"))
        }
    }

    /// Enable notifications or indications (whichever the characteristic has).
    public func setNotify(_ enabled: Bool, for uuid: CBUUID, timeout: Duration = .seconds(10)) async throws {
        let characteristic = try characteristic(uuid)
        if characteristic.isNotifying == enabled { return }
        let opID = makeID()
        try await withTimeout(timeout, "subscribe \(uuid)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.notifyChanges[uuid, default: []].append((opID, continuation))
                self.peripheral.setNotifyValue(enabled, for: characteristic)
            }
        } onTimeout: { client in
            client.fail(&client.notifyChanges, uuid, opID, BLEError.timeout("subscribe \(uuid)"))
        }
    }

    /// Values pushed for one characteristic, from now on.
    public nonisolated func values(of uuid: CBUUID) -> AsyncStream<Data> {
        let source = notifications.subscribe()
        return AsyncStream { continuation in
            let task = Task {
                for await n in source where n.characteristic == uuid { continuation.yield(n.value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Suspends until the link drops; returns why.
    public func waitForDisconnect() async -> BLEError {
        if let disconnectError { return disconnectError }
        return await withCheckedContinuation { disconnectWaiters.append($0) }
    }

    // MARK: Callbacks (on the BLE queue)

    nonisolated func didDisconnect(_ error: BLEError) {
        assumeIsolated { $0.handleDisconnect(error) }
    }

    private func handleDisconnect(_ error: BLEError) {
        guard disconnectError == nil else { return }
        disconnectError = error
        discovery?.resume(throwing: error)
        discovery = nil
        for (_, list) in reads { list.forEach { $0.1.resume(throwing: error) } }
        for (_, list) in writes { list.forEach { $0.1.resume(throwing: error) } }
        for (_, list) in notifyChanges { list.forEach { $0.1.resume(throwing: error) } }
        reads.removeAll()
        writes.removeAll()
        notifyChanges.removeAll()
        disconnectWaiters.forEach { $0.resume(returning: error) }
        disconnectWaiters.removeAll()
        notifications.finish()
    }

    fileprivate func didDiscoverServices(_ error: Error?) {
        if let error {
            discovery?.resume(throwing: BLEError.attribute(error.localizedDescription))
            discovery = nil
            return
        }
        let services = peripheral.services ?? []
        servicesLeft = services.count
        if services.isEmpty {
            discovery?.resume()
            discovery = nil
        }
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    fileprivate func didDiscoverCharacteristics(_ service: CBService, _ error: Error?) {
        for c in service.characteristics ?? [] where characteristics[c.uuid] == nil {
            characteristics[c.uuid] = c
        }
        servicesLeft -= 1
        if servicesLeft <= 0 {
            discovery?.resume()
            discovery = nil
        }
    }

    fileprivate func didUpdateValue(_ characteristic: CBCharacteristic, _ error: Error?) {
        let uuid = characteristic.uuid
        if var pending = reads[uuid], !pending.isEmpty {
            let (_, continuation) = pending.removeFirst()
            reads[uuid] = pending
            if let error {
                continuation.resume(throwing: BLEError.attribute(error.localizedDescription))
            } else {
                continuation.resume(returning: characteristic.value ?? Data())
            }
            return
        }
        guard error == nil, let value = characteristic.value else { return }
        notifications.yield(GATTNotification(characteristic: uuid, value: value))
    }

    fileprivate func didWriteValue(_ characteristic: CBCharacteristic, _ error: Error?) {
        let uuid = characteristic.uuid
        guard var pending = writes[uuid], !pending.isEmpty else { return }
        let (_, continuation) = pending.removeFirst()
        writes[uuid] = pending
        if let error {
            continuation.resume(throwing: BLEError.attribute(error.localizedDescription))
        } else {
            continuation.resume()
        }
    }

    fileprivate func didUpdateNotificationState(_ characteristic: CBCharacteristic, _ error: Error?) {
        let uuid = characteristic.uuid
        guard var pending = notifyChanges[uuid], !pending.isEmpty else { return }
        let (_, continuation) = pending.removeFirst()
        notifyChanges[uuid] = pending
        if let error {
            continuation.resume(throwing: BLEError.attribute(error.localizedDescription))
        } else {
            continuation.resume()
        }
    }

    fileprivate func didModifyServices() {
        // The camera changed its GATT table (seen after firmware updates /
        // bonding); force rediscovery on the next handshake.
        characteristics.removeAll()
    }

    // MARK: Helpers

    private func checkConnected() throws {
        if let disconnectError { throw disconnectError }
    }

    private func characteristic(_ uuid: CBUUID) throws -> CBCharacteristic {
        try checkConnected()
        guard let c = characteristics[uuid] else { throw BLEError.missingCharacteristic(uuid.uuidString) }
        return c
    }

    private func makeID() -> UInt64 {
        nextID += 1
        return nextID
    }

    private func fail<T>(_ table: inout [CBUUID: [(UInt64, CheckedContinuation<T, Error>)]], _ uuid: CBUUID, _ opID: UInt64, _ error: Error) {
        guard var list = table[uuid], let index = list.firstIndex(where: { $0.0 == opID }) else { return }
        let (_, continuation) = list.remove(at: index)
        table[uuid] = list
        continuation.resume(throwing: error)
    }

    /// Runs `body`; after `duration`, runs `onTimeout` (which must resume the
    /// pending continuation with an error).
    private func withTimeout<T: Sendable>(
        _ duration: Duration, _ what: String,
        _ body: () async throws -> T,
        onTimeout: @escaping @Sendable (isolated GATTClient) -> Void
    ) async throws -> T {
        let timer = Task { [weak self] in
            try await Task.sleep(for: duration)
            guard let self else { return }
            await self.runTimeout(onTimeout)
        }
        defer { timer.cancel() }
        return try await body()
    }

    private func runTimeout(_ handler: @Sendable (isolated GATTClient) -> Void) {
        handler(self)
    }
}

private final class PeripheralProxy: NSObject, CBPeripheralDelegate, @unchecked Sendable {
    // Set in GATTClient.init before the proxy becomes the delegate.
    unowned(unsafe) var client: GATTClient!

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        client.assumeIsolated { $0.didDiscoverServices(error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let args = Unchecked((service, error))
        client.assumeIsolated { $0.didDiscoverCharacteristics(args.value.0, args.value.1) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let args = Unchecked((characteristic, error))
        client.assumeIsolated { $0.didUpdateValue(args.value.0, args.value.1) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let args = Unchecked((characteristic, error))
        client.assumeIsolated { $0.didWriteValue(args.value.0, args.value.1) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let args = Unchecked((characteristic, error))
        client.assumeIsolated { $0.didUpdateNotificationState(args.value.0, args.value.1) }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        client.assumeIsolated { $0.didModifyServices() }
    }
}
