// wlgpu: a WebGPU Wayland client for h9wl's tests
// (design/wayland-compositor.md). It renders into two textures exported on
// its own GPU connection (gpu-sharing) and shows them through
// h9_gpu_buffer_v1, one after the other: the first in a dark color, the
// second in -c's. It prints "wlgpu: shown" once the second is on screen,
// and "wlgpu: released" once h9wl gives the first back and wlgpu has
// taken it again with "begin".
//
//   wlgpu [-s WxH] [-c RRGGBB] [-t SECONDS]
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <webgpu/webgpu.h>

#include "../proto/h9-gpu-buffer-v1-client-protocol.h"
#include "../proto/xdg-shell-client-protocol.h"
#include "h9gpu_client.h"

static struct wl_compositor *compositor;
static struct xdg_wm_base *wm;
static struct h9_gpu_buffer_v1 *gpubuf;
static int W = 200, H = 150;
static bool configured, shown, released;

static void global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t v) {
	if (!strcmp(iface, wl_compositor_interface.name)) compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, xdg_wm_base_interface.name)) wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
	else if (!strcmp(iface, h9_gpu_buffer_v1_interface.name)) gpubuf = wl_registry_bind(r, name, &h9_gpu_buffer_v1_interface, 1);
}
static void global_remove(void *d, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_l = {global, global_remove};

static void ping(void *d, struct xdg_wm_base *w, uint32_t serial) { xdg_wm_base_pong(w, serial); }
static const struct xdg_wm_base_listener wm_l = {ping};
static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
	xdg_surface_ack_configure(xs, serial);
	configured = true;
}
static const struct xdg_surface_listener xs_l = {xs_configure};
static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {}
static void tl_close(void *d, struct xdg_toplevel *t) { exit(0); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) {}
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) {}
static const struct xdg_toplevel_listener tl_l = {tl_configure, tl_close, tl_bounds, tl_caps};

static void frame_done(void *d, struct wl_callback *cb, uint32_t t) {
	wl_callback_destroy(cb);
	if (d) {
		shown = true;
		printf("wlgpu: shown\n");
		fflush(stdout);
	}
}
static const struct wl_callback_listener frame_l = {frame_done};

static void buf_release(void *d, struct wl_buffer *b) { *(bool *)d = true; }
static const struct wl_buffer_listener buf_l = {buf_release};

// ---- WebGPU ----

static WGPUInstance instance;

static void die(const char *what, WGPUStringView msg) {
	fprintf(stderr, "wlgpu: %s: %.*s\n", what, msg.data ? (int)(msg.length == WGPU_STRLEN ? strlen(msg.data) : msg.length) : 0, msg.data ? msg.data : "");
	exit(1);
}

static void wait(WGPUFuture f, const char *what) {
	WGPUFutureWaitInfo w = {f, 0};
	if (wgpuInstanceWaitAny(instance, 1, &w, 10ull * 1000 * 1000 * 1000) != WGPUWaitStatus_Success || !w.completed) {
		fprintf(stderr, "wlgpu: waiting for %s failed\n", what);
		exit(1);
	}
}

static void on_adapter(WGPURequestAdapterStatus st, WGPUAdapter a, WGPUStringView msg, void *u1, void *u2) {
	if (st != WGPURequestAdapterStatus_Success) die("requesting an adapter", msg);
	*(WGPUAdapter *)u1 = a;
}
static void on_device(WGPURequestDeviceStatus st, WGPUDevice d, WGPUStringView msg, void *u1, void *u2) {
	if (st != WGPURequestDeviceStatus_Success) die("requesting a device", msg);
	*(WGPUDevice *)u1 = d;
}
static void on_error(WGPUDevice const *d, WGPUErrorType t, WGPUStringView msg, void *u1, void *u2) { die("device error", msg); }

static WGPUDevice setup(void) {
	WGPUInstanceFeatureName feat = WGPUInstanceFeatureName_TimedWaitAny;
	WGPUInstanceDescriptor idesc = WGPU_INSTANCE_DESCRIPTOR_INIT;
	idesc.requiredFeatureCount = 1;
	idesc.requiredFeatures = &feat;
	instance = wgpuCreateInstance(&idesc);
	if (!instance) exit(1);
	WGPUAdapter adapter = NULL;
	WGPURequestAdapterCallbackInfo acb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
	acb.mode = WGPUCallbackMode_WaitAnyOnly;
	acb.callback = on_adapter;
	acb.userdata1 = &adapter;
	wait(wgpuInstanceRequestAdapter(instance, NULL, acb), "the adapter");
	WGPUDevice dev = NULL;
	WGPUDeviceDescriptor dd = WGPU_DEVICE_DESCRIPTOR_INIT;
	dd.uncapturedErrorCallbackInfo.callback = on_error;
	WGPURequestDeviceCallbackInfo dcb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
	dcb.mode = WGPUCallbackMode_WaitAnyOnly;
	dcb.callback = on_device;
	dcb.userdata1 = &dev;
	wait(wgpuAdapterRequestDevice(adapter, &dd, dcb), "the device");
	return dev;
}

static void ctl(const char *fmt, uint32_t *h, char *reply, size_t n) {
	char cmd[256];
	snprintf(cmd, sizeof cmd, fmt, h[0], h[1], h[2], h[3], W, H);
	if (h9gpuCtl(instance, cmd, reply, n) < 0) {
		fprintf(stderr, "wlgpu: \"%s\": %s\n", cmd, strerror(errno));
		exit(1);
	}
}

static void clear(WGPUDevice dev, WGPUTexture tex, uint32_t rgb) {
	WGPUTextureView view = wgpuTextureCreateView(tex, NULL);
	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
	ca.view = view;
	ca.loadOp = WGPULoadOp_Clear;
	ca.storeOp = WGPUStoreOp_Store;
	ca.clearValue = (WGPUColor){(rgb >> 16 & 255) / 255.0, (rgb >> 8 & 255) / 255.0, (rgb & 255) / 255.0, 1.0};
	WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
	rp.colorAttachmentCount = 1;
	rp.colorAttachments = &ca;
	wgpuRenderPassEncoderEnd(wgpuCommandEncoderBeginRenderPass(enc, &rp));
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(wgpuDeviceGetQueue(dev), 1, &cmd);
	wgpuTextureViewRelease(view);
}

int main(int argc, char **argv) {
	uint32_t color = 0x2060e0;
	int secs = 20;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-s") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &W, &H);
		else if (!strcmp(argv[i], "-c") && i + 1 < argc) color = strtoul(argv[++i], NULL, 16);
		else if (!strcmp(argv[i], "-t") && i + 1 < argc) secs = atoi(argv[++i]);
		else {
			fprintf(stderr, "usage: wlgpu [-s WxH] [-c RRGGBB] [-t SECONDS]\n");
			return 2;
		}
	}
	setvbuf(stdout, NULL, _IOLBF, 0);
	struct wl_display *display = wl_display_connect(NULL);
	if (!display) {
		fprintf(stderr, "wlgpu: can't connect to the Wayland display\n");
		return 1;
	}
	struct wl_registry *reg = wl_display_get_registry(display);
	wl_registry_add_listener(reg, &registry_l, NULL);
	wl_display_roundtrip(display);
	if (!compositor || !wm || !gpubuf) {
		fprintf(stderr, "wlgpu: the compositor lacks wl_compositor, xdg_wm_base, or h9_gpu_buffer_v1\n");
		return 1;
	}
	xdg_wm_base_add_listener(wm, &wm_l, NULL);

	WGPUDevice dev = setup();
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding;
	td.size = (WGPUExtent3D){W, H, 1};
	td.format = WGPUTextureFormat_BGRA8Unorm;
	WGPUTexture tex[2];
	uint32_t h[2][4];
	struct wl_buffer *buf[2];
	bool rel[2] = {false, false};
	for (int i = 0; i < 2; i++) {
		char token[128];
		tex[i] = h9gpuReserveTexture(dev, &td, h[i]);
		ctl("export %u %u %u %u %d %d bgra8unorm", h[i], token, sizeof token);
		buf[i] = h9_gpu_buffer_v1_create_buffer(gpubuf, token, W, H, H9_GPU_BUFFER_V1_FORMAT_BGRA8UNORM);
		wl_buffer_add_listener(buf[i], &buf_l, &rel[i]);
	}

	struct wl_surface *surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm, surface);
	xdg_surface_add_listener(xs, &xs_l, NULL);
	struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
	xdg_toplevel_add_listener(tl, &tl_l, NULL);
	xdg_toplevel_set_title(tl, "wlgpu");
	wl_surface_commit(surface);
	while (!configured)
		if (wl_display_dispatch(display) < 0) return 1;

	// Each frame: render, hand access over with "end", then commit.
	for (int i = 0; i < 2; i++) {
		clear(dev, tex[i], i == 0 ? 0x402010 : color);
		ctl("end %u %u", h[i], NULL, 0);
		wl_surface_attach(surface, buf[i], 0, 0);
		wl_surface_damage_buffer(surface, 0, 0, W, H);
		struct wl_callback *cb = wl_surface_frame(surface);
		wl_callback_add_listener(cb, &frame_l, i == 1 ? (void *)1 : NULL);
		wl_surface_commit(surface);
		wl_display_roundtrip(display);
	}
	time_t end = time(NULL) + secs;
	while (time(NULL) < end) {
		if (rel[0] && !released) {
			// h9wl gave the first texture back: it's ours to draw again.
			ctl("begin %u %u", h[0], NULL, 0);
			released = true;
			printf("wlgpu: released\n");
		}
		wl_display_flush(display);
		struct pollfd pfd = {wl_display_get_fd(display), POLLIN, 0};
		if (poll(&pfd, 1, 200) > 0 && wl_display_dispatch(display) < 0) return 1;
	}
	return 0;
}
