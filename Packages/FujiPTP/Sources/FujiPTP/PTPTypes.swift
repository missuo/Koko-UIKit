import CFuji
import Foundation

/// How the camera's network was reached.
public enum PTPTransport: Sendable, Hashable, Codable {
    /// Camera menu "Wireless communication" (no BLE involved).
    case wirelessCommunication
    /// Camera access point brought up over BLE by Koko (XApp-style handoff).
    case bluetoothHandoff
    /// Camera menu "PC AutoSave"; found by local-network discovery.
    case autoSave
    /// Camera menu "Wireless tether shooting"; found by local-network discovery.
    case wirelessTether

    var cValue: KokoTransport {
        switch self {
        case .wirelessCommunication: KOKO_TRANSPORT_WIRELESS_COMM
        case .bluetoothHandoff: KOKO_TRANSPORT_XAPP_WIRELESS_COMM
        case .autoSave: KOKO_TRANSPORT_AUTOSAVE
        case .wirelessTether: KOKO_TRANSPORT_WIRELESS_TETHER
        }
    }

    init(_ c: KokoTransport) {
        switch c {
        case KOKO_TRANSPORT_XAPP_WIRELESS_COMM: self = .bluetoothHandoff
        case KOKO_TRANSPORT_AUTOSAVE: self = .autoSave
        case KOKO_TRANSPORT_WIRELESS_TETHER: self = .wirelessTether
        default: self = .wirelessCommunication
        }
    }
}

/// The camera's mode (PTP property 0xDF00).
public enum PTPCameraState: Sendable, Hashable {
    case waitingForAccess
    /// "Send to smartphone" from the camera menu: the camera pushes chosen images.
    case multipleTransfer
    case fullAccess
    case pcAutoSave
    case remoteAccess
    case remoteImageView
    case unknown(Int32)

    init(_ raw: Int32) {
        switch raw {
        case Int32(KOKO_CAMERA_WAIT_FOR_ACCESS.rawValue): self = .waitingForAccess
        case Int32(KOKO_CAMERA_MULTIPLE_TRANSFER.rawValue): self = .multipleTransfer
        case Int32(KOKO_CAMERA_FULL_ACCESS.rawValue): self = .fullAccess
        case Int32(KOKO_CAMERA_PC_AUTO_SAVE.rawValue): self = .pcAutoSave
        case Int32(KOKO_CAMERA_REMOTE_ACCESS.rawValue): self = .remoteAccess
        case Int32(KOKO_CAMERA_REMOTE_IMG_VIEW.rawValue), Int32(KOKO_CAMERA_REMOTE_IMG_VIEW_XAPP.rawValue): self = .remoteImageView
        default: self = .unknown(raw)
        }
    }
}

public struct PTPSessionState: Sendable, Hashable {
    public var transport: PTPTransport
    public var cameraState: PTPCameraState
    /// Objects in the current view, nil if unknown.
    public var objectCount: Int?
    public var remoteVersion: Int32?
    public var supportsRemote: Bool
    public var liveViewActive: Bool

    init(_ c: KokoState) {
        transport = PTPTransport(c.transport)
        cameraState = PTPCameraState(c.camera_state)
        objectCount = c.object_count >= 0 ? Int(c.object_count) : nil
        remoteVersion = c.remote_version == -1 ? nil : c.remote_version
        supportsRemote = c.supports_remote
        liveViewActive = c.liveview_active
    }
}

public struct PTPStorage: Sendable, Hashable, Identifiable {
    public var id: Int32
    public var name: String
    public var objectCount: Int
}

/// PTP object format codes Koko distinguishes.
public struct PTPObjectFormat: RawRepresentable, Sendable, Hashable, Codable {
    public var rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// A folder (PTP "association"). Some cameras list DCIM and its subfolders.
    public static let association = PTPObjectFormat(rawValue: 0x3001)
    public static let jpeg = PTPObjectFormat(rawValue: 0x3801)
    public static let heif = PTPObjectFormat(rawValue: 0xB802)
    public static let tiff = PTPObjectFormat(rawValue: 0x380D)
    public static let raf = PTPObjectFormat(rawValue: 0xB103)
    public static let mov = PTPObjectFormat(rawValue: 0x300D)
    public static let mp4 = PTPObjectFormat(rawValue: 0xB982)
    public static let avi = PTPObjectFormat(rawValue: 0x300A)
}

public struct PTPObjectInfo: Sendable, Hashable, Identifiable, Codable {
    public var handle: UInt32
    public var storageID: UInt32
    public var format: PTPObjectFormat
    public var size: Int64
    public var imageWidth: Int
    public var imageHeight: Int
    public var filename: String
    /// Camera-local wall time (the camera has no time zone).
    public var captureDate: DateComponents?
    /// EXIF-style orientation (1 = up, 6 = 90° CW, 8 = 90° CCW, 3 = 180°).
    public var orientation: Int

    public var id: UInt32 { handle }

    public var isFolder: Bool { format == .association }

    public var isVideo: Bool {
        [.mov, .mp4, .avi].contains(format) || ["MOV", "MP4", "AVI"].contains(fileExtension)
    }

    public var isRAW: Bool { format == .raf || fileExtension == "RAF" }

    public var fileExtension: String { (filename as NSString).pathExtension.uppercased() }

    public var baseName: String { (filename as NSString).deletingPathExtension }

    public init(handle: UInt32, storageID: UInt32, format: PTPObjectFormat, size: Int64, imageWidth: Int, imageHeight: Int,
                filename: String, captureDate: DateComponents?, orientation: Int) {
        self.handle = handle
        self.storageID = storageID
        self.format = format
        self.size = size
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.filename = filename
        self.captureDate = captureDate
        self.orientation = orientation
    }

    init(_ c: KokoObjectInfo) {
        var c = c
        handle = c.handle
        storageID = c.storage_id
        format = PTPObjectFormat(rawValue: c.format)
        size = Int64(c.size)
        imageWidth = Int(c.image_width)
        imageHeight = Int(c.image_height)
        filename = withUnsafeBytes(of: &c.filename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let date = withUnsafeBytes(of: &c.date_created) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        captureDate = Self.parsePTPDate(date)
        let keywords = withUnsafeBytes(of: &c.keywords) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        orientation = Self.parseOrientation(keywords)
    }

    /// PTP dates look like "20261219T102030" (optionally with ".s" or a zone suffix).
    static func parsePTPDate(_ s: String) -> DateComponents? {
        let digits = s.filter(\.isNumber)
        guard digits.count >= 14 else { return nil }
        let a = Array(digits)
        func n(_ r: Range<Int>) -> Int? { Int(String(a[r])) }
        return DateComponents(year: n(0..<4), month: n(4..<6), day: n(6..<8), hour: n(8..<10), minute: n(10..<12), second: n(12..<14))
    }

    /// Fuji puts "Orientation: N" into the keywords field.
    static func parseOrientation(_ keywords: String) -> Int {
        guard let range = keywords.range(of: "Orientation:") else { return 1 }
        let value = keywords[range.upperBound...].trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }
        return Int(value) ?? 1
    }
}

public struct PTPPropertyDescriptor: Sendable, Hashable {
    public enum Form: Sendable, Hashable {
        case none
        case range(min: Int32, max: Int32, step: Int32)
        case enumeration([UInt32])
    }

    public var code: UInt16
    public var dataType: UInt16
    public var writable: Bool
    public var current: UInt32
    public var defaultValue: UInt32
    public var form: Form

    init(_ c: KokoPropDesc) {
        var c = c
        code = c.code
        dataType = c.data_type
        writable = c.writable
        current = c.current
        defaultValue = c.default_value
        switch c.form {
        case 1: form = .range(min: c.range_min, max: c.range_max, step: c.range_step)
        case 2:
            let count = Int(c.value_count)
            form = .enumeration(withUnsafeBytes(of: &c.values) { Array($0.bindMemory(to: UInt32.self).prefix(count)) })
        default: form = .none
        }
    }
}

public enum PTPEvent: Sendable {
    /// A camera property changed (from the camera's event list).
    case propertyChanged(code: UInt16, value: UInt32)
    /// Multiple-transfer: the camera offers this object for download.
    case objectOffered(handle: UInt32)
    /// The session state (mode, object count, …) changed.
    case stateChanged(PTPSessionState)
    /// The connection died. No further events follow.
    case disconnected(PTPError)
}

/// A camera found by local-network discovery.
public struct PTPDiscovery: Sendable, Hashable {
    public var transport: PTPTransport
    public var host: String
    public var port: Int32
    public var cameraName: String
    public var cameraModel: String
}

/// A failed libpict / libfuji call.
public struct PTPError: Error, Sendable, CustomStringConvertible, Equatable {
    public let operation: String
    public let code: Int32
    /// PTP response code from the camera, when `code` is PTP_CHECK_CODE.
    public let responseCode: Int32

    public init(operation: String, code: Int32, responseCode: Int32 = 0) {
        self.operation = operation
        self.code = code
        self.responseCode = responseCode
    }

    public var name: String { String(cString: koko_ptp_error_name(code)) }

    public var isCancelled: Bool { code == -9 }
    /// The connection is gone (socket closed or I/O failure).
    public var isConnectionLost: Bool { code == -5 || code == -11 }

    public var description: String {
        responseCode != 0
            ? "\(operation) failed: \(name) (camera response 0x\(String(responseCode, radix: 16)))"
            : "\(operation) failed: \(name) (\(code))"
    }
}

public enum PTPLogLevel: Sendable {
    case verbose, info, error
}
