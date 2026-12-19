import FujiPTP
import Foundation
import Observation

/// Live view, capture and exposure settings over Wi-Fi.
@MainActor
@Observable
public final class RemoteModel {
    public enum Phase: Equatable {
        case idle
        case connecting
        case live
        case unsupported
        case failed(String)
    }

    public struct PropertyState: Equatable, Sendable {
        public var property: CameraProperty
        public var value: UInt32
        public var choices: [UInt32]
        public var writable: Bool

        public var display: String { property.format(value) }
    }

    public private(set) var phase: Phase = .idle
    /// Latest live view JPEG.
    public private(set) var frame: Data?
    public private(set) var framesPerSecond: Double = 0
    public private(set) var properties: [CameraProperty: PropertyState] = [:]
    public private(set) var isCapturing = false
    public private(set) var message: String?

    @ObservationIgnored private let coordinator: CameraCoordinator
    @ObservationIgnored private var session: PTPSession?
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?

    public init(coordinator: CameraCoordinator) {
        self.coordinator = coordinator
    }

    public func start() async {
        guard session == nil else { return }
        phase = .connecting
        do {
            let session = try await coordinator.acquireWiFi(.remote)
            self.session = session
            guard try await session.state.supportsRemote else {
                phase = .unsupported
                return
            }
            let frames = try await session.liveView()
            phase = .live
            listenForEvents()
            await loadProperties()
            liveTask = Task { [weak self] in
                var count = 0
                var windowStart = ContinuousClock.now
                do {
                    for try await frame in frames {
                        guard let self else { return }
                        self.frame = frame
                        count += 1
                        let elapsed = ContinuousClock.now - windowStart
                        if elapsed >= .seconds(1) {
                            self.framesPerSecond = Double(count) / (Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds))
                            count = 0
                            windowStart = .now
                        }
                    }
                } catch {
                    self?.phase = .failed(CameraCoordinator.message(for: error))
                }
            }
        } catch {
            phase = .failed(CameraCoordinator.message(for: error))
        }
    }

    public func stop() async {
        liveTask?.cancel()
        liveTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        if let session {
            await session.stopLiveView()
            self.session = nil
            coordinator.releaseWiFi(.remote)
        }
        frame = nil
        phase = .idle
    }

    public func capture() async {
        guard let session, !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        do {
            try await session.capture()
        } catch {
            message = "Capture failed: \(CameraCoordinator.message(for: error))"
        }
    }

    public func set(_ property: CameraProperty, to value: UInt32) async {
        guard let session else { return }
        do {
            try await session.setProperty(property.rawValue, to: value)
            properties[property]?.value = value
        } catch {
            message = "\(property.title): \(CameraCoordinator.message(for: error))"
            await refresh(property)
        }
    }

    public func dismissMessage() { message = nil }

    private func loadProperties() async {
        for property in CameraProperty.allCases { await refresh(property) }
    }

    private func refresh(_ property: CameraProperty) async {
        guard let session else { return }
        do {
            let desc = try await session.propertyDescriptor(property.rawValue)
            let choices: [UInt32] = switch desc.form {
            case .enumeration(let values): values
            case .range(let min, let max, let step) where step > 0 && (max - min) / step < 200:
                stride(from: min, through: max, by: Int32.Stride(step)).map { UInt32(bitPattern: $0) }
            default: []
            }
            properties[property] = PropertyState(property: property, value: desc.current, choices: choices, writable: desc.writable)
        } catch {
            // Not every body exposes every property.
            properties.removeValue(forKey: property)
        }
    }

    private func listenForEvents() {
        let events = coordinator.ptpEvents.subscribe()
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if case .propertyChanged(let code, let value) = event,
                   let property = CameraProperty(rawValue: code) {
                    self.properties[property]?.value = value
                }
            }
        }
    }
}
