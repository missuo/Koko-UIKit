import CoreBluetooth
import Foundation
import Testing
@testable import FujiBLE

@Suite struct FujiPacketsTests {
    @Test func geotagPacketLayout() {
        // 2026-12-19 10:20:30 UTC
        let date = Date(timeIntervalSince1970: 1_797_675_630)
        let fix = GeoFix(latitude: 35.6586, longitude: 139.7454, altitude: 42.4, timestamp: date)
        let bytes = [UInt8](FujiPackets.geotag(fix))

        #expect(bytes.count == 23)
        #expect(int32(bytes, at: 0) == 356_586_000)
        #expect(int32(bytes, at: 4) == 1_397_454_000)
        #expect(int32(bytes, at: 8) == 42)
        #expect(Array(bytes[12..<16]) == [0, 0, 0, 0])
        #expect(UInt16(bytes[16]) | UInt16(bytes[17]) << 8 == 2026)
        #expect(Array(bytes[18...]) == [12, 19, 10, 20, 30])
    }

    @Test func southernAndWesternHemispheresAreNegative() {
        let fix = GeoFix(latitude: -33.8568, longitude: -70.6483, altitude: -5, timestamp: .now)
        let bytes = [UInt8](FujiPackets.geotag(fix))
        #expect(int32(bytes, at: 0) == -338_568_000)
        #expect(int32(bytes, at: 4) == -706_483_000)
        #expect(int32(bytes, at: 8) == -5)
    }

    @Test func dateTimeUsesRequestedTimeZone() throws {
        let date = Date(timeIntervalSince1970: 1_797_675_630) // 10:20:30 UTC
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let bytes = [UInt8](FujiPackets.dateTime(date, timeZone: tokyo))
        #expect(bytes.count == 7)
        #expect(Array(bytes[2...]) == [12, 19, 19, 20, 30])
    }

    @Test func syncIntervalIsUInt16LE() {
        #expect([UInt8](FujiPackets.geotagSyncInterval(seconds: 10)) == [0x0A, 0x00])
    }

    @Test func parsesSecureAdvertisement() {
        let data = Data([0xD8, 0x04, 0x01, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE])
        let ad = FujiAdvertisement(manufacturerData: data, serviceUUIDs: [FujiGATT.Advertised.secure])
        #expect(ad == FujiAdvertisement(variant: .secure, identifier: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE]))
    }

    @Test func parsesBasicAdvertisement() {
        let data = Data([0xD8, 0x04, 0x02, 0x11, 0x22, 0x33, 0x44])
        let ad = FujiAdvertisement(manufacturerData: data, serviceUUIDs: [FujiGATT.Advertised.basicXApp])
        #expect(ad == FujiAdvertisement(variant: .basic, identifier: [0x11, 0x22, 0x33, 0x44]))
    }

    @Test func rejectsOtherManufacturers() {
        let data = Data([0x4C, 0x00, 0x02, 0x11, 0x22, 0x33, 0x44])
        #expect(FujiAdvertisement(manufacturerData: data, serviceUUIDs: [FujiGATT.Advertised.basicXApp]) == nil)
    }

    @Test func secureAck() {
        #expect(FujiAdvertisement.secureAck(forStatus: Data([1, 2, 3, 4])) == Data([1, 2, 3, 0x20]))
        #expect(FujiAdvertisement.secureAck(forStatus: Data([1])) == nil)
    }

    private func int32(_ bytes: [UInt8], at offset: Int) -> Int32 {
        let raw = UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        return Int32(bitPattern: raw)
    }
}
