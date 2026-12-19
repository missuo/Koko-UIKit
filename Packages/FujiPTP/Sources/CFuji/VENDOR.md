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

None yet. Every change to a vendored file must be listed here with its reason.

Known upstream issues to patch (see DESIGN.md §6.4):
- `fuji.c` `fuji_get_events`: the wireless-tether loop indexes `a->data[i]`; it should be `a->data[y]`.
- `fuji.c` `fuji_reset_ptp`: `if (r->priv == NULL) free(r->priv);` should be `!= NULL` (leaks the previous priv).
- `fuji.c` `fuji_ptp_set_liveview_setting`: not implemented (returns -1).
