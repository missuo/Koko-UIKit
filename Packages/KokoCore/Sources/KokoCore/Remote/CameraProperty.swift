import Foundation

/// Exposure properties the remote screen shows, with Fuji's value encodings.
public enum CameraProperty: UInt16, CaseIterable, Sendable {
    case filmSimulation = 0xD001
    case iso = 0xD02A
    case shutterSpeed = 0xD219
    case aperture = 0x5007
    case exposureCompensation = 0x5010
    case whiteBalance = 0x5005
    case focusMode = 0x500A

    public var title: String {
        switch self {
        case .filmSimulation: "Film Simulation"
        case .iso: "ISO"
        case .shutterSpeed: "Shutter"
        case .aperture: "Aperture"
        case .exposureCompensation: "Exposure"
        case .whiteBalance: "White Balance"
        case .focusMode: "Focus"
        }
    }

    public var symbolName: String {
        switch self {
        case .filmSimulation: "film"
        case .iso: "camera.aperture"
        case .shutterSpeed: "timer"
        case .aperture: "camera.aperture"
        case .exposureCompensation: "plusminus"
        case .whiteBalance: "thermometer.sun"
        case .focusMode: "scope"
        }
    }

    /// Human-readable value.
    public func format(_ raw: UInt32) -> String {
        switch self {
        case .filmSimulation:
            return Self.filmSimulations[raw] ?? "Film \(raw)"
        case .iso:
            if raw == 0xFFFF_FFFF { return "Auto" }
            let value = raw & 0x00FF_FFFF
            if raw & 0x8000_0000 != 0 { return "Auto \(value)" }
            if raw & 0x4000_0000 != 0 { return value < 160 ? "L\(value)" : "H\(value)" }
            return "\(value)"
        case .shutterSpeed:
            // Fuji reports exposure time in microseconds; 0 / high bit = automatic.
            let micros = raw & 0x7FFF_FFFF
            if micros == 0 || raw & 0x8000_0000 != 0 { return "Auto" }
            let seconds = Double(micros) / 1_000_000
            if seconds >= 1 { return seconds == seconds.rounded() ? "\(Int(seconds))\"" : String(format: "%.1f\"", seconds) }
            return "1/\(Int((1 / seconds).rounded()))"
        case .aperture:
            if raw == 0 || raw == 0xFFFF { return "Auto" }
            return String(format: "f/%.1f", Double(raw) / 100)
        case .exposureCompensation:
            let value = Double(Int16(truncatingIfNeeded: raw)) / 1000
            if abs(value) < 0.01 { return "±0" }
            return String(format: "%+.1f", value)
        case .whiteBalance:
            return Self.whiteBalances[raw] ?? String(format: "WB 0x%04X", raw)
        case .focusMode:
            return Self.focusModes[raw] ?? String(format: "0x%04X", raw)
        }
    }

    static let filmSimulations: [UInt32: String] = [
        1: "PROVIA", 2: "Velvia", 3: "ASTIA", 4: "PRO Neg. Hi", 5: "PRO Neg. Std",
        6: "Monochrome", 7: "Monochrome+Ye", 8: "Monochrome+R", 9: "Monochrome+G", 10: "Sepia",
        11: "Classic Chrome", 12: "ACROS", 13: "ACROS+Ye", 14: "ACROS+R", 15: "ACROS+G",
        16: "ETERNA", 17: "Classic Neg.", 18: "ETERNA Bleach Bypass", 19: "Nostalgic Neg.", 20: "REALA ACE",
    ]

    static let whiteBalances: [UInt32: String] = [
        0x0002: "Auto", 0x0004: "Daylight", 0x0006: "Incandescent",
        0x8001: "Fluorescent 1", 0x8002: "Fluorescent 2", 0x8003: "Fluorescent 3",
        0x8006: "Shade", 0x8007: "Kelvin", 0x8008: "Custom 1", 0x8009: "Custom 2", 0x800A: "Underwater",
        0x800B: "Custom 3", 0x800C: "Auto White Priority", 0x800D: "Auto Ambience",
    ]

    static let focusModes: [UInt32: String] = [
        0x0001: "Manual", 0x8001: "AF-S", 0x8002: "AF-C",
    ]
}
