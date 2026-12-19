import FujiPTP
import Foundation
import SwiftData

/// One file Koko already imported.
@Model
final class ImportedItem {
    #Unique<ImportedItem>([\.key])

    var key: String
    var cameraKey: String
    var filename: String
    var size: Int64
    var importedAt: Date
    /// PHAsset local identifier, or the path relative to Documents.
    var destination: String?

    init(key: String, cameraKey: String, filename: String, size: Int64, destination: String?) {
        self.key = key
        self.cameraKey = cameraKey
        self.filename = filename
        self.size = size
        self.importedAt = .now
        self.destination = destination
    }
}

/// Remembers imported files so galleries can mark them and transfers skip them.
/// Key: camera, file name, capture time and size (file names repeat every 10 000 shots).
@MainActor
public final class DownloadIndex {
    private let container: ModelContainer
    private var cache: Set<String> = []

    public init(inMemory: Bool = false, directory: URL = URL.applicationSupportDirectory) {
        let configuration = inMemory
            ? ModelConfiguration(isStoredInMemoryOnly: true)
            : ModelConfiguration(url: directory.appending(path: "downloads.store"))
        do {
            container = try ModelContainer(for: ImportedItem.self, configurations: configuration)
        } catch {
            Log.transfer.error("download index unavailable (\(error)); using memory")
            container = try! ModelContainer(for: ImportedItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }
        let keys = (try? container.mainContext.fetch(FetchDescriptor<ImportedItem>()))?.map(\.key) ?? []
        cache = Set(keys)
    }

    public static func key(cameraKey: String, info: PTPObjectInfo) -> String {
        let date = info.captureDate.map { c in
            String(format: "%04d%02d%02dT%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        } ?? "-"
        return "\(cameraKey)|\(info.filename)|\(date)|\(info.size)"
    }

    public func contains(cameraKey: String, info: PTPObjectInfo) -> Bool {
        cache.contains(Self.key(cameraKey: cameraKey, info: info))
    }

    public func record(cameraKey: String, info: PTPObjectInfo, destination: String?) {
        let key = Self.key(cameraKey: cameraKey, info: info)
        guard !cache.contains(key) else { return }
        cache.insert(key)
        container.mainContext.insert(ImportedItem(key: key, cameraKey: cameraKey, filename: info.filename, size: info.size, destination: destination))
        do {
            try container.mainContext.save()
        } catch {
            Log.transfer.error("saving download index failed: \(error)")
        }
    }

    public func forget(cameraKey: String) {
        try? container.mainContext.delete(model: ImportedItem.self, where: #Predicate { $0.cameraKey == cameraKey })
        try? container.mainContext.save()
        cache = cache.filter { !$0.hasPrefix(cameraKey + "|") }
    }

    public var count: Int { cache.count }
}
