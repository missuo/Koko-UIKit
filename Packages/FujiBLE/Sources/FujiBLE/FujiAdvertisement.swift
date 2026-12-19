import CoreBluetooth
import Foundation

/// Which BLE dialect a camera speaks.
public enum FujiVariant: String, Codable, Sendable {
    /// Firmware from about July 2025: bonding, identified by a 5-byte serial.
    case secure
    /// Older firmware: pairing proven by a 4-byte token from the advertisement.
    case basic
}

/// A parsed Fujifilm advertisement.
///
/// Manufacturer data layout (CoreBluetooth includes the company ID):
/// - Basic: `D8 04 | 02 | token[4]` (7 bytes)
/// - Secure: `D8 04 | type | serial[5]` (8 bytes), with service `A9D2B304…` advertised
public struct FujiAdvertisement: Sendable, Hashable {
    public var variant: FujiVariant
    /// Basic: the pairing token. Secure: the camera serial.
    public var identifier: [UInt8]

    static let basicLength = 7
    static let secureLength = 8
    static let basicTokenType: UInt8 = 0x02

    public init(variant: FujiVariant, identifier: [UInt8]) {
        self.variant = variant
        self.identifier = identifier
    }

    /// Parse from a CoreBluetooth advertisement dictionary.
    public init?(advertisementData: [String: Any]) {
        guard let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data else { return nil }
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        self.init(manufacturerData: data, serviceUUIDs: services)
    }

    public init?(manufacturerData: Data, serviceUUIDs: [CBUUID]) {
        let bytes = [UInt8](manufacturerData)
        guard bytes.count >= 3 else { return nil }
        let company = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
        guard company == FujiGATT.companyID else { return nil }

        if bytes.count == Self.secureLength, serviceUUIDs.contains(FujiGATT.Advertised.secure) {
            self.init(variant: .secure, identifier: Array(bytes[3...]))
        } else if bytes.count == Self.basicLength, bytes[2] == Self.basicTokenType,
                  serviceUUIDs.contains(FujiGATT.Advertised.basicRemote) || serviceUUIDs.contains(FujiGATT.Advertised.basicXApp) {
            self.init(variant: .basic, identifier: Array(bytes[3...]))
        } else {
            return nil
        }
    }

    /// The ack a Secure camera expects after its STATUS characteristic was read:
    /// the first three bytes of the status value followed by `0x20`.
    public static func secureAck(forStatus status: Data) -> Data? {
        guard status.count >= 3 else { return nil }
        return Data(status.prefix(3)) + [0x20]
    }
}
