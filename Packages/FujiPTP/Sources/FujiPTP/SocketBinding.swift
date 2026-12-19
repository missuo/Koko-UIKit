import Darwin

/// Pins libpict's sockets to one network interface.
///
/// A camera access point has no internet, so iOS may route traffic for it over
/// cellular unless the socket is bound to the Wi-Fi interface explicitly.
public enum SocketBinding {
    /// A `configureSocket` closure that binds every socket to `interfaceIndex`
    /// (from `if_nametoindex`, e.g. for "en0").
    public static func interface(index interfaceIndex: UInt32) -> @Sendable (Int32) -> Int32 {
        { fd in
            var index = interfaceIndex
            let rc = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
            return rc == 0 ? 0 : -1
        }
    }

    /// Interface index for a BSD interface name, or nil if it doesn't exist.
    public static func index(ofInterfaceNamed name: String) -> UInt32? {
        let index = if_nametoindex(name)
        return index == 0 ? nil : index
    }
}
