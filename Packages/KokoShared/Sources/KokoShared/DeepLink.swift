import Foundation

/// URLs the Live Activity (and anything else outside the app) opens.
/// `koko://home`, `koko://camera/<uuid>`, `koko://transfers`.
public enum DeepLink: Hashable, Sendable {
    case home
    case camera(UUID)
    case transfers

    public static let scheme = "koko"

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        switch self {
        case .home:
            components.host = "home"
        case .camera(let id):
            components.host = "camera"
            components.path = "/" + id.uuidString
        case .transfers:
            components.host = "transfers"
        }
        return components.url!
    }

    public init?(url: URL) {
        guard url.scheme == Self.scheme else { return nil }
        switch url.host() {
        case "home":
            self = .home
        case "camera":
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            self = .camera(id)
        case "transfers":
            self = .transfers
        default:
            return nil
        }
    }
}
