import Foundation

/// A location to hand to the camera. Coordinates must be WGS-84.
public struct GeoFix: Sendable, Hashable {
    public var latitude: Double
    public var longitude: Double
    /// Metres above sea level.
    public var altitude: Double
    public var timestamp: Date

    public init(latitude: Double, longitude: Double, altitude: Double, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.timestamp = timestamp
    }
}

public enum ShutterAction: Sendable {
    case press, focus, release

    var payload: [UInt8] {
        switch self {
        case .press: [0x02, 0x00]
        case .focus: [0x03, 0x00]
        case .release: [0x00, 0x00]
        }
    }
}

/// Byte encodings for values written to the camera. All little-endian.
public enum FujiPackets {
    /// 23-byte geotag packet: lat×1e7, lon×1e7, altitude (int32 each),
    /// 4 zero bytes, then the fix time in UTC (see `dateTime`).
    public static func geotag(_ fix: GeoFix) -> Data {
        var data = Data(capacity: 23)
        data.appendLE(scaled(fix.latitude))
        data.appendLE(scaled(fix.longitude))
        data.appendLE(clampedInt32(fix.altitude.rounded()))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(dateTime(fix.timestamp, timeZone: .gmt))
        return data
    }

    /// 7-byte date/time: year (uint16), month, day, hour, minute, second.
    public static func dateTime(_ date: Date, timeZone: TimeZone) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var data = Data(capacity: 7)
        data.appendLE(UInt16(c.year ?? 2000))
        data.append(contentsOf: [c.month, c.day, c.hour, c.minute, c.second].map { UInt8($0 ?? 0) })
        return data
    }

    /// Secure firmware: how often (seconds) the camera should ask for a location.
    public static func geotagSyncInterval(seconds: UInt16) -> Data {
        var data = Data(capacity: 2)
        data.appendLE(seconds)
        return data
    }

    /// Shutter writes go `command` first, then the action.
    public static let shutterCommand = Data([0x01, 0x00])

    public static func shutter(_ action: ShutterAction) -> Data {
        Data(action.payload)
    }

    private static func scaled(_ degrees: Double) -> Int32 {
        clampedInt32((degrees * 10_000_000).rounded())
    }

    private static func clampedInt32(_ value: Double) -> Int32 {
        guard value.isFinite else { return 0 }
        return Int32(min(max(value, Double(Int32.min)), Double(Int32.max)))
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
