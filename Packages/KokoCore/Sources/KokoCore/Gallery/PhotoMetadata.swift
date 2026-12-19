import CoreLocation
import Foundation
import ImageIO

/// Shooting data read from the start of an original file (JPEG, or the JPEG
/// embedded in a RAF), without downloading the whole file.
public struct PhotoMetadata: Codable, Sendable, Equatable {
    public var make: String?
    public var model: String?
    public var lens: String?
    public var dateTaken: Date?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var iso: Int?
    public var exposureBias: Double?
    public var focalLength: Double?
    public var focalLength35mm: Int?
    public var exposureProgram: Int?
    public var meteringMode: Int?
    public var flashFired: Bool?
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?
    public var direction: Double?
    /// Fuji MakerNote.
    public var filmSimulation: String?
    public var whiteBalance: String?
    public var dynamicRange: String?

    public var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public var isEmpty: Bool { self == PhotoMetadata() }

    // MARK: Display

    public var shutterText: String? {
        guard let t = exposureTime, t > 0 else { return nil }
        if t >= 1 { return t == t.rounded() ? "\(Int(t))s" : String(format: "%.1fs", t) }
        return "1/\(Int((1 / t).rounded()))s"
    }

    public var apertureText: String? { fNumber.map { String(format: "f/%.1f", $0) } }

    public var exposureBiasText: String? {
        guard let bias = exposureBias else { return nil }
        if abs(bias) < 0.01 { return "±0 EV" }
        return String(format: "%+.1f EV", bias)
    }

    public var focalLengthText: String? {
        guard let focalLength else { return nil }
        let base = focalLength == focalLength.rounded() ? "\(Int(focalLength)) mm" : String(format: "%.1f mm", focalLength)
        if let equivalent = focalLength35mm, equivalent > 0, equivalent != Int(focalLength.rounded()) {
            return base + " (\(equivalent) mm eq.)"
        }
        return base
    }

    public var exposureProgramText: String? {
        switch exposureProgram {
        case 1: "Manual"
        case 2: "Program AE"
        case 3: "Aperture priority"
        case 4: "Shutter priority"
        default: nil
        }
    }

    public var meteringText: String? {
        switch meteringMode {
        case 1: "Average"
        case 2: "Center-weighted"
        case 3: "Spot"
        case 5: "Multi"
        default: nil
        }
    }
}

public enum PhotoMetadataReader {
    /// Bytes to read from the start of a file; Fuji's EXIF block (with its
    /// thumbnail and MakerNote) fits well within this.
    public static let headerLength: UInt32 = 128 * 1024

    /// Where the embedded JPEG of a RAF starts, from the RAF header.
    public static func embeddedJPEGOffset(rafHeader data: Data) -> UInt32? {
        guard data.count >= 92, data.starts(with: Array("FUJIFILMCCD-RAW".utf8)) else { return nil }
        let offset = data.withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 84, as: UInt32.self))
        }
        return offset > 0 ? offset : nil
    }

    /// Parse a JPEG (possibly truncated after its headers).
    public static func read(jpeg data: Data) -> PhotoMetadata {
        var meta = PhotoMetadata()
        if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            apply(properties, to: &meta)
        }
        applyFujiMakerNote(in: data, to: &meta)
        return meta
    }

    static func apply(_ properties: [CFString: Any], to meta: inout PhotoMetadata) {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]

        meta.make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
        meta.model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        meta.lens = (exif[kCGImagePropertyExifLensModel] as? String) ?? (aux[kCGImagePropertyExifAuxLensModel] as? String)
        meta.pixelWidth = (exif[kCGImagePropertyExifPixelXDimension] as? Int) ?? (properties[kCGImagePropertyPixelWidth] as? Int)
        meta.pixelHeight = (exif[kCGImagePropertyExifPixelYDimension] as? Int) ?? (properties[kCGImagePropertyPixelHeight] as? Int)
        meta.exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double
        meta.fNumber = exif[kCGImagePropertyExifFNumber] as? Double
        meta.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        meta.exposureBias = exif[kCGImagePropertyExifExposureBiasValue] as? Double
        meta.focalLength = exif[kCGImagePropertyExifFocalLength] as? Double
        meta.focalLength35mm = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int
        meta.exposureProgram = exif[kCGImagePropertyExifExposureProgram] as? Int
        meta.meteringMode = exif[kCGImagePropertyExifMeteringMode] as? Int
        if let flash = exif[kCGImagePropertyExifFlash] as? Int { meta.flashFired = flash & 1 == 1 }

        if let original = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            if let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String {
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ssXXX"
                meta.dateTaken = formatter.date(from: original + offset)
            }
            if meta.dateTaken == nil {
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
                formatter.timeZone = .current
                meta.dateTaken = formatter.date(from: original)
            }
        }

        if let lat = gps[kCGImagePropertyGPSLatitude] as? Double, let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
            let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String ?? "N"
            let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String ?? "E"
            meta.latitude = latRef == "S" ? -lat : lat
            meta.longitude = lonRef == "W" ? -lon : lon
            if let altitude = gps[kCGImagePropertyGPSAltitude] as? Double {
                meta.altitude = (gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 1 ? -altitude : altitude
            }
            meta.direction = gps[kCGImagePropertyGPSImgDirection] as? Double
        }
    }

    // MARK: Fuji MakerNote

    /// The MakerNote starts with "FUJIFILM" and a little-endian offset (from
    /// the MakerNote start) to its IFD; value offsets are relative to it too.
    static func applyFujiMakerNote(in data: Data, to meta: inout PhotoMetadata) {
        let bytes = [UInt8](data)
        let marker = Array("FUJIFILM".utf8)
        guard let start = firstIndex(of: marker, in: bytes, limit: min(bytes.count, 256 * 1024)) else { return }
        func u16(_ i: Int) -> Int? { i + 2 <= bytes.count ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 : nil }
        func u32(_ i: Int) -> Int? {
            i + 4 <= bytes.count ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24 : nil
        }
        guard let ifdOffset = u32(start + 8), let count = u16(start + ifdOffset), count < 512 else { return }
        var tags: [Int: Int] = [:]
        for index in 0..<count {
            let entry = start + ifdOffset + 2 + index * 12
            guard let tag = u16(entry), let type = u16(entry + 2), let n = u32(entry + 4), n == 1 else { continue }
            switch type {
            case 3: tags[tag] = u16(entry + 8)   // SHORT
            case 4: tags[tag] = u32(entry + 8)   // LONG
            default: break
            }
        }
        meta.filmSimulation = filmSimulation(filmMode: tags[0x1401], saturation: tags[0x1003])
        if let wb = tags[0x1002] { meta.whiteBalance = whiteBalances[wb] }
        if let dr = tags[0x1403], dr > 0 { meta.dynamicRange = "DR\(dr)" }
    }

    static func filmSimulation(filmMode: Int?, saturation: Int?) -> String? {
        // Monochrome looks are stored as "saturation" and come without a film mode.
        if let saturation, let mono = monochrome[saturation] { return mono }
        guard let filmMode else { return nil }
        return filmModes[filmMode]
    }

    static let filmModes: [Int: String] = [
        0x000: "PROVIA", 0x100: "PROVIA", 0x110: "PROVIA", 0x120: "ASTIA", 0x130: "PROVIA",
        0x200: "Velvia", 0x300: "ASTIA", 0x400: "Velvia", 0x500: "PRO Neg. Std", 0x501: "PRO Neg. Hi",
        0x600: "Classic Chrome", 0x700: "ETERNA", 0x800: "Classic Neg.", 0x900: "ETERNA Bleach Bypass",
        0xA00: "Nostalgic Neg.", 0xB00: "REALA ACE",
    ]

    static let monochrome: [Int: String] = [
        0x300: "Monochrome", 0x301: "Monochrome+R", 0x302: "Monochrome+Ye", 0x303: "Monochrome+G",
        0x310: "Sepia", 0x500: "ACROS", 0x501: "ACROS+R", 0x502: "ACROS+Ye", 0x503: "ACROS+G",
    ]

    static let whiteBalances: [Int: String] = [
        0x000: "Auto", 0x001: "Auto (white priority)", 0x002: "Auto (ambience priority)",
        0x100: "Daylight", 0x200: "Shade", 0x300: "Fluorescent 1", 0x301: "Fluorescent 2", 0x302: "Fluorescent 3",
        0x400: "Incandescent", 0x500: "Flash", 0x600: "Underwater",
        0xF00: "Custom 1", 0xF01: "Custom 2", 0xF02: "Custom 3", 0xF03: "Custom 4", 0xF04: "Custom 5",
        0xFF0: "Kelvin",
    ]

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], limit: Int) -> Int? {
        guard needle.count <= limit else { return nil }
        var i = 0
        while i <= limit - needle.count {
            if haystack[i] == needle[0], Array(haystack[i..<i + needle.count]) == needle { return i }
            i += 1
        }
        return nil
    }
}
