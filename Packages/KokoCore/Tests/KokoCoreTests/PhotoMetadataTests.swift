import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import KokoCore

@Suite struct PhotoMetadataTests {
    /// A 1200×800 JPEG with EXIF and GPS, like a camera original.
    private func sampleJPEG() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in stride(from: 0, to: 1200, by: 7) {   // noise-ish content so the file is large
            context.setFillColor(CGColor(red: CGFloat(x % 255) / 255, green: 0.4, blue: CGFloat((x * 7) % 255) / 255, alpha: 1))
            context.fill(CGRect(x: x, y: (x * 13) % 800, width: 7, height: 200))
        }
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "FUJIFILM", kCGImagePropertyTIFFModel: "X-S20"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifExposureTime: 1.0 / 250,
                kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifISOSpeedRatings: [400],
                kCGImagePropertyExifFocalLength: 23.0,
                kCGImagePropertyExifFocalLenIn35mmFilm: 35,
                kCGImagePropertyExifExposureBiasValue: -0.67,
                kCGImagePropertyExifLensModel: "XF23mmF2 R WR",
                kCGImagePropertyExifDateTimeOriginal: "2026:12:19 10:30:00",
                kCGImagePropertyExifOffsetTimeOriginal: "+08:00",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.15073, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 121.41085, kCGImagePropertyGPSLongitudeRef: "E",
                kCGImagePropertyGPSAltitude: 12.0,
            ],
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func readsExposureAndGPSFromTruncatedHeader() throws {
        let full = try sampleJPEG()
        // Only the first 32 KB, as read from the camera with GetPartialObject.
        let head = full.prefix(32 * 1024)
        #expect(head.count < full.count)
        let meta = PhotoMetadataReader.read(jpeg: Data(head))
        #expect(meta.model == "X-S20")
        #expect(meta.lens == "XF23mmF2 R WR")
        #expect(meta.shutterText == "1/250s")
        #expect(meta.apertureText == "f/2.8")
        #expect(meta.iso == 400)
        #expect(meta.exposureBiasText == "-0.7 EV")
        #expect(meta.focalLengthText == "23 mm (35 mm eq.)")
        #expect(abs((meta.latitude ?? 0) - 31.15073) < 0.0001)
        #expect(abs((meta.longitude ?? 0) - 121.41085) < 0.0001)
        let expected = ISO8601DateFormatter().date(from: "2026-12-19T10:30:00+08:00")
        #expect(meta.dateTaken == expected)
    }

    @Test func rafHeaderPointsAtEmbeddedJPEG() {
        var header = Data("FUJIFILMCCD-RAW 0201FF383501".utf8)
        header.append(Data(count: 92 - header.count))
        header.replaceSubrange(84..<88, with: [0x00, 0x00, 0x01, 0x94])
        #expect(PhotoMetadataReader.embeddedJPEGOffset(rafHeader: header) == 0x194)
        #expect(PhotoMetadataReader.embeddedJPEGOffset(rafHeader: Data(count: 100)) == nil)
    }

    @Test func fujiFilmSimulationNames() {
        #expect(PhotoMetadataReader.filmSimulation(filmMode: 0x600, saturation: 0) == "Classic Chrome")
        #expect(PhotoMetadataReader.filmSimulation(filmMode: nil, saturation: 0x500) == "ACROS")
        #expect(PhotoMetadataReader.filmSimulation(filmMode: 0xB00, saturation: nil) == "REALA ACE")
    }
}
