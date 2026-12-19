import CoreBluetooth
import Foundation

// CBUUID is an immutable value object; CoreBluetooth just never annotated it.
extension CBUUID: @retroactive @unchecked Sendable {}

public enum BLEError: Error, Sendable, Equatable, CustomStringConvertible {
    case poweredOff
    case unauthorized
    case unsupported
    case unknownPeripheral
    case disconnected(String?)
    case timeout(String)
    case missingCharacteristic(String)
    case attribute(String)
    case handshake(String)
    /// The camera did not bring up its access point (usually: not on the shooting screen).
    case cameraBusy

    public var description: String {
        switch self {
        case .poweredOff: "Bluetooth is off"
        case .unauthorized: "Bluetooth permission was denied"
        case .unsupported: "Bluetooth LE is not supported"
        case .unknownPeripheral: "The camera is not known to this device"
        case .disconnected(let reason): "Disconnected" + (reason.map { ": \($0)" } ?? "")
        case .timeout(let what): "Timed out: \(what)"
        case .missingCharacteristic(let uuid): "Missing characteristic \(uuid)"
        case .attribute(let message): "GATT error: \(message)"
        case .handshake(let message): "Handshake failed: \(message)"
        case .cameraBusy: "The camera is busy. Switch it to the shooting screen and try again."
        }
    }
}
