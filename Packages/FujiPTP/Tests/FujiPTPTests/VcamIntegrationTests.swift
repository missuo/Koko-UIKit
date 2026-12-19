import Foundation
import Synchronization
import Testing
@testable import FujiPTP

/// End-to-end tests against vcam-emulated cameras (see Tools/vcam).
/// Skipped when vcam hasn't been built (`Tools/vcam/build.sh`).
@Suite("vcam integration", .serialized, .enabled(if: Vcam.isAvailable))
struct VcamIntegrationTests {
    let logs = LogCollector()

    private func options(_ transport: PTPTransport, host: String = Vcam.host) -> PTPConnectOptions {
        PTPConnectOptions(host: host, transport: transport, clientName: "koko-tests", log: { [logs] level, message in
            logs.append(message)
        })
    }

    @Test("Bluetooth-handoff session reaches the gallery")
    func connectAndSetUp() async throws {
        let vcam = try Vcam()
        defer { vcam.stop() }
        let session = try await PTPSession.connect(options(.bluetoothHandoff))
        #expect(await session.cameraName == "X-T5")
        let state = try await session.state
        #expect(state.transport == .bluetoothHandoff)
        #expect(await session.objectCount > 0)
        await session.close()
        #expect(logs.contains("Initialized connection"))
    }

    @Test("Gallery: storages, object info, thumbnail and download")
    func gallery() async throws {
        let vcam = try Vcam()
        defer { vcam.stop() }
        let session = try await PTPSession.connect(options(.bluetoothHandoff))

        let storages = try await session.storages()
        #expect(!storages.isEmpty)
        let handles = try await session.objectHandles()
        #expect(handles.count == storages.first?.objectCount)
        #expect(handles.count >= 3)

        let jpegHandle = try #require(handles.first)
        let info = try await session.objectInfo(jpegHandle)
        #expect(!info.filename.isEmpty)
        #expect(info.size > 0)

        let thumb = try #require(try await session.thumbnail(jpegHandle))
        #expect(thumb.starts(with: [0xFF, 0xD8]))

        let url = URL.temporaryDirectory.appending(path: "koko-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let progress = Mutex<[Int64]>([])
        let downloaded = try await session.download(jpegHandle, to: url) { written, _ in
            progress.withLock { $0.append(written) }
        }
        let data = try Data(contentsOf: url)
        #expect(Int64(data.count) == downloaded.size)
        #expect(data.starts(with: [0xFF, 0xD8]))
        #expect(progress.withLock { $0.last } == downloaded.size)
        await session.close()
    }

    @Test("Wireless-communication session (camera menu, no BLE)")
    func wirelessCommunication() async throws {
        let vcam = try Vcam(model: "fuji_x_h1")
        defer { vcam.stop() }
        let session = try await PTPSession.connect(options(.wirelessCommunication))
        let handles = try await session.objectHandles()
        #expect(!handles.isEmpty)
        let info = try await session.objectInfo(try #require(handles.last))
        #expect(!info.filename.isEmpty)
        try await session.pollEvents()
        await session.close()
    }

    @Test("Remote: live view frames, capture and property descriptors")
    func remote() async throws {
        let vcam = try Vcam(model: "fuji_x_h1")
        defer { vcam.stop() }
        let session = try await PTPSession.connect(options(.wirelessCommunication))
        #expect(try await session.state.supportsRemote)

        let frames = try await session.liveView()
        var received = 0
        for try await frame in frames {
            #expect(frame.starts(with: [0xFF, 0xD8]))
            received += 1
            if received == 1 { try await session.capture() }
            if received >= 3 { break }
        }
        #expect(received >= 3)
        await session.stopLiveView()
        #expect(try await session.state.liveViewActive == false)

        let iso = try await session.propertyDescriptor(0xD02A)
        #expect(iso.code == 0xD02A)
        await session.close()
    }

    @Test("Multiple transfer: the camera pushes selected images")
    func multipleTransfer() async throws {
        let vcam = try Vcam(model: "fuji_x_h1", ["--select-img"])
        defer { vcam.stop() }
        let session = try await PTPSession.connect(options(.wirelessCommunication))
        #expect(try await session.state.cameraState == .multipleTransfer)

        let url = URL.temporaryDirectory.appending(path: "koko-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = try await session.download(1, to: url)
        #expect(info.size > 0)
        #expect(try Data(contentsOf: url).count == Int(info.size))
        await session.close()
    }

    @Test("PC AutoSave: discovery, then a session")
    func autoSave() async throws {
        // Start the camera once discovery has bound its ports.
        let starter = Task {
            try await Task.sleep(for: .milliseconds(500))
            return try Vcam(model: "fuji_x_h1", ["--discovery"], environment: ["VCAM_BROADCAST": "127.0.0.1"], waitForPort: false)
        }
        let result = try await withTimeout(.seconds(30)) { [logs] in
            try await PTPSession.discover(clientName: "koko-tests", log: { _, m in logs.append(m) })
        }
        let vcam = try await starter.value
        defer { vcam.stop() }
        guard case .ready(let found) = result else {
            Issue.record("expected a ready camera, got \(result); vcam log:\n\(vcam.log)")
            return
        }
        #expect(found.transport == .autoSave)
        try vcam.waitUntilListening()

        let session = try await PTPSession.connect(discovered: found, clientName: "koko-tests")
        #expect(try await session.state.cameraState == .pcAutoSave)
        #expect(await session.objectCount > 0)
        await session.close()
    }

    @Test("Wireless tether: discovery, then the object list")
    func tether() async throws {
        let starter = Task {
            try await Task.sleep(for: .milliseconds(500))
            return try Vcam(model: "fuji_x_h1", ["--tether"], environment: ["VCAM_TETHER_CLIENT": Vcam.host], waitForPort: false)
        }
        let result = try await withTimeout(.seconds(30)) { [logs] in
            try await PTPSession.discover(clientName: "koko-tests", log: { _, m in logs.append(m) })
        }
        let vcam = try await starter.value
        defer { vcam.stop() }
        guard case .ready(let found) = result else {
            Issue.record("expected a ready camera, got \(result); vcam log:\n\(vcam.log)")
            return
        }
        #expect(found.transport == .wirelessTether)
        try vcam.waitUntilListening()

        #expect(found.cameraModel == "X-H1")
        let session = try await PTPSession.connect(discovered: found, clientName: "koko-tests", log: { [logs] _, m in logs.append(m) })
        _ = try await session.listAllHandles()
        await session.close()
    }

    @Test("Discovery stops when cancelled")
    func discoveryCancels() async throws {
        let task = Task { try await PTPSession.discover(clientName: "koko-tests") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let outcome = await withTimeout(.seconds(5)) { await task.result }
        #expect(throws: CancellationError.self) { try outcome.get() }
    }

    @Test("Connecting to a closed port fails with a PTPError")
    func connectFailure() async {
        await #expect(throws: PTPError.self) {
            _ = try await PTPSession.connect(PTPConnectOptions(
                host: "127.0.0.1", port: 9, transport: .wirelessCommunication, clientName: "koko-tests", connectTimeoutSeconds: 0
            ))
        }
    }
}

final class LogCollector: Sendable {
    private let lines = Mutex<[String]>([])
    func append(_ message: String) {
        if ProcessInfo.processInfo.environment["KOKO_TEST_VERBOSE"] != nil { FileHandle.standardError.write(Data("[ptp] \(message)\n".utf8)) }
        lines.withLock { $0.append(message) }
    }
    func contains(_ needle: String) -> Bool { lines.withLock { $0.contains { $0.contains(needle) } } }
}

struct TimeoutError: Error {}

/// Run `body`, cancelling it after `duration`. `body` must honour cancellation.
func withTimeout<T: Sendable>(_ duration: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw TimeoutError()
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

func withTimeout<T: Sendable>(_ duration: Duration, _ body: @escaping @Sendable () async -> T) async -> T {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await body() }
        group.addTask {
            try? await Task.sleep(for: duration)
            return nil
        }
        defer { group.cancelAll() }
        while let next = await group.next() {
            if let value = next { return value }
            fatalError("timed out after \(duration)")
        }
        fatalError("unreachable")
    }
}
