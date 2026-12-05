// h9wl: a small Wayland compositor for h9 guests (design/wayland-compositor.md).
//
// main.c holds the display and the protocol objects; render.c composites
// with webgpu.h (Dawn natively on a host, or libwebgpu_h9 over #G in a
// guest) into an offscreen texture or scanout's ring; input.c reads Plan 9's
// mouse, kbd, and snarf files; xwayland.c starts Xwayland.
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <wayland-server-core.h>
#include <wayland-server-protocol.h>

struct box {
	int x, y, w, h;
};

static inline bool box_empty(struct box b) { return b.w <= 0 || b.h <= 0; }
struct box box_union(struct box a, struct box b);
struct box box_intersect(struct box a, struct box b);

struct rtex;  // a surface's texture, in render.c

enum role { ROLE_NONE, ROLE_XDG, ROLE_SUB, ROLE_CURSOR };

struct surface {
	struct wl_resource *res;
	struct wl_list link;  // server.surfaces

	// Pending state, applied by commit.
	struct wl_resource *pbuf;
	struct wl_listener pbuf_destroy;
	bool pattached;
	int pdx, pdy;
	struct box pdamage, pbdamage;  // surface and buffer coordinates
	struct wl_list pframes;        // wl_callback resources
	int pscale;
	bool pvp_src_set, pvp_dst_set;
	double pvp_src[4];
	int pvp_dst[2];

	// Current state.
	struct wl_list frames;
	int bw, bh;  // buffer size
	int w, h;    // size in surface coordinates
	int scale;
	bool mapped;  // has content
	bool opaque_alpha;  // XRGB: ignore the buffer's alpha
	struct rtex *tex;
	struct gpubuf *gbuf;  // a shared texture shown instead of tex
	bool vp_src_set;
	double vp_src[4];
	int vp_dst[2];
	struct wl_resource *viewport;

	enum role role;
	struct xdgsurf *xdg;
	struct subsurf *sub;  // when role == ROLE_SUB
	struct wl_list subs;  // subsurf.link, children, bottom to top
	struct wl_list presfb;  // wp_presentation_feedback, pending
};

struct subsurf {
	struct wl_resource *res;
	struct surface *surface, *parent;
	struct wl_list link;  // parent->subs
	int x, y, px, py;
	bool ppos;
};

enum xdgrole { XDG_NONE, XDG_TOPLEVEL, XDG_POPUP };

struct xdgsurf {
	struct wl_resource *res, *role_res, *deco;
	struct surface *surface;
	enum xdgrole role;
	struct wl_list link;  // server.toplevels or server.popups
	struct box geom, pgeom;
	bool geom_set, pgeom_set;
	bool configured, mapped;
	uint32_t configure_serial;
	int x, y;  // where the window geometry's origin is, in output coords
	char *title, *app_id;
	bool ssd;  // server-side decoration
	bool fullscreen, maximized;
	bool desktop;  // Xwayland's root: fullscreen, kept at the bottom
	struct xdgsurf *parent;  // popups: the parent's xdg surface
	struct box anchor;  // popup positioner
	int pw, ph, ox, oy;
	uint32_t panchor, pgravity, pconstraint;
};

struct output_mode {
	int w, h, scale;
};

struct server {
	struct wl_display *display;
	struct wl_event_loop *loop;
	struct wl_list surfaces;
	struct wl_list toplevels;  // bottom to top
	struct wl_list popups;     // bottom to top
	struct wl_list outputs;    // wl_output resources
	struct wl_list seats;      // seat client bindings
	struct wl_list presentations;
	struct output_mode mode;
	struct wl_event_source *repaint_timer, *poll_timer;
	bool repaint_wanted, frame_pending;
	uint64_t frames;
	int cascade;

	// Input.
	double cx, cy;  // cursor
	int buttons;
	struct surface *pointer_focus;
	struct surface *kbd_focus;
	struct surface *cursor;
	int cursor_hx, cursor_hy;
	bool cursor_hidden;
	struct xdgsurf *moving;
	int move_dx, move_dy;
	struct xdgsurf *resizing;  // an interactive resize (xdg_toplevel.resize)
	uint32_t resize_edges;
	int resize_cx, resize_cy;  // the pointer where it started
	struct box resize_from;    // the window geometry where it started
	uint32_t mods_depressed, mods_latched, mods_locked, group;
	struct xkb_state *xkb_state;
	int keymap_fd;
	uint32_t keymap_size;

	// Clipboard.
	struct wl_resource *selection;  // wl_data_source, or NULL
	struct wl_listener selection_destroy;
	char *snarf;  // text we offer from /dev/snarf
	size_t snarf_len;

	const char *dump;  // offscreen: write each frame here as PPM
	const char *socket;
	bool scanout;
	struct wl_client *xwayland;  // the client xwayland.c made, or NULL
};

extern struct server server;

uint32_t next_serial(void);
uint32_t now_ms(void);
void schedule_repaint(void);
void frame_done(uint64_t ns);
void output_resized(int w, int h, int scale);
void after_frame(void);

// gpubuf.c: h9_gpu_buffer_v1's wl_buffers, of textures other connections
// export (gpu-sharing).
struct gpubuf;
void gpubuf_init(void);
struct gpubuf *gpubuf_from(struct wl_resource *buffer);
struct rtex *gpubuf_tex(struct gpubuf *b);
bool gpubuf_take(struct gpubuf *b);
void gpubuf_attach(struct gpubuf *b, struct surface *s);
void gpubuf_drop(struct gpubuf *b);
void gpubuf_after_frame(void);
struct wl_resource *gpubuf_new(struct wl_client *c, uint32_t id, struct rtex *tex);

// dmabuf.c: zwp_linux_dmabuf_v1 for buffers of GBM's h9 backend
// (design/gpu-dmabuf.md), shown like h9_gpu_buffer_v1's.
void dmabuf_init(void);
struct surface *surface_at(double x, double y, double *sx, double *sy);
void focus_toplevel(struct xdgsurf *x);
void resize_motion(double x, double y);
void resize_end(void);

// render.c
int render_init(int w, int h, bool scanout, const char *dump);
void render_resize(int w, int h);
struct rtex *rtex_new(int w, int h, bool rgba);
void rtex_free(struct rtex *t);
int rtex_w(struct rtex *t);
int rtex_h(struct rtex *t);
bool rtex_rgba(struct rtex *t);
void rtex_upload(struct rtex *t, const void *data, int stride, struct box b);
bool render_can_share(void);
struct rtex *rtex_import(const char *token, int w, int h, bool rgba);
int rtex_begin(struct rtex *t);
int rtex_end(struct rtex *t);
void render_begin(void);
void render_quad(struct rtex *t, struct box dst, const double *src, const float color[4], bool opaque);
void render_end(struct box damage);
int render_poll_fd(void);
void render_poll(void);
void render_tick(void);

// input.c
int input_init(void);
void input_pointer_motion(double x, double y, uint32_t ms);
void input_pointer_button(uint32_t button, bool pressed, uint32_t ms);
void input_pointer_axis(int dy, uint32_t ms);
void input_key(uint32_t key, bool pressed, uint32_t ms);
void seat_init(void);
void seat_kbd_focus(struct surface *s);
void seat_pointer_focus(struct surface *s, double sx, double sy);
void seat_surface_gone(struct surface *s);
void data_init(void);
void data_offer_selection(struct wl_client *c);
void snarf_changed(const char *text, size_t n);

// xwayland.c
int xwayland_init(const char *display);
