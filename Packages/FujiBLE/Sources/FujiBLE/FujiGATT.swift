import CoreBluetooth

/// GATT services and characteristics of Fujifilm cameras.
///
/// Sources: furble (`Fujifilm.h`, `FujifilmSecure.h`, `FujifilmBasic.h`, MIT) for
/// pairing, geotag and shutter; libfuji (`bluetooth.c`, MIT) for time sync,
/// device info and the Wi-Fi handoff.
public enum FujiGATT {
    /// Bluetooth SIG company identifier in every Fujifilm advertisement (Microchip).
    public static let companyID: UInt16 = 0x04D8

    // MARK: Pairing

    public enum Pair {
        /// Basic firmware: write the 4-byte advertisement token here.
        public static var service: CBUUID { CBUUID(string: "91F1DE68-DFF6-466E-8B65-FF13B0F16FB8") }
        public static var token: CBUUID { CBUUID(string: "ABA356EB-9633-4E60-B73F-F52516DBD671") }
        /// Both variants: the client's display name, shown on the camera.
        public static var identity: CBUUID { CBUUID(string: "85B9163E-62D1-49FF-A6F5-054B4630D4A1") }
    }

    public enum SecurePair {
        public static var service: CBUUID { CBUUID(string: "123D8F06-62A1-4935-9322-833C531EE225") }
        /// Reading it triggers OS-level bonding; reply with an ack derived from it.
        public static var status: CBUUID { CBUUID(string: "F557D96B-8284-4667-8793-B971C1DECA2A") }
    }

    // MARK: Advertised services

    public enum Advertised {
        /// Secure firmware (circa 2025-07 and later).
        public static var secure: CBUUID { CBUUID(string: "A9D2B304-E8D6-4902-8336-352B772D7597") }
        /// Basic firmware: camera-remote service.
        public static var basicRemote: CBUUID { CBUUID(string: "AF854C2E-B214-458E-97E2-912C4ECF2CB8") }
        /// Basic firmware: XApp service.
        public static var basicXApp: CBUUID { CBUUID(string: "117C4142-EDD4-4C77-8696-DD18EEBB770A") }
    }

    // MARK: Camera configuration / status

    public enum Config {
        public static var service: CBUUID { CBUUID(string: "4C0020FE-F3B6-40DE-ACC9-77D129067B14") }
        /// Indicates `{01 00}` when the Wi-Fi access point is up.
        public static var indication1: CBUUID { CBUUID(string: "A68E3F66-0FCC-4395-8D4C-AA980B5877FA") }
        public static var indication2: CBUUID { CBUUID(string: "BD17BA04-B76B-4892-A545-B73BA1F74DAE") }
        public static var indication3: CBUUID { CBUUID(string: "049EC406-EF75-4205-A390-08FE209C51F0") }
        /// Notifies `{02 00}` when the camera finished configuring; answer with the time.
        public static var notification1: CBUUID { CBUUID(string: "F9150137-5D40-4801-A8DC-F7FC5B01DA50") }
        public static var notification6: CBUUID { CBUUID(string: "E6692C5C-B7CD-44F4-95FC-EDA07CE32560") }
        /// Notifies `{01 00}` when the camera wants a location.
        public static var geotagRequest: CBUUID { CBUUID(string: "AD06C7B7-F41A-46F4-A29A-712055319122") }
    }

    // MARK: Features

    public enum Geotag {
        public static var service: CBUUID { CBUUID(string: "3B46EC2B-48BA-41FD-B1B8-ED860B60D22B") }
        public static var location: CBUUID { CBUUID(string: "0F36EC14-29E5-411A-A1B6-64EE8383F090") }
    }

    public enum Time {
        public static var service: CBUUID { CBUUID(string: "E872B11F-D526-4AE1-9BB4-89A99D48FA59") }
        public static var dateTime: CBUUID { CBUUID(string: "B9BFD37F-CCAD-4D36-A1EE-018E792B3EDF") }
    }

    public enum Shutter {
        public static var service: CBUUID { CBUUID(string: "6514EB81-4E8F-458D-AA2A-E691336CDFAC") }
        public static var command: CBUUID { CBUUID(string: "7FCF49C6-4FF0-4777-A03D-1A79166AF7A8") }
        /// Write `{04 00}` to ask the camera to bring up its Wi-Fi access point.
        public static var wifiTrigger: CBUUID { CBUUID(string: "600655E6-3637-42F1-8FB2-44EFC5C63B13") }
    }

    /// Secure-firmware service holding Wi-Fi credentials and further notifications.
    public enum NotX {
        public static var service: CBUUID { CBUUID(string: "4E941240-D01D-46B9-A5EA-67636806830B") }
        public static var wifiSSID: CBUUID { CBUUID(string: "BF6DC9CF-3606-4EC9-A4C8-D77576E93EA4") }
        public static var wifiPassword: CBUUID { CBUUID(string: "E809256A-915C-4967-92E8-53B7D4CAD213") }
        public static var geotagSyncInterval: CBUUID { CBUUID(string: "C95D91AE-B247-4D6D-8661-7DD5D6A0F85B") }
        /// Reports the access-point state after a Wi-Fi trigger.
        public static var notification9: CBUUID { CBUUID(string: "82A9F452-C5CE-4EF5-8203-3FC9A47F8171") }
        public static var notification5: CBUUID { CBUUID(string: "75823784-FBB7-4B71-ABAE-CD9A34072E3C") }
        public static var notification7: CBUUID { CBUUID(string: "AAB609C4-94DD-4D89-BC60-665D5090B828") }
        public static var notification8: CBUUID { CBUUID(string: "2A125640-706D-4DD1-B420-C0F4AB93C361") }
        public static var notification10: CBUUID { CBUUID(string: "DEEF7187-3F43-4364-9E22-11A8C8A15951") }
    }

    /// Secure firmware: unknown service whose only characteristic notifies.
    public enum Not3 {
        public static var service: CBUUID { CBUUID(string: "804DAA8E-FFEB-4AB3-8E75-6EDD7303208D") }
        public static var notification3: CBUUID { CBUUID(string: "7170FD5A-56D9-4C19-B043-7A7047D8E1A0") }
    }

    public enum Lens {
        public static var service: CBUUID { CBUUID(string: "15CA59FE-620C-464D-A987-223FAB660CDE") }
        public static var name: CBUUID { CBUUID(string: "68887A7A-10A7-4A4A-AADD-6F9DB1ABAA0E") }
        public static var firmwareVersion: CBUUID { CBUUID(string: "621A98D8-6314-4C3E-A683-EEA1D6166606") }
    }

    public enum Standard {
        public static var genericAccess: CBUUID { CBUUID(string: "1800") }
        public static var deviceName: CBUUID { CBUUID(string: "2A00") }
        public static var deviceInformation: CBUUID { CBUUID(string: "180A") }
        public static var firmwareRevision: CBUUID { CBUUID(string: "2A26") }
    }

    /// Two-byte payloads seen on notifications and written as commands.
    public enum Signal {
        public static let geotagRequested: [UInt8] = [0x01, 0x00]
        public static let configured: [UInt8] = [0x02, 0x00]
        public static let accessPointReady: [UInt8] = [0x01, 0x00]
        public static let wifiTrigger: [UInt8] = [0x04, 0x00]
    }
}
