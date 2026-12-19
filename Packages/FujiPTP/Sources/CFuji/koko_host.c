// koko_host.c — host layer for the vendored libfuji core + libpict.
//
// Replaces libfuji's libpak glue (module.c): implements the app.h hooks and
// libpict's logging hooks, and forwards everything to Swift through the
// KokoPTPCallbacks table stored in PtpRuntime.userdata. Also implements the
// pieces libfuji lacks or gets wrong for Koko (see VENDOR.md).

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>

#include <libpict.h>
#include "fuji.h"
#include "fujiptp.h"
#include "app.h"
#include "koko_ptp.h"

void fuji_ptp_close(struct PtpRuntime *r);              // fuji.c (not declared in fuji.h)
int ptpip_get_fds(struct PtpRuntime *r, int fds[3]);    // ip.c (koko patch)
int fuji_capture(struct PtpRuntime *r);                 // fuji.c (not declared in fuji.h)

struct KokoPTP {
	struct PtpRuntime *runtime;
	KokoPTPCallbacks callbacks;
	int connected;
	int liveview_active;
	int gallery_active;   // camera switched to remote image view (DF00/DF01)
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
	if (len == 0) return;

	KokoPTP *s = session_of(r);
	if (s != NULL && s->callbacks.log != NULL) {
		s->callbacks.log(s->callbacks.context, level, buffer);
	} else {
		fprintf(stderr, "[CFuji] %s\n", buffer);
	}
}

static int configure_socket(struct PtpRuntime *r, int fd) {
	// A write to a socket the camera closed must fail with EPIPE, not kill the app.
	int yes = 1;
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
	KokoPTP *s = session_of(r);
	if (s == NULL || s->callbacks.configure_socket == NULL) return 0;
	return s->callbacks.configure_socket(s->callbacks.context, fd);
}

static KokoTransport koko_transport_of(enum FujiTransport t) {
	switch (t) {
		case FUJI_FEATURE_XAPP_WIRELESS_COMM: return KOKO_TRANSPORT_XAPP_WIRELESS_COMM;
		case FUJI_FEATURE_AUTOSAVE: return KOKO_TRANSPORT_AUTOSAVE;
		case FUJI_FEATURE_WIRELESS_TETHER: return KOKO_TRANSPORT_WIRELESS_TETHER;
		default: return KOKO_TRANSPORT_WIRELESS_COMM;
	}
}

static enum FujiTransport fuji_transport_of(KokoTransport t) {
	switch (t) {
		case KOKO_TRANSPORT_XAPP_WIRELESS_COMM: return FUJI_FEATURE_XAPP_WIRELESS_COMM;
		case KOKO_TRANSPORT_AUTOSAVE: return FUJI_FEATURE_AUTOSAVE;
		case KOKO_TRANSPORT_WIRELESS_TETHER: return FUJI_FEATURE_WIRELESS_TETHER;
		case KOKO_TRANSPORT_WIRELESS_COMM:
		default: return FUJI_FEATURE_WIRELESS_COMM;
	}
}

static void copy_object_info(uint32_t handle, const struct PtpObjectInfo *oi, KokoObjectInfo *out) {
	memset(out, 0, sizeof(*out));
	out->handle = handle;
	out->storage_id = oi->storage_id;
	out->format = oi->obj_format;
	out->size = oi->compressed_size;
	out->image_width = oi->img_width;
	out->image_height = oi->img_height;
	strlcpy(out->filename, oi->filename, sizeof(out->filename));
	strlcpy(out->date_created, oi->date_created, sizeof(out->date_created));
	strlcpy(out->keywords, oi->keywords, sizeof(out->keywords));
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

void app_on_event(struct PtpRuntime *r, uint16_t code, uint32_t value) {
	KokoPTP *s = session_of(r);
	if (s != NULL && s->callbacks.property_changed != NULL) s->callbacks.property_changed(s->callbacks.context, code, value);
}

int app_queue_file_for_download(struct PtpRuntime *r, int object_id) {
	// libfuji calls this when the camera pushes images (multiple transfer). The
	// real queue lives in Swift (TransferManager).
	KokoPTP *s = session_of(r);
	if (s != NULL && s->callbacks.object_offered != NULL) s->callbacks.object_offered(s->callbacks.context, (uint32_t)object_id);
	return 0;
}

// Swift reads storage and object info on demand, so these stay no-ops.
void app_update_storage_info(struct PtpRuntime *r) { (void)r; }
void app_report_download_speed(struct PtpRuntime *r, long time, size_t size) { (void)r; (void)time; (void)size; }
int plat_update_object_info(struct PtpRuntime *r, int handle, const struct PtpObjectInfo *oi) { (void)r; (void)handle; (void)oi; return 0; }
int app_ptp_download_file(struct PtpRuntime *r, struct PtpObjectInfo *oi, int object_id, unsigned int max_chunk_size, int index) {
	(void)r; (void)oi; (void)object_id; (void)max_chunk_size; (void)index;
	return 0;
}

// MARK: - Session

KokoPTP *koko_ptp_new(KokoPTPCallbacks callbacks, KokoTransport transport) {
	KokoPTP *s = calloc(1, sizeof(KokoPTP));
	if (s == NULL) return NULL;
	s->callbacks = callbacks;

	struct PtpRuntime *r = fuji_ptp_new(PTP_IP_USB);
	if (r == NULL) { free(s); return NULL; }
	r->userdata = s;
	r->set_extra_socket_settings = configure_socket;
	r->priv->transport = fuji_transport_of(transport);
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

// Wireless tether is MTP-style: init handshake + OpenSession, no Fuji modes.
// libfuji's fujitether_setup reuses the USB setup, which overwrites the
// transport, so Koko does it here.
static int koko_tether_setup(KokoPTP *s, const char *client_name) {
	struct PtpRuntime *r = s->runtime;
	struct PtpFujiInitResp resp;
	int rc = PTP_RUNTIME_ERR;
	for (int attempt = 0; attempt < 4; attempt++) {
		if (app_check_thread_cancel(r)) return PTP_CANCELLED;
		rc = ptpip_fuji_connect_handshake(r, client_name, &resp);
		if (rc != PTP_RUNTIME_ERR) break;
	}
	if (rc) return rc;
	app_send_cam_name(r, resp.cam_name);
	usleep(50000);

	rc = ptp_open_session(r);
	if (rc == PTP_CHECK_CODE && ptp_get_return_code(r) == PTP_RC_SessionAlreadyOpened) rc = 0;
	return rc;
}

int koko_ptp_setup(KokoPTP *s, const char *client_name) {
	if (s == NULL || s->runtime == NULL || !s->connected) return PTP_RUNTIME_ERR;
	const char *name = client_name != NULL ? client_name : "Koko";
	if (s->runtime->priv->transport == FUJI_FEATURE_WIRELESS_TETHER) {
		return koko_tether_setup(s, name);
	}
	return fuji_setup(s->runtime, name);
}

void koko_ptp_close(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL || !s->connected) return;
	s->connected = 0;
	s->liveview_active = 0;
	// Closes the session, sends Fuji's goodbye packet and closes the sockets.
	ptp_report_error(s->runtime, "closed by Koko", 0);
}

void koko_ptp_interrupt(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return;
	int fds[3];
	ptpip_get_fds(s->runtime, fds);
	for (int i = 0; i < 3; i++) {
		if (fds[i] > 0) shutdown(fds[i], SHUT_RDWR);
	}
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

int koko_ptp_last_response_code(const KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return 0;
	return ptp_get_return_code(s->runtime);
}

// MARK: - State

void koko_ptp_state(const KokoPTP *s, KokoState *out) {
	memset(out, 0, sizeof(*out));
	out->object_count = -1;
	out->remote_version = -1;
	if (s == NULL || s->runtime == NULL) return;
	fujipriv_t *f = s->runtime->priv;
	out->transport = koko_transport_of(f->transport);
	out->camera_state = f->camera_state;
	out->object_count = f->num_objects;
	out->remote_version = f->remote_version;
	out->supports_remote = f->remote_version != -1 && f->remote_version != 0
		&& f->transport != FUJI_FEATURE_AUTOSAVE && f->transport != FUJI_FEATURE_WIRELESS_TETHER
		&& f->camera_state != FUJI_MULTIPLE_TRANSFER;
	out->liveview_active = s->liveview_active != 0;
	out->iso = f->iso;
	out->fnumber = f->fnumber;
	out->shutter_speed = f->shutterspeed;
	out->film_simulation = f->filmsilm;
}

int koko_ptp_poll_events(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL || !s->connected) return PTP_RUNTIME_ERR;
	if (s->runtime->priv->transport == FUJI_FEATURE_WIRELESS_TETHER) return 0;
	return fuji_get_events(s->runtime);
}

// MARK: - Storage

static unsigned int card_object_count(fujipriv_t *f, struct FujiCard *card, int is_current) {
	if (card->object_handle_list != NULL) return card->n_available_objects;
	if (is_current && f->num_objects >= 0) return (unsigned int)f->num_objects;
	return card->n_available_objects;
}

int koko_ptp_cards(const KokoPTP *s, KokoCard *out, int max) {
	if (s == NULL || s->runtime == NULL || max <= 0) return 0;
	fujipriv_t *f = s->runtime->priv;
	struct FujiCard *current = fuji_get_card(s->runtime);
	int n = (f->cards[1].id != 0) ? 2 : 1;
	for (int i = 0; i < n && i < max; i++) {
		struct FujiCard *card = &f->cards[i];
		out[i].id = card->id;
		strlcpy(out[i].name, card->name[0] ? card->name : "Card", sizeof(out[i].name));
		out[i].object_count = (int)card_object_count(f, card, card == current);
	}
	return n;
}

int koko_ptp_current_card(const KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return 0;
	return s->runtime->priv->card_id;
}

int koko_ptp_switch_card(KokoPTP *s, int card_id) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	return fuji_switch_card(s->runtime, card_id);
}

int koko_ptp_handle_at(KokoPTP *s, int index) {
	if (s == NULL || s->runtime == NULL || index < 0) return -1;
	fujipriv_t *f = s->runtime->priv;
	struct FujiCard *card = fuji_get_card(s->runtime);
	if ((unsigned int)index >= card_object_count(f, card, 1)) return -1;
	return fuji_to_oh(s->runtime, index);
}

// MARK: - Objects

int koko_ptp_object_info(KokoPTP *s, uint32_t handle, KokoObjectInfo *out) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	struct PtpObjectInfo oi;
	int rc = ptp_get_object_info(s->runtime, handle, &oi);
	if (rc) return rc;
	copy_object_info(handle, &oi, out);
	return 0;
}

int koko_ptp_thumbnail(KokoPTP *s, uint32_t handle, const uint8_t **data, unsigned int *length) {
	*data = NULL;
	*length = 0;
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	unsigned int offset = 0, len = 0;
	int rc = fuji_get_thumb(s->runtime, (int)handle, &offset, &len);
	if (rc == PTP_CHECK_CODE || rc == PTP_RUNTIME_ERR) return 0; // no thumbnail
	if (rc) return rc;
	if (len == 0) return 0;
	*data = ptp_get_payload(s->runtime) + offset;
	*length = len;
	return 0;
}

int koko_ptp_thumbnail_after_info(KokoPTP *s, uint32_t handle, const uint8_t **data, unsigned int *length) {
	*data = NULL;
	*length = 0;
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	int rc = ptp_get_thumbnail(s->runtime, (int)handle);
	if (rc == PTP_CHECK_CODE) return 0; // no thumbnail
	if (rc) return rc;
	unsigned int len = ptp_get_payload_length(s->runtime);
	if (len < 100) return 0;
	*data = ptp_get_payload(s->runtime);
	*length = len;
	return 0;
}

int koko_ptp_read_range(KokoPTP *s, uint32_t handle, unsigned int offset, unsigned int length,
	const uint8_t **data, unsigned int *read) {
	*data = NULL;
	*read = 0;
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	struct PtpRuntime *r = s->runtime;
	fujipriv_t *f = r->priv;
	// Same preparation as fuji_download_file_ex, asking for the original file.
	if (f->transport == FUJI_FEATURE_WIRELESS_COMM) {
		int rc = fuji_get_events(r);
		if (rc) return rc;
		r->wait_for_response = 3;
		ptp_set_prop_value16(r, PTP_DPC_FUJI_EnableCorrectFileSize_D227, 1);
	} else if (f->transport == FUJI_FEATURE_XAPP_WIRELESS_COMM) {
		ptp_set_prop_value16(r, PTP_DPC_FUJI_CompressSmall_D226, 2);
	}
	ptp_mutex_lock(r);
	struct PtpObjectInfo oi;
	int rc = ptp_get_object_info(r, handle, &oi);
	if (rc) goto end;
	if (offset >= oi.compressed_size) { rc = 0; goto end; }
	if (length > oi.compressed_size - offset) length = oi.compressed_size - offset;
	if (length > FUJI_MAX_PARTIAL_OBJECT) length = FUJI_MAX_PARTIAL_OBJECT;
	rc = ptp_get_partial_object(r, handle, offset, length);
	if (rc) goto end;
	*data = ptp_get_payload(r);
	*read = ptp_get_payload_length(r);
end:
	ptp_mutex_unlock(r);
	return rc;
}

struct DownloadContext {
	KokoChunkHandler handler;
	void *context;
	KokoObjectInfo *info;
	uint32_t handle;
};

static int download_info(void *arg, struct PtpObjectInfo *oi) {
	struct DownloadContext *c = arg;
	if (c->info != NULL) copy_object_info(c->handle, oi, c->info);
	return 0;
}

static int download_chunk(void *arg, void *buf, unsigned int len, unsigned int offset, unsigned int total) {
	struct DownloadContext *c = arg;
	return c->handler(c->context, buf, len, offset, total);
}

// Multiple-transfer objects are read with plain partial reads: fuji_download_file_ex
// polls events in between, which can move the camera to the next pushed image.
static int download_raw(KokoPTP *s, uint32_t handle, KokoObjectInfo *info, KokoChunkHandler handler, void *context) {
	struct PtpRuntime *r = s->runtime;
	struct PtpObjectInfo oi;
	int rc = ptp_get_object_info(r, handle, &oi);
	if (rc) return rc;
	if (info != NULL) copy_object_info(handle, &oi, info);

	unsigned int read = 0;
	while (read < oi.compressed_size) {
		if (app_check_thread_cancel(r)) return PTP_CANCELLED;
		unsigned int want = oi.compressed_size - read;
		if (want > FUJI_MAX_PARTIAL_OBJECT) want = FUJI_MAX_PARTIAL_OBJECT;
		rc = ptp_get_partial_object(r, handle, read, want);
		if (rc) return rc;
		unsigned int got = ptp_get_payload_length(r);
		if (got == 0) return PTP_RUNTIME_ERR;
		if (handler(context, ptp_get_payload(r), got, read, oi.compressed_size)) return PTP_CANCELLED;
		read += got;
	}
	return 0;
}

int koko_ptp_download(KokoPTP *s, uint32_t handle, bool smartphone_size, KokoObjectInfo *info,
	KokoChunkHandler handler, void *context) {
	if (s == NULL || s->runtime == NULL || handler == NULL) return PTP_RUNTIME_ERR;
	fujipriv_t *f = s->runtime->priv;
	if (f->camera_state == FUJI_MULTIPLE_TRANSFER || f->transport == FUJI_FEATURE_WIRELESS_TETHER) {
		return download_raw(s, handle, info, handler, context);
	}
	f->compress_images_for_smartphone = smartphone_size;
	struct DownloadContext c = { .handler = handler, .context = context, .info = info, .handle = handle };
	return fuji_download_file_ex(s->runtime, (int)handle, download_info, download_chunk, &c);
}

int koko_ptp_delete_object(KokoPTP *s, uint32_t handle) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	return ptp_delete_object(s->runtime, (int)handle);
}

int koko_ptp_list_handles(KokoPTP *s, uint32_t *out, int max) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	struct PtpArray *a = NULL;
	int rc = ptp_get_object_handles(s->runtime, -1, 0, 0, &a);
	if (rc) return rc;
	int n = (int)a->length;
	for (int i = 0; i < n && i < max; i++) out[i] = a->data[i];
	free(a);
	return n;
}

// MARK: - Remote

int koko_ptp_start_liveview(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	if (s->liveview_active) return 0;
	int rc = fuji_config_liveview(s->runtime);
	if (rc == 0) {
		s->liveview_active = 1;
		s->gallery_active = 0;
	}
	return rc;
}

int koko_ptp_stop_liveview(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	if (!s->liveview_active) return 0;
	s->liveview_active = 0;
	int rc = fuji_end_liveview(s->runtime);
	int rc2 = fuji_config_image_gallery(s->runtime);
	if (rc2 == 0) s->gallery_active = 1;
	return rc ? rc : rc2;
}

int koko_ptp_enter_gallery(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	if (s->gallery_active || s->liveview_active) return 0;
	int rc = fuji_config_image_gallery(s->runtime);
	if (rc == 0) s->gallery_active = 1;
	return rc;
}

int koko_ptp_read_liveview_frame(KokoPTP *s, const uint8_t **data, unsigned int *length) {
	*data = NULL;
	*length = 0;
	if (s == NULL || s->runtime == NULL || !s->liveview_active) return PTP_RUNTIME_ERR;
	unsigned int size = 0;
	int rc = ptp_fuji_read_liveview_frame(s->runtime, &size);
	if (rc < 0) return rc;
	if (size == 0) return 0;
	*data = s->runtime->data;
	*length = size;
	return 0;
}

int koko_ptp_capture(KokoPTP *s) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	return fuji_capture(s->runtime);
}

// MARK: - Properties
//
// libpict's ptp_parse_prop_desc() calls ptp_panic (abort) for forms other than
// range / enumeration, so descriptors are parsed here instead.

static int scalar_size(uint16_t type) {
	switch (type) {
		case PTP_TC_INT8: case PTP_TC_UINT8: return 1;
		case PTP_TC_INT16: case PTP_TC_UINT16: return 2;
		case PTP_TC_INT32: case PTP_TC_UINT32: return 4;
		case PTP_TC_INT64: case PTP_TC_UINT64: return 8;
		case PTP_TC_INT128: case PTP_TC_UINT128: return 16;
		default: return 0;
	}
}

static uint32_t read_scalar(const uint8_t *p, int size) {
	uint32_t v = 0;
	int n = size > 4 ? 4 : size;
	for (int i = 0; i < n; i++) v |= (uint32_t)p[i] << (8 * i);
	return v;
}

// Size of one encoded value of `type` at `p` (scalars, arrays, strings); 0 if unknown.
static unsigned int value_size(const uint8_t *p, const uint8_t *end, uint16_t type) {
	int s = scalar_size(type);
	if (s) return (unsigned int)s;
	if (type == PTP_TC_STRING) {
		if (p >= end) return 0;
		return 1 + (unsigned int)p[0] * 2;
	}
	if (type & 0x4000) { // array: u32 count + items
		int item = scalar_size(type & ~0x4000);
		if (item == 0 || p + 4 > end) return 0;
		uint32_t count = read_scalar(p, 4);
		return 4 + count * (unsigned int)item;
	}
	return 0;
}

// Parses one PTP DevicePropDesc dataset [p, end). Returns 0, or PTP_UNSUPPORTED
// for malformed / non-scalar descriptors.
static int parse_prop_desc(const uint8_t *p, const uint8_t *end, KokoPropDesc *out) {
	memset(out, 0, sizeof(*out));
	if (end - p < 5) return PTP_UNSUPPORTED;
	out->code = (uint16_t)read_scalar(p, 2); p += 2;
	out->data_type = (uint16_t)read_scalar(p, 2); p += 2;
	out->writable = *p != 0; p += 1;

	int scalar = scalar_size(out->data_type);
	unsigned int sz = value_size(p, end, out->data_type);
	if (sz == 0 || p + sz > end) return PTP_UNSUPPORTED;
	if (scalar) out->default_value = read_scalar(p, scalar);
	p += sz;
	sz = value_size(p, end, out->data_type);
	if (sz == 0 || p + sz > end) return PTP_UNSUPPORTED;
	if (scalar) out->current = read_scalar(p, scalar);
	p += sz;

	if (p < end) {
		uint8_t form = *p++;
		if (form == PTP_RangeForm && scalar && p + 3 * scalar <= end) {
			out->form = 1;
			out->range_min = (int32_t)read_scalar(p, scalar); p += scalar;
			out->range_max = (int32_t)read_scalar(p, scalar); p += scalar;
			out->range_step = (int32_t)read_scalar(p, scalar); p += scalar;
		} else if (form == PTP_EnumerationForm && scalar && p + 2 <= end) {
			out->form = 2;
			unsigned int count = read_scalar(p, 2); p += 2;
			for (unsigned int i = 0; i < count && p + scalar <= end; i++) {
				if (out->value_count < KOKO_PROP_MAX_VALUES) out->values[out->value_count++] = read_scalar(p, scalar);
				p += scalar;
			}
		}
	}
	return scalar ? 0 : PTP_UNSUPPORTED; // strings / arrays: not exposed to Swift
}

// Fuji remote mode answers GetDevicePropDesc only for some properties; the
// rest come in bulk from 0x902B: u32 count, then per property
// u32 entry_length (incl. itself), then a DevicePropDesc dataset.
static int fuji_bulk_prop_desc(struct PtpRuntime *r, uint16_t code, KokoPropDesc *out) {
	struct PtpCommand cmd = { .code = PTP_OC_FUJI_GetPropertyDescriptors, .param_length = 0 };
	int rc = ptp_send(r, &cmd);
	if (rc) return rc;
	const uint8_t *p = ptp_get_payload(r);
	const uint8_t *end = p + ptp_get_payload_length(r);
	if (end - p < 4) return PTP_UNSUPPORTED;
	unsigned int count = read_scalar(p, 4); p += 4;
	for (unsigned int i = 0; i < count && end - p >= 6; i++) {
		unsigned int length = read_scalar(p, 4);
		if (length < 6 || length > (unsigned int)(end - p)) break;
		if ((uint16_t)read_scalar(p + 4, 2) == code) return parse_prop_desc(p + 4, p + length, out);
		p += length;
	}
	return PTP_UNSUPPORTED;
}

int koko_ptp_prop_desc(KokoPTP *s, uint16_t code, KokoPropDesc *out) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	memset(out, 0, sizeof(*out));
	struct PtpRuntime *r = s->runtime;
	struct PtpCommand cmd = { .code = PTP_OC_GetDevicePropDesc, .param_length = 1, .params = { code } };
	ptp_mutex_lock(r);
	int rc = ptp_send(r, &cmd);
	if (rc == 0) {
		rc = parse_prop_desc(ptp_get_payload(r), ptp_get_payload(r) + ptp_get_payload_length(r), out);
	} else if (rc == PTP_CHECK_CODE) {
		rc = fuji_bulk_prop_desc(r, code, out);
	}
	ptp_mutex_unlock(r);
	return rc;
}

int koko_ptp_get_prop(KokoPTP *s, uint16_t code, uint32_t *value) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	struct PtpRuntime *r = s->runtime;
	ptp_mutex_lock(r);
	int rc = ptp_get_prop_value(r, code);
	if (rc == 0) {
		unsigned int len = ptp_get_payload_length(r);
		*value = read_scalar(ptp_get_payload(r), len > 4 ? 4 : (int)len);
	}
	ptp_mutex_unlock(r);
	return rc;
}

int koko_ptp_set_prop(KokoPTP *s, uint16_t code, uint16_t data_type, uint32_t value) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	if (data_type == 0) {
		KokoPropDesc desc;
		int rc = koko_ptp_prop_desc(s, code, &desc);
		if (rc) return rc;
		if (!desc.writable) return PTP_UNSUPPORTED;
		data_type = desc.data_type;
	}
	int size = scalar_size(data_type);
	if (size == 0 || size > 4) return PTP_UNSUPPORTED;
	uint8_t buf[4];
	for (int i = 0; i < size; i++) buf[i] = (uint8_t)(value >> (8 * i));
	return ptp_set_prop_value_data(s->runtime, code, buf, (unsigned int)size);
}

// MARK: - Discovery

int koko_ptp_discover(KokoPTP *s, const char *client_name, KokoDiscovery *out) {
	if (s == NULL || s->runtime == NULL) return PTP_RUNTIME_ERR;
	memset(out, 0, sizeof(*out));
	struct DiscoverInfo info;
	int rc = fuji_discover_thread(s->runtime, &info, client_name != NULL ? client_name : "Koko");
	if (rc < 0) return rc;
	if (rc == FUJI_D_CANCELED) return KOKO_DISCOVER_CANCELLED;

	out->transport = koko_transport_of(info.transport);
	strlcpy(out->camera_ip, info.camera_ip, sizeof(out->camera_ip));
	strlcpy(out->camera_name, info.camera_name, sizeof(out->camera_name));
	strlcpy(out->camera_model, info.camera_model, sizeof(out->camera_model));
	out->camera_port = info.camera_port > 0 ? info.camera_port : FUJI_CMD_IP_PORT;

	if (rc == FUJI_D_REGISTERED) return KOKO_DISCOVER_REGISTERED;
	if (rc == FUJI_D_GO_PTP) {
		// Point this session at the camera; the caller then connects and sets up.
		s->runtime->priv->transport = info.transport;
		return KOKO_DISCOVER_CONNECT;
	}
	return PTP_RUNTIME_ERR;
}
