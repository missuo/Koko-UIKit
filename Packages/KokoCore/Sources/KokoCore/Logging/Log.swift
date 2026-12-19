import Foundation
import os
import Synchronization

/// App-wide logging: every line goes to the unified log (Console.app,
/// `log stream`) and to a rotating file that Settings can export.
///
///     Log.ble.info("Connected to \(name)")
public struct KokoLogger: Sendable {
    public enum Level: String, Sendable {
        case debug = "DEBUG", info = "INFO", notice = "NOTICE", error = "ERROR"
    }

    public let category: String
    private let logger: Logger

    public init(category: String) {
        self.category = category
        logger = Logger(subsystem: Log.subsystem, category: category)
    }

    public func debug(_ message: @autoclosure () -> String) { write(.debug, message()) }
    public func info(_ message: @autoclosure () -> String) { write(.info, message()) }
    public func notice(_ message: @autoclosure () -> String) { write(.notice, message()) }
    public func error(_ message: @autoclosure () -> String) { write(.error, message()) }

    private func write(_ level: Level, _ message: String) {
        // Koko is a personal, unlisted app: logs are for its owner, so keep them readable.
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .notice: logger.notice("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        Log.file?.append(level: level, category: category, message: message)
    }
}

public enum Log {
    public static let subsystem = "sb.moe.koko"

    public static let app = KokoLogger(category: "app")
    public static let ble = KokoLogger(category: "ble")
    public static let ptp = KokoLogger(category: "ptp")
    public static let geotag = KokoLogger(category: "geotag")
    public static let wifi = KokoLogger(category: "wifi")
    public static let transfer = KokoLogger(category: "transfer")
    public static let activity = KokoLogger(category: "activity")

    /// File sink, installed once at launch by `bootstrap`. nil in tests.
    private static let sink = Mutex<LogFile?>(nil)
    static var file: LogFile? { sink.withLock { $0 } }

    /// Start writing to `<Library>/Logs/koko.log`. Call first thing at launch.
    public static func bootstrap(directory: URL? = nil) {
        sink.withLock { file in
            guard file == nil else { return }
            let dir = directory ?? URL.libraryDirectory.appending(path: "Logs", directoryHint: .isDirectory)
            file = LogFile(directory: dir)
        }
    }

    /// Current log files, oldest first, for export.
    public static var fileURLs: [URL] { file?.urls ?? [] }
}
