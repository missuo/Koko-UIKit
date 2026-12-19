# Vendored C sources

Copied as-is from upstream; Koko's own C lives only in `koko_host.c` and `include/koko_ptp.h`.

| Library | Upstream | Commit | License |
|---|---|---|---|
| libfuji | https://github.com/petabyt/libfuji | `59034fb7aa26a7a62f9c20e2f5f9442454753c1f` | MIT (`vendor/libfuji/LICENSE`) |
| libpict | https://github.com/petabyt/camlib (libpict) | `753a1c6f5b49fb7c006215b26c8c915da965c782` | Apache-2.0 (`vendor/libpict/LICENSE`) |

## Files

- **libfuji** (`lib/`): `fuji.c` `data.c` `discovery.c` `exif.c` plus headers `fuji.h` `fujiptp.h` `app.h` `exif.h`.
  Left out: `bluetooth.c` and `module.c` (libpak glue; Koko does BLE in Swift), `fuji_usb.c` (USB is out of scope), `cli.c` and `jank.c`.
- **libpict** (`src/`): `operations.c` `packet.c` `data.c` `lib.c` `transport.c` `ip.c` `liveview.c` `conv.c`
  `generic.c` `enums.c` `enum_dump.c` `canon.c` `ml.c` `no_usb.c` plus all headers.
  `canon.c` and `ml.c` are only there because `liveview.c` and `generic.c` reference their symbols.
  Left out: `libusb.c` `libwpd.c` `wpd.cpp` `log.c` (koko_host.c provides the log hooks) `bind.c` `stuff.c` `nikon.c` `cli.c` `dec.c` `error.c` `no_ip.c`.

## Local patches

Every change to a vendored file is listed here; `patches/` holds the diffs
against upstream (regenerate with `diff -u` after editing a vendored file).

| File | Change | Why |
|---|---|---|
| `libfuji/fuji.c` | `fuji_get_events`: tether loop uses `a->data[y]` instead of `a->data[i]` | upstream reads the wrong slot |
| `libfuji/fuji.c` | `fuji_reset_ptp`: `!= NULL` before `free(r->priv)` | upstream leaked the old priv |
| `libfuji/fuji.c` | `fuji_setup`: wait-for-OK loop returns `PTP_CANCELLED` when `app_check_thread_cancel` says so | the "press OK on the camera" wait could not be aborted |
| `libfuji/fuji.c` | `fuji_get_events`: calls `app_on_event(r, code, value)` for each change | Swift gets property-change events |
| `libfuji/app.h` | declares `app_on_event` | for the above |
| `libfuji/discovery.c` | `koko_broadcast_address()` from `getifaddrs` replaces the hardcoded `192.168.1.255` | discovery only worked on 192.168.1.x networks |
| `libfuji/discovery.c` | tether invite: peer address / port 55740 by default, 5 s receive timeout, fd closed on every path | a silent peer blocked discovery forever; invites without `DSC:` had no camera IP |
| `libpict/ip.c` | adds `ptpip_get_fds()` | `koko_ptp_interrupt` shuts the sockets down from another thread |

Upstream issues handled in `koko_host.c` instead of patching:
- Wireless tether setup: libfuji overwrote the transport; `koko_tether_setup` does the handshake itself.
- `ptp_parse_prop_desc` aborts on unusual forms; Koko parses descriptors itself (incl. the Fuji bulk list, 0x902B).
- `fuji_ptp_set_liveview_setting` is unimplemented upstream; Koko does not use it.
