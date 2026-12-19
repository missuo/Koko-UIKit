import Foundation
import Synchronization
import Testing
@testable import FujiPTP

/// End-to-end tests against a vcam-emulated camera (see Tools/vcam).
/// Skipped unless `VCAM_IP` is set, e.g. `VCAM_IP=198.18.0.1 swift test`.
@Suite("vcam integration", .enabled(if: ProcessInfo.processInfo.environment["VCAM_IP"] != nil))
struct VcamIntegrationTests {
    let host = ProcessInfo.processInfo.environment["VCAM_IP"] ?? ""

    @Test("Bluetooth-handoff session reaches the gallery")
    func connectAndSetUp() async throws {
        let logs = LogCollector()
        let session = try await PTPSession.connect(PTPConnectOptions(
            host: host,
            transport: .bluetoothHandoff,
            clientName: "koko-tests",
            log: { level, message in logs.append(level, message) }
        ))

        #expect(await session.cameraName != nil)
        #expect(await session.objectCount > 0)
        await session.close()
        #expect(logs.contains("Initialized connection"))
    }

    @Test("Connecting to a closed port fails with a PTPError")
    func connectFailure() async {
        await #expect(throws: PTPError.self) {
            _ = try await PTPSession.connect(PTPConnectOptions(
                host: "127.0.0.1",
                port: 9,
                transport: .wirelessCommunication,
                clientName: "koko-tests",
                connectTimeoutSeconds: 0
            ))
        }
    }
}

private final class LogCollector: Sendable {
    private let lines = Mutex<[String]>([])
    func append(_ level: PTPLogLevel, _ message: String) { lines.withLock { $0.append(message) } }
    func contains(_ needle: String) -> Bool { lines.withLock { $0.contains { $0.contains(needle) } } }
}

