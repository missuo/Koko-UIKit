/* macOS stubs: the USB (vhci/gadgetfs) and WiFi access-point backends are Linux-only.
 * Only the "tcp" backend is usable on macOS. */
#include <stdio.h>
#include "vcam.h"
#include "wifi.h"

static struct vcam_wifi_config stub_cfg;
struct vcam_wifi_config *vcam_wifi_config(void) { return &stub_cfg; }
int vcam_wifi_filter_args(int argc, char **argv, struct vcam_wifi_config *cfg) { (void)argv; (void)cfg; return argc; }
int vcam_wifi_run(vcam *cam, int vendor) { (void)cam; (void)vendor; fprintf(stderr, "wifi backend unsupported on macOS\n"); return -1; }
int vcam_start_usbthing(vcam *cam, enum CamBackendType backend) { (void)cam; (void)backend; fprintf(stderr, "usb backends unsupported on macOS\n"); return -1; }
int fuji_usb_init_cam(vcam *cam) { (void)cam; return 0; }
