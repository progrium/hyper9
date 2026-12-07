// wlfill: a Wayland client for h9wl's tests (design/wayland-compositor.md).
// It maps a W by H xdg toplevel filled with one color from a wl_shm buffer,
// prints "wlfill: shown" once a frame callback says it's on screen, then
// reports what it gets: "key K STATE", "button B STATE", "enter X Y", and
// "paste TEXT" (the selection when it gets keyboard focus), one per line.
// "wlfill copy TEXT" sets the selection to TEXT instead of filling.
// -csd asks xdg-decoration for a client-side frame and reports the mode it
// gets, "deco client" or "deco server". -resize starts an interactive
// resize from the bottom-right corner on a button press, and refills at
// each size the compositor configures, reporting "size WxH".
// -vp RRGGBB maps the window from a buffer twice its size at scale 1, with
// a viewport whose destination is its size, as Chromium does on a scale-2
// output; once it's shown, wlfill refills that buffer with RRGGBB, damages
// the whole window in surface coordinates, and reports "refilled".
//
//   wlfill [-s WxH] [-c RRGGBB] [-t SECONDS] [-copy TEXT] [-csd] [-resize] [-vp RRGGBB]
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "../proto/viewporter-client-protocol.h"
#include "../proto/xdg-decoration-unstable-v1-client-protocol.h"
#include "../proto/xdg-shell-client-protocol.h"

static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct wl_data_device_manager *ddm;
static struct wl_data_device *ddev;
static struct zxdg_decoration_manager_v1 *decomgr;
static struct wp_viewporter *vporter;
static bool vp;
static uint32_t vp_color;
static struct xdg_toplevel *toplevel;
static bool csd, resize;
static int cfg_w, cfg_h;  // the last toplevel configure's size
static struct wl_surface *surface;
static int W = 200, H = 150;
static uint32_t color = 0x00c03080;
static bool configured, shown;
static const char *copy;
static struct wl_data_offer *offer;
static bool offer_text;

static void global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t v) {
	if (!strcmp(iface, wl_compositor_interface.name)) compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, wl_shm_interface.name)) shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, wl_seat_interface.name)) seat = wl_registry_bind(r, name, &wl_seat_interface, 5);
	else if (!strcmp(iface, xdg_wm_base_interface.name)) wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
	else if (!strcmp(iface, wl_data_device_manager_interface.name)) ddm = wl_registry_bind(r, name, &wl_data_device_manager_interface, 3);
	else if (!strcmp(iface, zxdg_decoration_manager_v1_interface.name)) decomgr = wl_registry_bind(r, name, &zxdg_decoration_manager_v1_interface, 1);
	else if (!strcmp(iface, wp_viewporter_interface.name)) vporter = wl_registry_bind(r, name, &wp_viewporter_interface, 1);
}
static void global_remove(void *d, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_l = {global, global_remove};

static void ping(void *d, struct xdg_wm_base *w, uint32_t serial) { xdg_wm_base_pong(w, serial); }
static const struct xdg_wm_base_listener wm_l = {ping};

static struct wl_buffer *make_buffer(void);
static struct wl_buffer *fill_buffer(int w, int h, uint32_t c);

static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
	xdg_surface_ack_configure(xs, serial);
	if (configured && resize && cfg_w > 0 && cfg_h > 0 && (cfg_w != W || cfg_h != H)) {
		W = cfg_w;
		H = cfg_h;
		wl_surface_attach(surface, make_buffer(), 0, 0);
		wl_surface_damage_buffer(surface, 0, 0, W, H);
		wl_surface_commit(surface);
		printf("size %dx%d\n", W, H);
	}
	configured = true;
}
static const struct xdg_surface_listener xs_l = {xs_configure};

static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
	cfg_w = w;
	cfg_h = h;
}
static void tl_close(void *d, struct xdg_toplevel *t) { exit(0); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) {}
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) {}
static const struct xdg_toplevel_listener tl_l = {tl_configure, tl_close, tl_bounds, tl_caps};

static void frame_done(void *d, struct wl_callback *cb, uint32_t t) {
	wl_callback_destroy(cb);
	if (!shown) {
		shown = true;
		printf("wlfill: shown\n");
		fflush(stdout);
		if (vp) {
			wl_surface_attach(surface, fill_buffer(2 * W, 2 * H, vp_color), 0, 0);
			wl_surface_damage(surface, 0, 0, W, H);
			wl_surface_commit(surface);
			printf("refilled\n");
		}
	}
}
static const struct wl_callback_listener frame_l = {frame_done};

static struct wl_buffer *make_buffer(void) { return fill_buffer(W, H, color); }

static struct wl_buffer *fill_buffer(int w, int h, uint32_t c) {
	int stride = w * 4, size = stride * h;
	int fd = memfd_create("wlfill", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, size) < 0) {
		perror("wlfill: memfd");
		exit(1);
	}
	uint32_t *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED) {
		perror("wlfill: mmap");
		exit(1);
	}
	for (int i = 0; i < w * h; i++) p[i] = 0xff000000 | c;
	munmap(p, size);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
	struct wl_buffer *b = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	return b;
}

static void deco_configure(void *d, struct zxdg_toplevel_decoration_v1 *deco, uint32_t mode) {
	printf("deco %s\n", mode == ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE ? "client" : "server");
}
static const struct zxdg_toplevel_decoration_v1_listener deco_l = {deco_configure};

// ---- input ----

static void p_enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y) {
	printf("enter %d %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y));
	fflush(stdout);
}
static void p_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) {}
static void p_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {}
static void p_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t st) {
	printf("button %u %u\n", b, st);
	fflush(stdout);
	if (resize && st == WL_POINTER_BUTTON_STATE_PRESSED) xdg_toplevel_resize(toplevel, seat, s, XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
}
static void p_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t a, wl_fixed_t v) {}
static void p_frame(void *d, struct wl_pointer *p) {}
static void p_source(void *d, struct wl_pointer *p, uint32_t s) {}
static void p_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t a) {}
static void p_discrete(void *d, struct wl_pointer *p, uint32_t a, int32_t v) {}
static const struct wl_pointer_listener pointer_l = {p_enter, p_leave, p_motion, p_button, p_axis, p_frame, p_source, p_stop, p_discrete};

static void k_keymap(void *d, struct wl_keyboard *k, uint32_t f, int32_t fd, uint32_t size) { close(fd); }
static void read_offer(void);
static void k_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf, struct wl_array *keys) {
	printf("focus\n");
	fflush(stdout);
	read_offer();
}
static void k_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf) {}
static void k_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t st) {
	printf("key %u %u\n", key, st);
	fflush(stdout);
}
static void k_mods(void *d, struct wl_keyboard *k, uint32_t s, uint32_t dep, uint32_t lat, uint32_t lock, uint32_t g) {}
static void k_repeat(void *d, struct wl_keyboard *k, int32_t rate, int32_t delay) {}
static const struct wl_keyboard_listener kbd_l = {k_keymap, k_enter, k_leave, k_key, k_mods, k_repeat};

// ---- clipboard ----

static void o_offer(void *d, struct wl_data_offer *o, const char *mime) {
	if (!strcmp(mime, "text/plain;charset=utf-8")) offer_text = true;
}
static void o_actions(void *d, struct wl_data_offer *o, uint32_t a) {}
static void o_action(void *d, struct wl_data_offer *o, uint32_t a) {}
static const struct wl_data_offer_listener offer_l = {o_offer, o_actions, o_action};

static void dd_offer(void *d, struct wl_data_device *dd, struct wl_data_offer *o) {
	offer_text = false;
	wl_data_offer_add_listener(o, &offer_l, NULL);
}
static void dd_enter(void *d, struct wl_data_device *dd, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *o) {}
static void dd_leave(void *d, struct wl_data_device *dd) {}
static void dd_motion(void *d, struct wl_data_device *dd, uint32_t t, wl_fixed_t x, wl_fixed_t y) {}
static void dd_drop(void *d, struct wl_data_device *dd) {}
static void dd_selection(void *d, struct wl_data_device *dd, struct wl_data_offer *o) {
	if (offer && offer != o) wl_data_offer_destroy(offer);
	offer = o;
}
static const struct wl_data_device_listener dd_l = {dd_offer, dd_enter, dd_leave, dd_motion, dd_drop, dd_selection};

static struct wl_display *display;

static void read_offer(void) {
	if (copy) return;
	// The selection arrives with focus; let it.
	wl_display_roundtrip(display);
	if (!offer || !offer_text) {
		printf("paste\n");
		fflush(stdout);
		return;
	}
	int fds[2];
	if (pipe(fds) < 0) return;
	wl_data_offer_receive(offer, "text/plain;charset=utf-8", fds[1]);
	close(fds[1]);
	wl_display_flush(display);
	char buf[1024];
	size_t n = 0;
	ssize_t r;
	while (n < sizeof buf - 1 && (r = read(fds[0], buf + n, sizeof buf - 1 - n)) > 0) n += r;
	close(fds[0]);
	buf[n] = 0;
	printf("paste %s\n", buf);
	fflush(stdout);
}

static void s_send(void *d, struct wl_data_source *s, const char *mime, int32_t fd) {
	if (write(fd, copy, strlen(copy)) < 0) (void)0;
	close(fd);
}
static void s_cancelled(void *d, struct wl_data_source *s) {}
static void s_target(void *d, struct wl_data_source *s, const char *m) {}
static void s_dnd(void *d, struct wl_data_source *s) {}
static void s_action(void *d, struct wl_data_source *s, uint32_t a) {}
static const struct wl_data_source_listener source_l = {s_target, s_send, s_cancelled, s_dnd, s_dnd, s_action};

int main(int argc, char **argv) {
	int secs = 30;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-s") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &W, &H);
		else if (!strcmp(argv[i], "-c") && i + 1 < argc) color = strtoul(argv[++i], NULL, 16);
		else if (!strcmp(argv[i], "-t") && i + 1 < argc) secs = atoi(argv[++i]);
		else if (!strcmp(argv[i], "-copy") && i + 1 < argc) copy = argv[++i];
		else if (!strcmp(argv[i], "-csd")) csd = true;
		else if (!strcmp(argv[i], "-resize")) resize = true;
		else if (!strcmp(argv[i], "-vp") && i + 1 < argc) vp = true, vp_color = strtoul(argv[++i], NULL, 16);
		else {
			fprintf(stderr, "usage: wlfill [-s WxH] [-c RRGGBB] [-t SECONDS] [-copy TEXT] [-csd] [-resize] [-vp RRGGBB]\n");
			return 2;
		}
	}
	setvbuf(stdout, NULL, _IOLBF, 0);
	display = wl_display_connect(NULL);
	if (!display) {
		fprintf(stderr, "wlfill: can't connect to the Wayland display: %s\n", strerror(errno));
		return 1;
	}
	struct wl_registry *reg = wl_display_get_registry(display);
	wl_registry_add_listener(reg, &registry_l, NULL);
	wl_display_roundtrip(display);
	if (!compositor || !shm || !wm || (vp && !vporter)) {
		fprintf(stderr, "wlfill: the compositor lacks wl_compositor, wl_shm, xdg_wm_base, or wp_viewporter\n");
		return 1;
	}
	xdg_wm_base_add_listener(wm, &wm_l, NULL);
	if (seat) {
		wl_pointer_add_listener(wl_seat_get_pointer(seat), &pointer_l, NULL);
		wl_keyboard_add_listener(wl_seat_get_keyboard(seat), &kbd_l, NULL);
		if (ddm) {
			ddev = wl_data_device_manager_get_data_device(ddm, seat);
			wl_data_device_add_listener(ddev, &dd_l, NULL);
		}
	}
	surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm, surface);
	xdg_surface_add_listener(xs, &xs_l, NULL);
	struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
	toplevel = tl;
	xdg_toplevel_add_listener(tl, &tl_l, NULL);
	xdg_toplevel_set_title(tl, "wlfill");
	if (csd && decomgr) {
		struct zxdg_toplevel_decoration_v1 *deco = zxdg_decoration_manager_v1_get_toplevel_decoration(decomgr, tl);
		zxdg_toplevel_decoration_v1_add_listener(deco, &deco_l, NULL);
		zxdg_toplevel_decoration_v1_set_mode(deco, ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE);
	}
	wl_surface_commit(surface);
	while (!configured)
		if (wl_display_dispatch(display) < 0) return 1;
	if (vp) {
		wp_viewport_set_destination(wp_viewporter_get_viewport(vporter, surface), W, H);
		wl_surface_attach(surface, fill_buffer(2 * W, 2 * H, color), 0, 0);
		wl_surface_damage_buffer(surface, 0, 0, 2 * W, 2 * H);
	} else {
		wl_surface_attach(surface, make_buffer(), 0, 0);
		wl_surface_damage_buffer(surface, 0, 0, W, H);
	}
	struct wl_callback *cb = wl_surface_frame(surface);
	wl_callback_add_listener(cb, &frame_l, NULL);
	wl_surface_commit(surface);
	if (copy && ddev) {
		struct wl_data_source *src = wl_data_device_manager_create_data_source(ddm);
		wl_data_source_add_listener(src, &source_l, NULL);
		wl_data_source_offer(src, "text/plain;charset=utf-8");
		// The serial isn't checked by h9wl.
		wl_data_device_set_selection(ddev, src, 0);
		printf("copied\n");
	}
	time_t end = time(NULL) + secs;
	while (time(NULL) < end) {
		wl_display_flush(display);
		struct pollfd pfd = {wl_display_get_fd(display), POLLIN, 0};
		if (poll(&pfd, 1, 200) > 0 && wl_display_dispatch(display) < 0) return 1;
	}
	return 0;
}
