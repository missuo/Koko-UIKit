# Koko

An iOS companion app for Fujifilm cameras (Swift + UIKit). It does geotagging over BLE, remote shutter, photo transfer over Wi-Fi, and remote shooting. Design and milestones are in [DESIGN.md](DESIGN.md).

## Build

```sh
brew install xcodegen
xcodegen generate
open Koko.xcodeproj
```

## Test

```sh
(cd Packages/FujiBLE && swift test)
(cd Packages/KokoShared && swift test)
(cd Packages/KokoCore && swift test)

# PTP/IP integration tests against an emulated X-T5 (petabyt/vcam)
brew install libexif jpeg-turbo
IP=$(Tools/vcam/run.sh start)
(cd Packages/FujiPTP && VCAM_IP=$IP swift test)
Tools/vcam/run.sh stop
```

To try the app against vcam, launch it in the Simulator with `-KokoProbeHost <vcam IP>`, or use Home → PTP/IP connection test.

Third-party notices: [NOTICE](NOTICE).
