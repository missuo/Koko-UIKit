// koko_host.c — host layer for the vendored libfuji core + libpict.
//
// Replaces libfuji's libpak glue (module.c): implements the app.h hooks and
// libpict's logging hooks, and forwards everything to Swift through the
// KokoPTPCallbacks table stored in PtpRuntime.userdata.

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libpict.h>
#include "fuji.h"
#include "fujiptp.h"
#include "app.h"
#include "koko_ptp.h"

void fuji_ptp_close(struct PtpRuntime *r); // fuji.c (not declared in fuji.h)

struct KokoPTP {
	struct PtpRuntime *runtime;
	KokoPTPCallbacks callbacks;
	int connected;
};

// MARK: - Helpers

static KokoPTP *session_of(struct PtpRuntime *r) {
	return r != NULL ? (KokoPTP *)r->userdata : NULL;
}

static void emit_log(struct PtpRuntime *r, KokoLogLevel level, const char *fmt, va_list args) {
	char buffer[1024];
	vsnprintf(buffer, sizeof(buffer), fmt, args);
	// libpict/libfuji messages often carry their own trailing newline.
	size_t len = strlen(buffer);
	while (len > 0 && (buffer[len - 1] == '\n' || buffer[len - 1] == '\r')) buffer[--len] = '\0';

	KokoPTP *s = session_of(r);
	if (s != NULL && s->callbacks.log != NULL) {
		s->callbacks.log(s->callbacks.context, level, buffer);
	} else {
		fprintf(stderr, "[CFuji] %s\n", buffer);
	}
}

static int configure_socket(struct PtpRuntime *r, int fd) {
	KokoPTP *s = session_of(r);
	if (s == NULL || s->callbacks.configure_socket == NULL) return 0;
	return s->callbacks.configure_socket(s->callbacks.context, fd);
}

// MARK: - libpict logging hooks (PTP_DEFAULT_LOGGING is off)

void ptp_verbose_log(struct PtpRuntime *r, const char *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	emit_log(r, KOKO_LOG_VERBOSE, fmt, args);
	va_end(args);
}

void ptp_error_log(struct PtpRuntime *r, const char *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	emit_log(r, KOKO_LOG_ERROR, fmt, args);
	va_end(args);
}

void ptp_panic(const char *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	emit_log(NULL, KOKO_LOG_ERROR, fmt, args);
	va_end(args);
	abort();
}

// MARK: - libfuji app.h hooks

void plat_dbg(char *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	emit_log(NULL, KOKO_LOG_VERBOSE, fmt, args);
	va_end(args);
}

void app_print(struct PtpRuntime *r, char *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	emit_log(r, KOKO_LOG_INFO, fmt, args);
	va_end(args);
}

void app_send_cam_name(struct PtpRuntime *r, const char *name) {
	KokoPTP *s = session_of(r);
	if (s != NULL && s->callbacks.camera_name != NULL) s->callbacks.camera_name(s->callbacks.context, name);
}

int app_check_thread_cancel(struct PtpRuntime *r) {
	KokoPTP *s = session_of(r);
	if (s == NULL || s->callbacks.is_cancelled == NULL) return 0;
	return s->callbacks.is_cancelled(s->callbacks.context);
}

int fuji_discovery_check_cancel(struct PtpRuntime *r) {
	return app_check_thread_cancel(r);
}

// The remaining hooks drive libfuji's own download queue / UI updates, which
// Koko replaces with its Swift TransferManager. They become real in M2.
void app_update_storage_info(struct PtpRuntime *r) { (void)r; }
void app_report_download_speed(struct PtpRuntime *r, long time, size_t size) { (void)r; (void)time; (void)size; }
int plat_update_object_info(struct PtpRuntime *r, int handle, const struct PtpObjectInfo *oi) { (void)r; (void)handle; (void)oi; return 0; }
int app_ptp_download_file(struct PtpRuntime *r, struct PtpObjectInfo *oi, int object_id, unsigned int max_chunk_size, int index) {
	(void)r; (void)oi; (void)object_id; (void)max_chunk_size; (void)index;
	return 0;
}
int app_queue_file_for_download(struct PtpRuntime *r, int object_id) { (void)r; (void)object_id; return 0; }

// MARK: - Public API

KokoPTP *koko_ptp_new(KokoPTPCallbacks callbacks, KokoTransport transport) {
	KokoPTP *s = calloc(1, sizeof(KokoPTP));
	if (s == NULL) return NULL;
	s->callbacks = callbacks;

	struct PtpRuntime *r = fuji_ptp_new(PTP_IP_USB);
	if (r == NULL) { free(s); return NULL; }
	r->userdata = s;
	r->set_extra_socket_settings = configure_socket;
	switch (transport) {
		case KOKO_TRANSPORT_XAPP_WIRELESS_COMM: r->priv->transport = FUJI_FEATURE_XAPP_WIRELESS_COMM; break;
		case KOKO_TRANSPORT_WIRELESS_COMM:
		default: r->priv->transport = FUJI_FEATURE_WIRELESS_COMM; break;
	}
	s->runtime = r;
	return s;
}

void koko_ptp_free(KokoPTP *s) {
	if (s == NULL) return;
	koko_ptp_close(s);
	if (s->runtime != NULL) {
		fuji_ptp_close(s->runtime);
		s->runtime = NULL;
	}
	free(s);
}

int koko_ptp_connect(KokoPTP *s, const char *ip_address, int port, int extra_timeout_seconds) {
	if (s == NULL || s->runtime == NULL || ip_address == NULL) return PTP_RUNTIME_ERR;
	struct PtpRuntime *r = s->runtime;
	strlcpy(r->priv->ip_address, ip_address, sizeof(r->priv->ip_address));
	int rc = ptpip_connect(r, ip_address, port > 0 ? port : FUJI_CMD_IP_PORT, extra_timeout_seconds);
	if (rc == 0) s->connected = 1;
	return rc;
}

int koko_ptp_setup(KokoPTP *s, const char *client_name) {
	if (s == NULL || s->runtime == NULL || !s->connected) return PTP_RUNTIME_ERR;
	return fuji_setup(s->runtime, client_name != NULL ? client_name : "Koko");
}

void koko_ptp_close(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL || !s->connected) return;
	// Best effort: the camera may already be gone.
	ptp_close_session(s->runtime);
	ptpip_device_close(s->runtime);
	s->connected = 0;
}

int koko_ptp_camera_state(const KokoPTP *s) {
	return (s != NULL && s->runtime != NULL) ? s->runtime->priv->camera_state : -1;
}

int koko_ptp_object_count(const KokoPTP *s) {
	return (s != NULL && s->runtime != NULL) ? s->runtime->priv->num_objects : 0;
}

const char *koko_ptp_error_name(int code) {
	switch (code) {
		case PTP_OK: return "PTP_OK";
		case PTP_NO_DEVICE: return "PTP_NO_DEVICE";
		case PTP_NO_PERM: return "PTP_NO_PERM";
		case PTP_OPEN_FAIL: return "PTP_OPEN_FAIL";
		case PTP_OUT_OF_MEM: return "PTP_OUT_OF_MEM";
		case PTP_IO_ERR: return "PTP_IO_ERR";
		case PTP_RUNTIME_ERR: return "PTP_RUNTIME_ERR";
		case PTP_UNSUPPORTED: return "PTP_UNSUPPORTED";
		case PTP_CHECK_CODE: return "PTP_CHECK_CODE";
		case PTP_CANCELLED: return "PTP_CANCELLED";
		case PTP_COMMAND_IGNORED: return "PTP_COMMAND_IGNORED";
		case PTP_CLOSED: return "PTP_CLOSED";
		default: return "PTP_UNKNOWN";
	}
}
