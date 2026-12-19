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

# PTP/IP integration tests against vcam (petabyt/vcam). The suite starts and stops
# vcam itself (X-T5 and X-H1 models, AutoSave and tether discovery included).
brew install libexif jpeg-turbo
Tools/vcam/build.sh
(cd Packages/FujiPTP && swift test)      # KOKO_TEST_VERBOSE=1 prints libfuji logs
```

### Running the app against vcam in the Simulator

```sh
IP=$(Tools/vcam/run.sh start fuji_x_h1)   # extra vcam flags may follow the model
xcrun simctl launch booted sb.moe.koko -KokoCameraHost "$IP" -KokoDebugScreen gallery
```

- `-KokoCameraHost <ip>`: the camera address for Wi-Fi sessions (default 192.168.0.1). It can also be set in Settings → Developer.
- `-KokoDebugScreen gallery|remote|transfers|download|receive|autosave|settings` (Debug builds only): adds a Wi-Fi-only camera named "vcam" if no camera exists yet, then opens that screen. `download` queues every photo on the card.
- `-KokoDeveloperMode YES` shows the Developer section on a device.

The Simulator has no Bluetooth or Wi-Fi joining, so it skips those steps and connects straight to the host.

Third-party notices: [NOTICE](NOTICE).
