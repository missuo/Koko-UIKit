// koko_ptp.h — the only C interface Swift sees.
//
// Wraps the vendored libfuji core + libpict behind a small opaque API, so the
// Swift side never imports libfuji's macros or packed structs. Every function
// here is blocking and must be called from the single PTP executor thread
// (see PTPSession in the FujiPTP Swift target).

#ifndef KOKO_PTP_H
#define KOKO_PTP_H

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
} KokoTransport;

/// Callbacks into the host (Swift). All are invoked synchronously on the
/// thread that called into koko_ptp_*. Any pointer may be NULL.
typedef struct {
	void *context;
	void (*log)(void *context, KokoLogLevel level, const char *message);
	/// Return nonzero to abort the current long-running operation.
	int (*is_cancelled)(void *context);
	/// Called for every socket libpict creates, before connect(). Use it to
	/// pin the socket to the Wi-Fi interface (IP_BOUND_IF). Return 0 on success.
	int (*configure_socket)(void *context, int fd);
	void (*camera_name)(void *context, const char *name);
} KokoPTPCallbacks;

/// Result codes are libpict's PTP_* return codes (0 = OK, negative = error).
KokoPTP *koko_ptp_new(KokoPTPCallbacks callbacks, KokoTransport transport);
void koko_ptp_free(KokoPTP *session);

/// Open the command channel (TCP 55740 by default).
int koko_ptp_connect(KokoPTP *session, const char *ip_address, int port, int extra_timeout_seconds);
/// Run libfuji's session setup (init handshake, version negotiation, gallery mode).
int koko_ptp_setup(KokoPTP *session, const char *client_name);
/// Close the PTP session and the sockets. Safe to call more than once.
void koko_ptp_close(KokoPTP *session);

/// libfuji camera state (FUJI_FULL_ACCESS, FUJI_REMOTE_ACCESS, …) after setup.
int koko_ptp_camera_state(const KokoPTP *session);
/// Number of objects in the current gallery view after setup.
int koko_ptp_object_count(const KokoPTP *session);

/// Human-readable name for a libpict return code.
const char *koko_ptp_error_name(int code);

#ifdef __cplusplus
}
#endif

#endif
