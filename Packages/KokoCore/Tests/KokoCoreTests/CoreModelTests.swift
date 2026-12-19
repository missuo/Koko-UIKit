import FujiPTP
import Foundation
import Testing
@testable import KokoCore

@Suite struct CameraPropertyTests {
    @Test func iso() {
        #expect(CameraProperty.iso.format(200) == "200")
        #expect(CameraProperty.iso.format(0x8000_1900) == "Auto 6400")
        #expect(CameraProperty.iso.format(0x4000_0064) == "L100")
        #expect(CameraProperty.iso.format(0xFFFF_FFFF) == "Auto")
    }

    @Test func shutterSpeed() {
        #expect(CameraProperty.shutterSpeed.format(4_000) == "1/250")
        #expect(CameraProperty.shutterSpeed.format(2_000_000) == "2\"")
        #expect(CameraProperty.shutterSpeed.format(0) == "Auto")
    }

    @Test func apertureAndExposure() {
        #expect(CameraProperty.aperture.format(280) == "f/2.8")
        #expect(CameraProperty.exposureCompensation.format(0) == "±0")
        #expect(CameraProperty.exposureCompensation.format(UInt32(bitPattern: Int32(-1000)) & 0xFFFF) == "-1.0")
        #expect(CameraProperty.exposureCompensation.format(667) == "+0.7")
    }

    @Test func namedValues() {
        #expect(CameraProperty.filmSimulation.format(2) == "Velvia")
        #expect(CameraProperty.filmSimulation.format(99) == "Film 99")
        #expect(CameraProperty.whiteBalance.format(0x0002) == "Auto")
    }
}

@MainActor
@Suite struct CameraStoreTests {
    @Test func persistsAcrossInstances() throws {
        let dir = URL.temporaryDirectory.appending(path: "koko-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = PairedCamera(id: UUID(), name: "X-T5", pairing: nil)
        let second = PairedCamera(id: UUID(), name: "X100VI", pairing: nil)
        let store = CameraStore(directory: dir)
        store.upsert(first)
        store.upsert(second)
        #expect(store.activeCameraID == first.id)
        store.setActive(second.id)
        store.update(first.id) { $0.name = "Renamed" }

        // Dates must survive the round trip (regression: ISO-8601 written, Double read).
        let reloaded = CameraStore(directory: dir)
        #expect(reloaded.cameras.map(\.name) == ["Renamed", "X100VI"])
        #expect(reloaded.activeCameraID == second.id)

        reloaded.remove(second.id)
        #expect(reloaded.activeCameraID == first.id)
    }
}

@MainActor
@Suite struct DownloadIndexTests {
    private func info(_ name: String, size: Int64 = 1000, format: PTPObjectFormat = .jpeg) -> PTPObjectInfo {
        PTPObjectInfo(handle: 1, storageID: 0x10001, format: format, size: size, imageWidth: 6000, imageHeight: 4000,
                      filename: name, captureDate: DateComponents(year: 2026, month: 12, day: 19, hour: 10, minute: 0, second: 0),
                      orientation: 1)
    }

    @Test func recordsAndForgets() {
        let index = DownloadIndex(inMemory: true)
        #expect(!index.contains(cameraKey: "a", info: info("DSCF0001.JPG")))
        index.record(cameraKey: "a", info: info("DSCF0001.JPG"), destination: nil)
        #expect(index.contains(cameraKey: "a", info: info("DSCF0001.JPG")))
        // Same name on another camera, or a different file reusing the name, is new.
        #expect(!index.contains(cameraKey: "b", info: info("DSCF0001.JPG")))
        #expect(!index.contains(cameraKey: "a", info: info("DSCF0001.JPG", size: 2000)))
        index.forget(cameraKey: "a")
        #expect(!index.contains(cameraKey: "a", info: info("DSCF0001.JPG")))
    }

    @Test func foldersAreRecognised() {
        #expect(info("DCIM", format: .association).isFolder)
        #expect(!info("DSCF0001.JPG").isFolder)
        #expect(info("DSCF0001.RAF", format: .raf).isRAW)
    }
}
