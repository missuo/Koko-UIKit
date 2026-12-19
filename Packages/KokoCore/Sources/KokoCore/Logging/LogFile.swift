import Foundation
import Synchronization

/// Append-only text log with one-step rotation: `koko.log` grows to
/// `maxBytes`, then becomes `koko.1.log` (replacing the previous one).
final class LogFile: Sendable {
    private struct State {
        var handle: FileHandle?
        var size: UInt64 = 0
    }

    /// Local time with offset, e.g. 2026-12-19T10:23:48.228-08:00.
    private static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)

    let current: URL
    let previous: URL
    private let maxBytes: UInt64
    private let state = Mutex(State())

    init(directory: URL, maxBytes: UInt64 = 2 * 1024 * 1024) {
        current = directory.appending(path: "koko.log")
        previous = directory.appending(path: "koko.1.log")
        self.maxBytes = maxBytes
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var urls: [URL] {
        [previous, current].filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    func append(level: KokoLogger.Level, category: String, message: String) {
        let line = "\(Date.now.ISO8601Format(Self.timestampStyle)) [\(category)] \(level.rawValue) \(message)\n"
        let data = Data(line.utf8)
        state.withLock { state in
            if state.handle == nil { open(&state) }
            if state.size + UInt64(data.count) > maxBytes { rotate(&state) }
            guard let handle = state.handle else { return }
            do {
                try handle.write(contentsOf: data)
                state.size += UInt64(data.count)
            } catch {
                state.handle = nil
            }
        }
    }

    private func open(_ state: inout State) {
        let path = current.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: current) else { return }
        state.size = (try? handle.seekToEnd()) ?? 0
        state.handle = handle
    }

    private func rotate(_ state: inout State) {
        try? state.handle?.close()
        state.handle = nil
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: current, to: previous)
        open(&state)
    }
}
