import FujiPTP
import Foundation
import Observation

/// Developer tool: open a PTP/IP session to a host, report what libfuji saw,
/// and close it again. Used against vcam in the Simulator and for first
/// contact with a real camera on its access point.
@MainActor
@Observable
public final class PTPProbe {
    public enum State: Equatable, Sendable {
        case idle
        case running(host: String)
        case succeeded(cameraName: String, objectCount: Int, elapsed: Duration)
        case failed(String)
    }

    public private(set) var state: State = .idle
    /// libfuji's user-facing progress lines from the last run.
    public private(set) var progress: [String] = []

    public init() {}

    public var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    public func run(host: String, transport: PTPTransport = .bluetoothHandoff) async {
        guard !isRunning else { return }
        state = .running(host: host)
        progress = []
        Log.ptp.notice("Probe: connecting to \(host)")

        let started = ContinuousClock.now
        let options = PTPConnectOptions(
            host: host,
            transport: transport,
            clientName: "Koko",
            log: { [weak self] level, message in
                switch level {
                case .verbose: Log.ptp.debug(message)
                case .info: Log.ptp.info(message)
                case .error: Log.ptp.error(message)
                }
                guard level == .info else { return }
                Task { @MainActor in self?.progress.append(message) }
            }
        )

        do {
            let session = try await PTPSession.connect(options)
            let name = await session.cameraName ?? "Unknown camera"
            let count = await session.objectCount
            await session.close()
            let elapsed = ContinuousClock.now - started
            state = .succeeded(cameraName: name, objectCount: count, elapsed: elapsed)
            Log.ptp.notice("Probe: OK camera=\(name) objects=\(count) elapsed=\(elapsed)")
        } catch {
            state = .failed(String(describing: error))
            Log.ptp.error("Probe: \(error)")
        }
    }
}
