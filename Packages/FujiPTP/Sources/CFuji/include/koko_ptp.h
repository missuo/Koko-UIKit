// koko_ptp.h — the only C interface Swift sees.
//
// Wraps the vendored libfuji core + libpict behind a small opaque API, so the
// Swift side never imports libfuji's macros or packed structs.
//
// Threading: every function is blocking and must be called from the single
// PTP executor thread (PTPSession in the FujiPTP Swift target), except
// koko_ptp_interrupt, which may be called from any thread.
//
// Buffers: functions that hand out `const uint8_t **data` point into the
// session's shared I/O buffer. The pointer is valid until the next call on
// the same session; copy it out first.

#ifndef KOKO_PTP_H
#define KOKO_PTP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque session handle (owns one libpict PtpRuntime).
typedef struct KokoPTP KokoPTP;

typedef enum {
	KOKO_LOG_VERBOSE = 0,
	KOKO_LOG_INFO = 1,  // libfuji app_print: user-facing progress text
	KOKO_LOG_ERROR = 2,
} KokoLogLevel;

/// How the camera was reached. Mirrors libfuji's FUJI_FEATURE_* transports.
typedef enum {
	/// Camera menu "Wireless communication" (legacy, no BLE).
	KOKO_TRANSPORT_WIRELESS_COMM = 0,
	/// Camera AP brought up over BLE by the app (XApp-style handoff).
	KOKO_TRANSPORT_XAPP_WIRELESS_COMM = 1,
	/// Camera menu "PC AutoSave", found by local-network discovery.
	KOKO_TRANSPORT_AUTOSAVE = 2,
	/// Camera menu "Wireless tether shooting", found by local-network discovery.
	KOKO_TRANSPORT_WIRELESS_TETHER = 3,
} KokoTransport;

/// Camera state (PTP_DPC_FUJI_CameraState_DF00) values Koko cares about.
typedef enum {
	KOKO_CAMERA_WAIT_FOR_ACCESS = 0,
	KOKO_CAMERA_MULTIPLE_TRANSFER = 1,
	KOKO_CAMERA_FULL_ACCESS = 2,
	KOKO_CAMERA_PC_AUTO_SAVE = 3,
	KOKO_CAMERA_REMOTE_ACCESS = 6,
	KOKO_CAMERA_REMOTE_IMG_VIEW = 11,
	KOKO_CAMERA_REMOTE_IMG_VIEW_XAPP = 20,
} KokoCameraState;

/// Callbacks into the host (Swift). All are invoked synchronously on the
/// thread that called into koko_ptp_*. Any pointer may be NULL.
typedef struct {
	void *context;
	void (*log)(void *context, KokoLogLevel level, const char *message);
	/// Return nonzero to abort the current long-running operation.
	int (*is_cancelled)(void *context);
	/// Called for every socket libpict / discovery creates, before connect() or
	/// bind(). Use it to pin the socket to the Wi-Fi interface. Return 0 on success.
	int (*configure_socket)(void *context, int fd);
	void (*camera_name)(void *context, const char *name);
	/// A property changed (from the camera's event list, PTP_DPC_FUJI_EventsList_D212).
	void (*property_changed)(void *context, uint16_t code, uint32_t value);
	/// The camera offered an object for download (multiple-transfer push).
	void (*object_offered)(void *context, uint32_t handle);
} KokoPTPCallbacks;

// MARK: - Session

/// Result codes are libpict's PTP_* return codes (0 = OK, negative = error).
KokoPTP *koko_ptp_new(KokoPTPCallbacks callbacks, KokoTransport transport);
void koko_ptp_free(KokoPTP *session);

/// Open the command channel (TCP 55740 by default).
int koko_ptp_connect(KokoPTP *session, const char *ip_address, int port, int extra_timeout_seconds);
/// Run session setup: libfuji's fuji_setup, or the MTP-style setup for wireless tether.
int koko_ptp_setup(KokoPTP *session, const char *client_name);
/// Politely close the PTP session and the sockets. Safe to call more than once.
void koko_ptp_close(KokoPTP *session);
/// From any thread: make blocked socket reads return immediately. The session
/// is unusable afterwards; close and free it.
void koko_ptp_interrupt(KokoPTP *session);

/// Human-readable name for a libpict return code.
const char *koko_ptp_error_name(int code);
/// PTP response code of the last operation (e.g. 0x2019 DeviceBusy).
int koko_ptp_last_response_code(const KokoPTP *session);

// MARK: - State

typedef struct {
	KokoTransport transport;      // effective transport (setup may downgrade XApp → wireless comm)
	int camera_state;             // KokoCameraState or other DF00 value
	int object_count;             // objects in the current view, -1 if unknown
	int remote_version;           // DF24, -1 if the camera has no remote mode
	bool supports_remote;         // live view / remote capture available
	bool liveview_active;
	uint32_t iso, fnumber, shutter_speed, film_simulation;
} KokoState;

void koko_ptp_state(const KokoPTP *session, KokoState *out);

/// Poll the camera's event list once (fuji_get_events). Property changes are
/// reported through `property_changed`, pushed objects through `object_offered`.
int koko_ptp_poll_events(KokoPTP *session);

// MARK: - Storage

typedef struct {
	int id;
	char name[64];
	int object_count;
} KokoCard;

/// Number of card slots (1 or 2). Fills up to `max` entries.
int koko_ptp_cards(const KokoPTP *session, KokoCard *out, int max);
int koko_ptp_current_card(const KokoPTP *session);
int koko_ptp_switch_card(KokoPTP *session, int card_id);
/// Object handle for a 0-based index in the current card's view, -1 if out of range.
int koko_ptp_handle_at(KokoPTP *session, int index);

// MARK: - Objects

typedef struct {
	uint32_t handle;
	uint32_t storage_id;
	uint16_t format;              // PTP object format (0x3801 JPEG, 0xb103 RAF, 0x300d MOV, …)
	uint32_t size;
	uint32_t image_width, image_height;
	char filename[64];
	char date_created[32];        // "YYYYMMDDThhmmss"
	char keywords[64];            // e.g. "Orientation: 8"
} KokoObjectInfo;

int koko_ptp_object_info(KokoPTP *session, uint32_t handle, KokoObjectInfo *out);

/// JPEG thumbnail. `*length` is 0 if the camera has none.
int koko_ptp_thumbnail(KokoPTP *session, uint32_t handle, const uint8_t **data, unsigned int *length);
/// Like koko_ptp_thumbnail, for when GetObjectInfo for this handle was the
/// previous request: newer cameras need it right before GetThumb, and
/// fuji_get_thumb would send it again.
int koko_ptp_thumbnail_after_info(KokoPTP *session, uint32_t handle, const uint8_t **data, unsigned int *length);

/// Read `length` bytes of the original file from `offset` (for EXIF headers).
/// `*data` stays valid until the next call on this session.
int koko_ptp_read_range(KokoPTP *session, uint32_t handle, unsigned int offset, unsigned int length,
	const uint8_t **data, unsigned int *read);

/// Receives consecutive chunks. Return nonzero to cancel.
typedef int (*KokoChunkHandler)(void *context, const uint8_t *data, unsigned int length, unsigned int offset, unsigned int total);

/// Download an object. `info` (may be NULL) is filled before the first chunk.
/// `smartphone_size` asks the camera for a resized JPEG (Bluetooth-handoff mode only).
int koko_ptp_download(KokoPTP *session, uint32_t handle, bool smartphone_size, KokoObjectInfo *info,
	KokoChunkHandler handler, void *context);

int koko_ptp_delete_object(KokoPTP *session, uint32_t handle);

/// Standard PTP object handles of all storages (tether / MTP-style sessions).
/// Returns the number of handles, writes up to `max`. Negative on error.
int koko_ptp_list_handles(KokoPTP *session, uint32_t *out, int max);

// MARK: - Remote (live view, capture, properties)

int koko_ptp_start_liveview(KokoPTP *session);
int koko_ptp_stop_liveview(KokoPTP *session);
/// Switch the camera to remote image view (CameraState/ClientState), as X App
/// does when browsing. Without it an X-S20 opened over Bluetooth drops the
/// session about 30 s into browsing. No-op if already there or in live view.
int koko_ptp_enter_gallery(KokoPTP *session);
/// Next JPEG frame from the live view socket. `*length` is 0 if none was ready.
int koko_ptp_read_liveview_frame(KokoPTP *session, const uint8_t **data, unsigned int *length);
int koko_ptp_capture(KokoPTP *session);

#define KOKO_PROP_MAX_VALUES 128

typedef struct {
	uint16_t code;
	uint16_t data_type;           // PTP type code (0x0004 UINT16, 0x0006 UINT32, …)
	bool writable;
	uint32_t current;
	uint32_t default_value;
	/// 0 none, 1 range, 2 enumeration
	uint8_t form;
	int32_t range_min, range_max, range_step;
	unsigned int value_count;
	uint32_t values[KOKO_PROP_MAX_VALUES];
} KokoPropDesc;

int koko_ptp_prop_desc(KokoPTP *session, uint16_t code, KokoPropDesc *out);
int koko_ptp_get_prop(KokoPTP *session, uint16_t code, uint32_t *value);
/// Writes `value` using the property's data type (looked up with GetDevicePropDesc
/// unless `data_type` is nonzero).
int koko_ptp_set_prop(KokoPTP *session, uint16_t code, uint16_t data_type, uint32_t value);

// MARK: - Local-network discovery (PC AutoSave / wireless tether)

typedef enum {
	KOKO_DISCOVER_REGISTERED = 1,  // camera saved us as its AutoSave PC; it reconnects next time
	KOKO_DISCOVER_CONNECT = 2,     // camera is ready for a PTP/IP session
	KOKO_DISCOVER_CANCELLED = 3,
} KokoDiscoverResult;

typedef struct {
	KokoTransport transport;
	char camera_ip[64];
	char camera_name[64];
	char camera_model[64];
	int camera_port;
} KokoDiscovery;

/// Blocks until a camera shows up or `is_cancelled` returns nonzero (checked
/// about once a second). Returns a KokoDiscoverResult, or a negative error.
int koko_ptp_discover(KokoPTP *session, const char *client_name, KokoDiscovery *out);

#ifdef __cplusplus
}
#endif

#endif
