import Foundation
#if canImport(Photos)
import Photos
#endif

public enum MediaSaveError: Error, Sendable, CustomStringConvertible {
    case photosAccessDenied
    case failed(String)

    public var description: String {
        switch self {
        case .photosAccessDenied: "Koko may not add to your photo library. Allow it in Settings › Privacy › Photos."
        case .failed(let message): "Saving failed: \(message)"
        }
    }
}

/// Where downloaded files end up.
enum MediaSaver {
    /// Add a downloaded file (plus an optional RAW companion) to Photos.
    /// The files are moved, so original EXIF (including the camera's GPS) is kept.
    /// Returns the new asset's local identifier.
    static func saveToPhotos(primary: URL, alternate: URL?, isVideo: Bool) async throws -> String {
        #if canImport(Photos)
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw MediaSaveError.photosAccessDenied }
        var identifier: String?
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                options.originalFilename = primary.lastPathComponent
                request.addResource(with: isVideo ? .video : .photo, fileURL: primary, options: options)
                if let alternate {
                    let rawOptions = PHAssetResourceCreationOptions()
                    rawOptions.shouldMoveFile = true
                    rawOptions.originalFilename = alternate.lastPathComponent
                    request.addResource(with: .alternatePhoto, fileURL: alternate, options: rawOptions)
                }
                identifier = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            throw MediaSaveError.failed(error.localizedDescription)
        }
        return identifier ?? ""
        #else
        throw MediaSaveError.failed("Photos is unavailable")
        #endif
    }

    /// Move a file into Documents/<folder>/, keeping its name unique.
    /// Returns the path relative to Documents.
    static func saveToFiles(_ file: URL, folder: String) throws -> String {
        let fm = FileManager.default
        let directory = URL.documentsDirectory.appending(path: sanitized(folder), directoryHint: .isDirectory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = file.lastPathComponent
        var target = directory.appending(path: name)
        var counter = 1
        while fm.fileExists(atPath: target.path(percentEncoded: false)) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            target = directory.appending(path: "\(base)-\(counter).\(ext)")
            counter += 1
        }
        try fm.moveItem(at: file, to: target)
        return "\(sanitized(folder))/\(target.lastPathComponent)"
    }

    private static func sanitized(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
        return cleaned.isEmpty ? "Camera" : cleaned
    }
}
