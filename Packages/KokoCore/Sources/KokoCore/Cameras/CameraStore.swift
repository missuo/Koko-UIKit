import Foundation
import Observation

/// Paired cameras, persisted as JSON in Application Support.
@MainActor
@Observable
public final class CameraStore {
    public private(set) var cameras: [PairedCamera] = []
    /// The camera Koko keeps a Bluetooth link to. Only one at a time.
    public private(set) var activeCameraID: UUID?

    @ObservationIgnored private let fileURL: URL

    private struct Snapshot: Codable {
        var cameras: [PairedCamera]
        var activeCameraID: UUID?
    }

    public init(directory: URL = URL.applicationSupportDirectory) {
        fileURL = directory.appending(path: "cameras.json")
        load()
    }

    public var activeCamera: PairedCamera? {
        cameras.first { $0.id == activeCameraID }
    }

    public func camera(_ id: UUID) -> PairedCamera? {
        cameras.first { $0.id == id }
    }

    /// Add or replace a camera. The first camera becomes active.
    public func upsert(_ camera: PairedCamera) {
        if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
            cameras[index] = camera
        } else {
            cameras.append(camera)
        }
        if activeCameraID == nil || !cameras.contains(where: { $0.id == activeCameraID }) { activeCameraID = camera.id }
        save()
    }

    public func update(_ id: UUID, _ change: (inout PairedCamera) -> Void) {
        guard let index = cameras.firstIndex(where: { $0.id == id }) else { return }
        var camera = cameras[index]
        change(&camera)
        guard camera != cameras[index] else { return }
        cameras[index] = camera
        save()
    }

    public func remove(_ id: UUID) {
        cameras.removeAll { $0.id == id }
        if activeCameraID == id { activeCameraID = cameras.first?.id }
        save()
    }

    public func setActive(_ id: UUID?) {
        guard activeCameraID != id else { return }
        activeCameraID = id
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(Snapshot.self, from: data)
            cameras = snapshot.cameras
            activeCameraID = snapshot.activeCameraID
        } catch {
            Log.app.error("cameras.json unreadable: \(error)")
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(Snapshot(cameras: cameras, activeCameraID: activeCameraID))
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Log.app.error("saving cameras failed: \(error)")
        }
    }
}
