#!/bin/bash
# Build vcam's TCP backend on macOS (upstream only builds on Linux).
# The USB (vhci/gadgetfs) and Wi-Fi access-point backends are stubbed out.
#
# Usage: Tools/vcam/build.sh        -> Tools/vcam/.build/vcam
# Needs: brew install libexif jpeg-turbo
set -euo pipefail

VCAM_REPO="https://github.com/petabyt/vcam"
VCAM_COMMIT="86ae795959d44ac88017e05b109d39c717583170"

HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD="$HERE/.build"
SRC="$BUILD/src"
OBJ="$BUILD/obj"
BREW="$(brew --prefix)"

if [ ! -d "$SRC/.git" ]; then
  git clone --quiet "$VCAM_REPO" "$SRC"
fi
git -C "$SRC" fetch --quiet origin "$VCAM_COMMIT" 2>/dev/null || true
git -C "$SRC" checkout --quiet "$VCAM_COMMIT"

rm -rf "$OBJ" && mkdir -p "$OBJ"
cd "$SRC"

# Test-only overrides: vcam hardcodes its discovery broadcast (192.168.1.255)
# and tether client (192.168.1.7). Let VCAM_BROADCAST / VCAM_TETHER_CLIENT
# point them at this machine.
git checkout --quiet -- src/fuji/ssdp.c src/fuji/server.c
sed -i '' 's|inet_pton(AF_INET, "192.168.1.255", &broadcast_addr.sin_addr)|inet_pton(AF_INET, getenv("VCAM_BROADCAST") ? getenv("VCAM_BROADCAST") : "192.168.1.255", \&broadcast_addr.sin_addr)|' src/fuji/ssdp.c
sed -i '' 's|fuji_tether_connect("192.168.1.7", 51560);|fuji_tether_connect(getenv("VCAM_TETHER_CLIENT") ? getenv("VCAM_TETHER_CLIENT") : "192.168.1.7", 51560);|' src/fuji/server.c
# Real cameras send an invite on the tether port; vcam connects silently.
python3 - <<'PY'
p = "src/fuji/ssdp.c"
s = open(p).read()
old = """	// TODO: Listen to datagrams from client - we don't actually need to though
	connect_to_invite_server(port, ip);
	return 0;"""
new = """	int fd = connect_to_invite_server(port, ip);
	if (fd < 0) return -1;
	char invite[256];
	snprintf(invite, sizeof(invite), "NOTIFY * HTTP/1.1\\r\\nCAMERANAME: X-H1\\r\\nDSCPORT: 55740\\r\\n\\r\\n");
	write(fd, invite, strlen(invite));
	char reply[128];
	read(fd, reply, sizeof(reply));
	close(fd);
	return 0;"""
assert old in s
open(p, "w").write(s.replace(old, new, 1))
PY
grep -q VCAM_BROADCAST src/fuji/ssdp.c && grep -q VCAM_TETHER_CLIENT src/fuji/server.c || { echo "vcam patch failed" >&2; exit 1; }

SOURCES=(
  src/liveview.c src/log.c src/vcamera.c src/pack.c src/packet.c src/ops.c src/ptpip.c
  src/data.c src/props.c src/socket.c
  src/fuji/fuji.c src/fuji/strict-properties.c src/fuji/server.c src/fuji/fs.c src/fuji/ssdp.c
  src/canon/canon.c src/canon/objects.c src/canon/props.c src/canon/ssdp.c
  src/nikon/nikon.c src/nikon/ops.c src/nikon/props.c
  src/sony/sony.c src/sony/ops.c src/sony/props.c
  src/canon/models/*.c src/nikon/models/*.c src/sony/models/*.c
  src/main.c
  "$HERE/shims/mac_stubs.c"
)

for f in "${SOURCES[@]}"; do
  out="$OBJ/$(echo "$f" | tr '/' '_').o"
  xcrun clang -c -std=gnu11 -w \
    -include sys/time.h -include "$HERE/shims/mac_compat.h" \
    -DPWD="\"$SRC\"" \
    -I"$HERE/shims" -I. -Isrc -Isrc/usb -Isrc/fuji -Isrc/canon -Isrc/nikon -Isrc/sony \
    -I"$BREW/include" -I"$BREW/opt/jpeg-turbo/include" \
    "$f" -o "$out"
done

xcrun clang -o "$BUILD/vcam" "$OBJ"/*.o \
  -L"$BREW/lib" -L"$BREW/opt/jpeg-turbo/lib" -lexif -ljpeg

# A small virtual SD card so the gallery isn't empty.
CARD="$SRC/bin/card/DCIM/100_FUJI"
mkdir -p "$CARD"
for n in 1 2 3; do cp -f "$SRC/bin/test.jpg" "$CARD/DSCF000$n.JPG"; done

echo "Built $BUILD/vcam"
