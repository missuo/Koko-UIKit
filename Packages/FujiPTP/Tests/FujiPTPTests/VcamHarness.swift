import Darwin
import Foundation

/// Runs Tools/vcam/.build/vcam (build it with Tools/vcam/build.sh) as an
/// emulated Fujifilm camera for one test.
final class Vcam: @unchecked Sendable {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let binary = root.appending(path: "Tools/vcam/.build/vcam")
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) }

    /// The address vcam binds to: the interface that routes to the internet.
    static let host: String = localIP() ?? "127.0.0.1"

    let process = Process()
    let logURL: URL

    /// Start vcam and wait until its PTP/IP port accepts connections
    /// (unless `waitForPort` is false, e.g. for discovery modes).
    init(model: String = "fuji_x_t5", _ arguments: [String] = [], environment: [String: String] = [:], waitForPort: Bool = true) throws {
        Self.killStray()
        logURL = URL.temporaryDirectory.appending(path: "vcam-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path(percentEncoded: false), contents: nil)
        let log = try FileHandle(forWritingTo: logURL)

        process.executableURL = Self.binary
        process.arguments = [model, "tcp", "--local-ip"] + arguments
        process.currentDirectoryURL = Self.root.appending(path: "Tools/vcam/.build/src")
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardOutput = log
        process.standardError = log
        try process.run()

        if waitForPort {
            try waitUntilListening()
        }
    }

    func waitUntilListening(port: UInt16 = 55740, timeout: Duration = .seconds(10)) throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if Self.canConnect(host: Self.host, port: port) { return }
            usleep(100_000)
        }
        throw NSError(domain: "Vcam", code: 1, userInfo: [NSLocalizedDescriptionKey: "vcam never listened; log: \(log)"])
    }

    var log: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    deinit { stop() }

    private static func killStray() {
        let pkill = Process()
        pkill.executableURL = URL(filePath: "/usr/bin/pkill")
        pkill.arguments = ["-f", binary.path(percentEncoded: false) + " "]
        try? pkill.run()
        pkill.waitUntilExit()
    }

    private static func canConnect(host: String, port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    private static func localIP() -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1234).bigEndian
        inet_pton(AF_INET, "1.1.1.1", &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok else { return nil }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) == 0 }
        }
        guard got else { return nil }
        var buffer = [CChar](repeating: 0, count: 64)
        inet_ntop(AF_INET, &name.sin_addr, &buffer, 64)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
