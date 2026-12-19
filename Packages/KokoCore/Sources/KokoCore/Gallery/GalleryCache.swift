import FujiPTP
import Foundation

/// On-disk cache of a camera's card listing, thumbnails and EXIF, so the
/// gallery opens instantly and only asks the camera about what changed.
///
/// Fuji handles are positions in the card listing (oldest = 1): new shots
/// append, so cached handle → info pairs stay valid until files are deleted
/// or the card changes, which `validate` detects by spot checks.
@MainActor
final class GalleryCache {
    private struct Listing: Codable {
        var storageID: Int32
        var handles: [UInt32]
        var infos: [UInt32: PTPObjectInfo]
    }

    private let directory: URL
    private var listing = Listing(storageID: 0, handles: [], infos: [:])
    private var saveTask: Task<Void, Never>?

    init(cameraID: UUID) {
        directory = URL.cachesDirectory.appending(path: "Gallery/\(cameraID.uuidString)", directoryHint: .isDirectory)
        for sub in ["thumbs", "meta"] {
            try? FileManager.default.createDirectory(at: directory.appending(path: sub), withIntermediateDirectories: true)
        }
        if let data = try? Data(contentsOf: listingURL), let saved = try? JSONDecoder().decode(Listing.self, from: data) {
            listing = saved
        }
    }

    private var listingURL: URL { directory.appending(path: "listing.json") }

    var storageID: Int32 { listing.storageID }
    var handles: [UInt32] { listing.handles }
    var infos: [UInt32: PTPObjectInfo] { listing.infos }

    static func identity(_ info: PTPObjectInfo) -> String {
        let date = info.captureDate.map { c in
            String(format: "%04d%02d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        } ?? "0"
        let safeName = info.filename.replacingOccurrences(of: "/", with: "_")
        return "\(safeName)-\(info.size)-\(date)"
    }

    // MARK: Listing

    /// Adopt the camera's current handles; drops cached infos for handles that vanished.
    func setHandles(_ handles: [UInt32], storageID: Int32) {
        if storageID != listing.storageID {
            listing = Listing(storageID: storageID, handles: handles, infos: [:])
        } else {
            let keep = Set(handles)
            listing.handles = handles
            listing.infos = listing.infos.filter { keep.contains($0.key) }
        }
        scheduleSave()
    }

    func store(_ info: PTPObjectInfo) {
        listing.infos[info.handle] = info
        scheduleSave()
    }

    func remove(_ handle: UInt32) {
        listing.handles.removeAll { $0 == handle }
        listing.infos.removeValue(forKey: handle)
        scheduleSave()
    }

    /// Forget every cached info (the card no longer matches the cache).
    func invalidateInfos() {
        listing.infos.removeAll()
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        guard let data = try? JSONEncoder().encode(listing) else { return }
        try? data.write(to: listingURL, options: .atomic)
    }

    // MARK: Thumbnails and metadata (keyed by file identity, so they survive handle changes)

    func thumbnail(for info: PTPObjectInfo) -> Data? {
        try? Data(contentsOf: directory.appending(path: "thumbs/\(Self.identity(info)).jpg"))
    }

    func storeThumbnail(_ data: Data, for info: PTPObjectInfo) {
        try? data.write(to: directory.appending(path: "thumbs/\(Self.identity(info)).jpg"), options: .atomic)
    }

    func metadata(for info: PTPObjectInfo) -> PhotoMetadata? {
        guard let data = try? Data(contentsOf: directory.appending(path: "meta/\(Self.identity(info)).json")) else { return nil }
        return try? JSONDecoder().decode(PhotoMetadata.self, from: data)
    }

    func storeMetadata(_ metadata: PhotoMetadata, for info: PTPObjectInfo) {
        guard let data = try? JSONEncoder().encode(metadata) else { return }
        try? data.write(to: directory.appending(path: "meta/\(Self.identity(info)).json"), options: .atomic)
    }
}
