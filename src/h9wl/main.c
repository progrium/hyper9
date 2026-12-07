// h9wl's display, surfaces, shells, and outputs (design/wayland-compositor.md).
#define _GNU_SOURCE
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/wait.h>
#include <ucontext.h>
#include <unistd.h>

#include "h9wl.h"
#include "proto/presentation-time-protocol.h"
#include "proto/viewporter-protocol.h"
#include "proto/xdg-decoration-unstable-v1-protocol.h"
#include "proto/xdg-shell-protocol.h"

struct server server;

enum { TITLE_H = 24, BORDER = 1 };

static const float bar_focus[4] = {0.20f, 0.33f, 0.53f, 1};
static const float bar_other[4] = {0.40f, 0.40f, 0.40f, 1};
static const float border_col[4] = {0.10f, 0.10f, 0.10f, 1};
static const float cursor_col[4] = {1, 1, 1, 1};
static const float cursor_edge[4] = {0, 0, 0, 1};

struct box box_union(struct box a, struct box b) {
	if (box_empty(a)) return b;
	if (box_empty(b)) return a;
	int x0 = a.x < b.x ? a.x : b.x, y0 = a.y < b.y ? a.y : b.y;
	int x1 = a.x + a.w > b.x + b.w ? a.x + a.w : b.x + b.w;
	int y1 = a.y + a.h > b.y + b.h ? a.y + a.h : b.y + b.h;
	return (struct box){x0, y0, x1 - x0, y1 - y0};
}

struct box box_intersect(struct box a, struct box b) {
	int x0 = a.x > b.x ? a.x : b.x, y0 = a.y > b.y ? a.y : b.y;
	int x1 = a.x + a.w < b.x + b.w ? a.x + a.w : b.x + b.w;
	int y1 = a.y + a.h < b.y + b.h ? a.y + a.h : b.y + b.h;
	if (x1 <= x0 || y1 <= y0) return (struct box){0, 0, 0, 0};
	return (struct box){x0, y0, x1 - x0, y1 - y0};
}

uint32_t next_serial(void) { return wl_display_next_serial(server.display); }

uint32_t now_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint32_t)(ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
}

static uint64_t now_ns(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

// ---- surfaces ----

static struct surface *surface_from(struct wl_resource *r) { return wl_resource_get_user_data(r); }

static void surface_destroy_req(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void pbuf_gone(struct wl_listener *l, void *data) {
	struct surface *s = wl_container_of(l, s, pbuf_destroy);
	s->pbuf = NULL;
	wl_list_remove(&s->pbuf_destroy.link);
	wl_list_init(&s->pbuf_destroy.link);
}

static void surface_attach(struct wl_client *c, struct wl_resource *r, struct wl_resource *buf, int32_t x, int32_t y) {
	struct surface *s = surface_from(r);
	wl_list_remove(&s->pbuf_destroy.link);
	wl_list_init(&s->pbuf_destroy.link);
	s->pbuf = buf;
	if (buf) wl_resource_add_destroy_listener(buf, &s->pbuf_destroy);
	s->pattached = true;
	s->pdx = x;
	s->pdy = y;
}

static void surface_damage(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {
	struct surface *s = surface_from(r);
	if (w > 1 << 20) w = 1 << 20;
	if (h > 1 << 20) h = 1 << 20;
	s->pdamage = box_union(s->pdamage, (struct box){x, y, w, h});
}

static void surface_damage_buffer(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {
	struct surface *s = surface_from(r);
	if (w > 1 << 20) w = 1 << 20;
	if (h > 1 << 20) h = 1 << 20;
	s->pbdamage = box_union(s->pbdamage, (struct box){x, y, w, h});
}

static void callback_gone(struct wl_resource *r) { wl_list_remove(wl_resource_get_link(r)); }

static void surface_frame(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct surface *s = surface_from(r);
	struct wl_resource *cb = wl_resource_create(c, &wl_callback_interface, 1, id);
	if (!cb) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(cb, NULL, NULL, callback_gone);
	wl_list_insert(s->pframes.prev, wl_resource_get_link(cb));
}

static void surface_set_region(struct wl_client *c, struct wl_resource *r, struct wl_resource *reg) {}

static void surface_set_scale(struct wl_client *c, struct wl_resource *r, int32_t scale) {
	if (scale < 1) {
		wl_resource_post_error(r, WL_SURFACE_ERROR_INVALID_SCALE, "scale %d", scale);
		return;
	}
	surface_from(r)->pscale = scale;
}

static void surface_set_transform(struct wl_client *c, struct wl_resource *r, int32_t t) {}

static void surface_offset(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y) {
	struct surface *s = surface_from(r);
	s->pdx = x;
	s->pdy = y;
}

static void xdg_commit(struct xdgsurf *x);
static void subsurf_commit(struct subsurf *ss);

// damage_in_buffer is surface damage d in the coordinates of the w by h
// buffer being committed: through the viewport's source and destination
// when it has them, as well as the buffer's scale. Chromium on a scale-2
// output attaches a buffer twice the window's size at scale 1, with a
// viewport's destination the window's size, so its damage, in the
// window's coordinates, used to cover only part of the buffer.
static struct box damage_in_buffer(struct surface *s, struct box d, int w, int h) {
	int sc = s->pscale;
	double sx = 0, sy = 0, sw = (double)w / sc, sh = (double)h / sc;
	if (s->pvp_src_set) {
		sx = s->pvp_src[0];
		sy = s->pvp_src[1];
		sw = s->pvp_src[2];
		sh = s->pvp_src[3];
	}
	double dw = s->pvp_dst_set ? s->pvp_dst[0] : sw, dh = s->pvp_dst_set ? s->pvp_dst[1] : sh;
	if (dw <= 0 || dh <= 0) return (struct box){0, 0, w, h};
	double fx = sw / dw * sc, fy = sh / dh * sc;
	int x0 = (int)floor(sx * sc + d.x * fx), y0 = (int)floor(sy * sc + d.y * fy);
	int x1 = (int)ceil(sx * sc + ((double)d.x + d.w) * fx), y1 = (int)ceil(sy * sc + ((double)d.y + d.h) * fy);
	return (struct box){x0, y0, x1 - x0, y1 - y0};
}

// upload copies a committed wl_shm buffer's damaged rows into the surface's
// texture, then releases the buffer: h9wl keeps no reference to client memory.
static void upload(struct surface *s, struct wl_resource *buf) {
	struct wl_shm_buffer *shm = wl_shm_buffer_get(buf);
	if (!shm) {
		wl_resource_post_error(buf, 0, "h9wl takes only wl_shm buffers");
		return;
	}
	int w = wl_shm_buffer_get_width(shm), h = wl_shm_buffer_get_height(shm);
	int stride = wl_shm_buffer_get_stride(shm);
	uint32_t fmt = wl_shm_buffer_get_format(shm);
	bool rgba = fmt == WL_SHM_FORMAT_ABGR8888 || fmt == WL_SHM_FORMAT_XBGR8888;
	s->opaque_alpha = fmt == WL_SHM_FORMAT_XRGB8888 || fmt == WL_SHM_FORMAT_XBGR8888;
	struct box dmg = s->pbdamage;
	if (!box_empty(s->pdamage)) dmg = box_union(dmg, damage_in_buffer(s, s->pdamage, w, h));
	if (!s->tex || rtex_w(s->tex) != w || rtex_h(s->tex) != h || rtex_rgba(s->tex) != rgba) {
		if (s->tex) rtex_free(s->tex);
		s->tex = rtex_new(w, h, rgba);
		dmg = (struct box){0, 0, w, h};
	}
	dmg = box_intersect(dmg, (struct box){0, 0, w, h});
	if (getenv("H9WL_DEBUG")) fprintf(stderr, "h9wl: upload %dx%d format %u, %d,%d %dx%d\n", w, h, fmt, dmg.x, dmg.y, dmg.w, dmg.h);
	if (!box_empty(dmg) && s->tex) {
		wl_shm_buffer_begin_access(shm);
		const uint8_t *p = wl_shm_buffer_get_data(shm);
		rtex_upload(s->tex, p + (size_t)dmg.y * stride + (size_t)dmg.x * 4, stride, dmg);
		wl_shm_buffer_end_access(shm);
	}
	s->bw = w;
	s->bh = h;
	wl_buffer_send_release(buf);
}

static void surface_commit(struct wl_client *c, struct wl_resource *r) {
	struct surface *s = surface_from(r);
	if (s->pattached) {
		struct gpubuf *gb = s->pbuf ? gpubuf_from(s->pbuf) : NULL;
		if (s->gbuf && s->gbuf != gb) gpubuf_drop(s->gbuf);
		if (gb) {
			if (gpubuf_take(gb)) {
				s->gbuf = gb;
				gpubuf_attach(gb, s);
				if (s->tex) rtex_free(s->tex);
				s->tex = NULL;
				s->bw = rtex_w(gpubuf_tex(gb));
				s->bh = rtex_h(gpubuf_tex(gb));
				s->opaque_alpha = gpubuf_opaque(gb);
				s->mapped = true;
			} else {
				fprintf(stderr, "h9wl: a client committed a GPU buffer without ending its access\n");
			}
		} else if (s->pbuf) {
			upload(s, s->pbuf);
			s->mapped = true;
		} else {
			s->mapped = false;
			if (s->tex) rtex_free(s->tex);
			s->tex = NULL;
			s->bw = s->bh = 0;
		}
		wl_list_remove(&s->pbuf_destroy.link);
		wl_list_init(&s->pbuf_destroy.link);
		s->pbuf = NULL;
		s->pattached = false;
	}
	s->scale = s->pscale;
	if (s->pvp_src_set || s->pvp_dst_set || s->viewport) {
		s->vp_src_set = s->pvp_src_set;
		memcpy(s->vp_src, s->pvp_src, sizeof s->vp_src);
		s->vp_dst[0] = s->pvp_dst_set ? s->pvp_dst[0] : 0;
		s->vp_dst[1] = s->pvp_dst_set ? s->pvp_dst[1] : 0;
	}
	if (s->vp_dst[0] > 0) {
		s->w = s->vp_dst[0];
		s->h = s->vp_dst[1];
	} else if (s->vp_src_set) {
		s->w = (int)s->vp_src[2];
		s->h = (int)s->vp_src[3];
	} else {
		s->w = s->bw / s->scale;
		s->h = s->bh / s->scale;
	}
	s->pdamage = s->pbdamage = (struct box){0, 0, 0, 0};
	wl_list_insert_list(s->frames.prev, &s->pframes);
	wl_list_init(&s->pframes);
	if (s->role == ROLE_XDG && s->xdg) xdg_commit(s->xdg);
	if (s->role == ROLE_SUB && s->sub) subsurf_commit(s->sub);
	schedule_repaint();
}

static void surface_gone(struct wl_resource *r) {
	struct surface *s = surface_from(r);
	seat_surface_gone(s);
	if (server.cursor == s) server.cursor = NULL;
	struct wl_resource *cb, *tmp;
	wl_resource_for_each_safe(cb, tmp, &s->pframes) wl_resource_destroy(cb);
	wl_resource_for_each_safe(cb, tmp, &s->frames) wl_resource_destroy(cb);
	wl_resource_for_each_safe(cb, tmp, &s->presfb) {
		wp_presentation_feedback_send_discarded(cb);
		wl_resource_destroy(cb);
	}
	struct subsurf *ss, *st;
	wl_list_for_each_safe(ss, st, &s->subs, link) {
		wl_list_remove(&ss->link);
		wl_list_init(&ss->link);
		ss->parent = NULL;
	}
	if (s->sub) {
		wl_list_remove(&s->sub->link);
		wl_list_init(&s->sub->link);
		s->sub->surface = NULL;
	}
	if (s->xdg) s->xdg->surface = NULL;
	if (s->gbuf) gpubuf_drop(s->gbuf);
	// A viewport can outlive its surface.
	if (s->viewport) wl_resource_set_user_data(s->viewport, NULL);
	wl_list_remove(&s->pbuf_destroy.link);
	if (s->tex) rtex_free(s->tex);
	wl_list_remove(&s->link);
	free(s);
	schedule_repaint();
}

static const struct wl_surface_interface surface_impl = {
	.destroy = surface_destroy_req,
	.attach = surface_attach,
	.damage = surface_damage,
	.frame = surface_frame,
	.set_opaque_region = surface_set_region,
	.set_input_region = surface_set_region,
	.commit = surface_commit,
	.set_buffer_transform = surface_set_transform,
	.set_buffer_scale = surface_set_scale,
	.damage_buffer = surface_damage_buffer,
	.offset = surface_offset,
};

static void region_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void region_box(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {}
static const struct wl_region_interface region_impl = {region_destroy, region_box, region_box};

static void compositor_create_surface(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct surface *s = calloc(1, sizeof *s);
	if (!s) {
		wl_client_post_no_memory(c);
		return;
	}
	s->res = wl_resource_create(c, &wl_surface_interface, wl_resource_get_version(r), id);
	if (!s->res) {
		free(s);
		wl_client_post_no_memory(c);
		return;
	}
	wl_list_init(&s->pframes);
	wl_list_init(&s->frames);
	wl_list_init(&s->subs);
	wl_list_init(&s->presfb);
	wl_list_init(&s->pbuf_destroy.link);
	s->pbuf_destroy.notify = pbuf_gone;
	s->scale = s->pscale = 1;
	wl_resource_set_implementation(s->res, &surface_impl, s, surface_gone);
	wl_list_insert(&server.surfaces, &s->link);
}

static void compositor_create_region(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct wl_resource *reg = wl_resource_create(c, &wl_region_interface, 1, id);
	if (!reg) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(reg, &region_impl, NULL, NULL);
}

static const struct wl_compositor_interface compositor_impl = {compositor_create_surface, compositor_create_region};

static void bind_compositor(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wl_compositor_interface, version, id);
	if (r) wl_resource_set_implementation(r, &compositor_impl, NULL, NULL);
}

// ---- subsurfaces ----
//
// Every subsurface is treated as desynchronized: its commits show at once.

static void subsurf_destroy_req(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void subsurf_set_position(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y) {
	struct subsurf *ss = wl_resource_get_user_data(r);
	ss->px = x;
	ss->py = y;
	ss->ppos = true;
	// A parent commit applies it; most clients commit the parent next.
	ss->x = x;
	ss->y = y;
	schedule_repaint();
}

static void subsurf_restack(struct wl_resource *r, struct wl_resource *sib, bool above) {
	struct subsurf *ss = wl_resource_get_user_data(r);
	if (!ss->parent || !ss->surface) return;
	struct surface *t = surface_from(sib);
	wl_list_remove(&ss->link);
	if (t == ss->parent) {
		if (above) wl_list_insert(&ss->parent->subs, &ss->link);
		else wl_list_insert(&ss->parent->subs, &ss->link);  // h9wl draws all subsurfaces above
	} else if (t->sub && t->sub->parent == ss->parent) {
		if (above) wl_list_insert(&t->sub->link, &ss->link);
		else wl_list_insert(t->sub->link.prev, &ss->link);
	} else {
		wl_list_insert(ss->parent->subs.prev, &ss->link);
	}
	schedule_repaint();
}

static void subsurf_place_above(struct wl_client *c, struct wl_resource *r, struct wl_resource *sib) { subsurf_restack(r, sib, true); }
static void subsurf_place_below(struct wl_client *c, struct wl_resource *r, struct wl_resource *sib) { subsurf_restack(r, sib, false); }
static void subsurf_sync(struct wl_client *c, struct wl_resource *r) {}

static const struct wl_subsurface_interface subsurf_impl = {
	subsurf_destroy_req, subsurf_set_position, subsurf_place_above, subsurf_place_below, subsurf_sync, subsurf_sync,
};

static void subsurf_commit(struct subsurf *ss) {}

static void subsurf_gone(struct wl_resource *r) {
	struct subsurf *ss = wl_resource_get_user_data(r);
	wl_list_remove(&ss->link);
	if (ss->surface) {
		ss->surface->sub = NULL;
		ss->surface->role = ROLE_NONE;
	}
	free(ss);
	schedule_repaint();
}

static void subcomp_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void subcomp_get(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *sr, struct wl_resource *pr) {
	struct surface *s = surface_from(sr), *p = surface_from(pr);
	if (s->role != ROLE_NONE && s->role != ROLE_SUB) {
		wl_resource_post_error(r, WL_SUBCOMPOSITOR_ERROR_BAD_SURFACE, "surface has another role");
		return;
	}
	if (s == p) {
		wl_resource_post_error(r, WL_SUBCOMPOSITOR_ERROR_BAD_PARENT, "surface is its own parent");
		return;
	}
	struct subsurf *ss = calloc(1, sizeof *ss);
	ss->res = wl_resource_create(c, &wl_subsurface_interface, 1, id);
	if (!ss->res) {
		free(ss);
		wl_client_post_no_memory(c);
		return;
	}
	ss->surface = s;
	ss->parent = p;
	s->role = ROLE_SUB;
	s->sub = ss;
	wl_list_insert(p->subs.prev, &ss->link);
	wl_resource_set_implementation(ss->res, &subsurf_impl, ss, subsurf_gone);
}

static const struct wl_subcompositor_interface subcomp_impl = {subcomp_destroy, subcomp_get};

static void bind_subcompositor(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wl_subcompositor_interface, version, id);
	if (r) wl_resource_set_implementation(r, &subcomp_impl, NULL, NULL);
}

// ---- xdg shell ----

static struct xdgsurf *xdg_from(struct wl_resource *r) { return wl_resource_get_user_data(r); }

static void send_configure(struct xdgsurf *x, int w, int h) {
	if (x->fullscreen) {
		w = server.mode.w;
		h = server.mode.h;
	} else if (x->maximized) {
		w = server.mode.w;
		h = server.mode.h - (x->ssd ? TITLE_H : 0);
	}
	if (x->role == XDG_TOPLEVEL && x->role_res) {
		struct wl_array states;
		wl_array_init(&states);
		if (server.kbd_focus && server.kbd_focus->xdg == x) {
			uint32_t *st = wl_array_add(&states, sizeof *st);
			*st = XDG_TOPLEVEL_STATE_ACTIVATED;
		}
		if (x->fullscreen) {
			uint32_t *st = wl_array_add(&states, sizeof *st);
			*st = XDG_TOPLEVEL_STATE_FULLSCREEN;
		}
		if (x->maximized) {
			uint32_t *st = wl_array_add(&states, sizeof *st);
			*st = XDG_TOPLEVEL_STATE_MAXIMIZED;
		}
		if (server.resizing == x) {
			uint32_t *st = wl_array_add(&states, sizeof *st);
			*st = XDG_TOPLEVEL_STATE_RESIZING;
		}
		xdg_toplevel_send_configure(x->role_res, w, h, &states);
		wl_array_release(&states);
	}
	x->configure_serial = next_serial();
	xdg_surface_send_configure(x->res, x->configure_serial);
}

// popup_at is where a popup of x's size goes, relative to its parent's
// geometry, for an anchor edge and a gravity: the anchor point on the anchor
// rect, then the popup grows away from it in the gravity's direction.
static void popup_at(struct xdgsurf *x, uint32_t anchor, uint32_t gravity, int *ox, int *oy) {
	struct box a = x->anchor;
	int ax = a.x + a.w / 2, ay = a.y + a.h / 2;
	switch (anchor) {
	case XDG_POSITIONER_ANCHOR_TOP: ay = a.y; break;
	case XDG_POSITIONER_ANCHOR_BOTTOM: ay = a.y + a.h; break;
	case XDG_POSITIONER_ANCHOR_LEFT: ax = a.x; break;
	case XDG_POSITIONER_ANCHOR_RIGHT: ax = a.x + a.w; break;
	case XDG_POSITIONER_ANCHOR_TOP_LEFT: ax = a.x, ay = a.y; break;
	case XDG_POSITIONER_ANCHOR_BOTTOM_LEFT: ax = a.x, ay = a.y + a.h; break;
	case XDG_POSITIONER_ANCHOR_TOP_RIGHT: ax = a.x + a.w, ay = a.y; break;
	case XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT: ax = a.x + a.w, ay = a.y + a.h; break;
	}
	int px = ax - x->pw / 2, py = ay - x->ph / 2;
	switch (gravity) {
	case XDG_POSITIONER_GRAVITY_TOP: py = ay - x->ph; break;
	case XDG_POSITIONER_GRAVITY_BOTTOM: py = ay; break;
	case XDG_POSITIONER_GRAVITY_LEFT: px = ax - x->pw; break;
	case XDG_POSITIONER_GRAVITY_RIGHT: px = ax; break;
	case XDG_POSITIONER_GRAVITY_TOP_LEFT: px = ax - x->pw, py = ay - x->ph; break;
	case XDG_POSITIONER_GRAVITY_BOTTOM_LEFT: px = ax - x->pw, py = ay; break;
	case XDG_POSITIONER_GRAVITY_TOP_RIGHT: px = ax, py = ay - x->ph; break;
	case XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT: px = ax, py = ay; break;
	}
	*ox = px + x->ox;
	*oy = py + x->oy;
}

// Anchors and gravities share their values, so one flip serves both.
static uint32_t flip_x(uint32_t v) {
	switch (v) {
	case XDG_POSITIONER_ANCHOR_LEFT: return XDG_POSITIONER_ANCHOR_RIGHT;
	case XDG_POSITIONER_ANCHOR_RIGHT: return XDG_POSITIONER_ANCHOR_LEFT;
	case XDG_POSITIONER_ANCHOR_TOP_LEFT: return XDG_POSITIONER_ANCHOR_TOP_RIGHT;
	case XDG_POSITIONER_ANCHOR_TOP_RIGHT: return XDG_POSITIONER_ANCHOR_TOP_LEFT;
	case XDG_POSITIONER_ANCHOR_BOTTOM_LEFT: return XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT;
	case XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT: return XDG_POSITIONER_ANCHOR_BOTTOM_LEFT;
	}
	return v;
}

static uint32_t flip_y(uint32_t v) {
	switch (v) {
	case XDG_POSITIONER_ANCHOR_TOP: return XDG_POSITIONER_ANCHOR_BOTTOM;
	case XDG_POSITIONER_ANCHOR_BOTTOM: return XDG_POSITIONER_ANCHOR_TOP;
	case XDG_POSITIONER_ANCHOR_TOP_LEFT: return XDG_POSITIONER_ANCHOR_BOTTOM_LEFT;
	case XDG_POSITIONER_ANCHOR_BOTTOM_LEFT: return XDG_POSITIONER_ANCHOR_TOP_LEFT;
	case XDG_POSITIONER_ANCHOR_TOP_RIGHT: return XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT;
	case XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT: return XDG_POSITIONER_ANCHOR_TOP_RIGHT;
	}
	return v;
}

// How far [p, p+n) sticks out of [0, max).
static int overflow(int p, int n, int max) { return (p < 0 ? -p : 0) + (p + n > max ? p + n - max : 0); }

// place_popup positions a popup and, where it would leave the screen,
// applies the adjustments the client allowed, in the protocol's order:
// flip, then slide, then resize.
static void place_popup(struct xdgsurf *x) {
	int bx = x->parent ? x->parent->x : 0, by = x->parent ? x->parent->y : 0;
	int W = server.mode.w, H = server.mode.h;
	int px, py, fx, fy;
	popup_at(x, x->panchor, x->pgravity, &px, &py);
	uint32_t c = x->pconstraint;
	if ((c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X) && overflow(bx + px, x->pw, W)) {
		popup_at(x, flip_x(x->panchor), flip_x(x->pgravity), &fx, &fy);
		if (overflow(bx + fx, x->pw, W) < overflow(bx + px, x->pw, W)) px = fx;
	}
	if ((c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y) && overflow(by + py, x->ph, H)) {
		popup_at(x, flip_y(x->panchor), flip_y(x->pgravity), &fx, &fy);
		if (overflow(by + fy, x->ph, H) < overflow(by + py, x->ph, H)) py = fy;
	}
	if (c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X) {
		if (bx + px + x->pw > W) px = W - x->pw - bx;
		if (bx + px < 0) px = -bx;
	}
	if (c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y) {
		if (by + py + x->ph > H) py = H - x->ph - by;
		if (by + py < 0) py = -by;
	}
	if (c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_X) {
		if (bx + px < 0) x->pw += bx + px, px = -bx;
		if (bx + px + x->pw > W) x->pw = W - bx - px;
		if (x->pw < 1) x->pw = 1;
	}
	if (c & XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_Y) {
		if (by + py < 0) x->ph += by + py, py = -by;
		if (by + py + x->ph > H) x->ph = H - by - py;
		if (x->ph < 1) x->ph = 1;
	}
	x->x = bx + px;
	x->y = by + py;
	if (x->role_res) xdg_popup_send_configure(x->role_res, px, py, x->pw, x->ph);
}

static uint32_t deco_mode(struct xdgsurf *x) {
	return x->ssd ? ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE : ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE;
}

static void xdg_commit(struct xdgsurf *x) {
	if (x->pgeom_set) {
		x->geom = x->pgeom;
		x->geom_set = true;
	}
	struct surface *s = x->surface;
	if (!x->configured) {
		// The initial commit: answer with a configure, letting the client
		// pick its size.
		x->configured = true;
		if (x->role == XDG_TOPLEVEL) {
			if (x->deco) zxdg_toplevel_decoration_v1_send_configure(x->deco, deco_mode(x));
			if (x->fullscreen) send_configure(x, server.mode.w, server.mode.h);
			else if (x->maximized) send_configure(x, server.mode.w, server.mode.h - (x->ssd ? TITLE_H : 0));
			else send_configure(x, 0, 0);
		} else if (x->role == XDG_POPUP) {
			place_popup(x);
			send_configure(x, 0, 0);
		}
		return;
	}
	if (s && s->mapped && !x->mapped) {
		x->mapped = true;
		if (x->role == XDG_TOPLEVEL) {
			int gw = x->geom_set ? x->geom.w : s->w;
			int gh = x->geom_set ? x->geom.h : s->h;
			int top = x->ssd && !x->fullscreen ? TITLE_H : 0;
			if (x->fullscreen || x->maximized) {
				x->x = 0;
				x->y = top;
			} else {
				x->x = 32 + server.cascade * 24;
				x->y = 32 + top + server.cascade * 24;
				server.cascade = (server.cascade + 1) % 8;
				if (x->x + gw > server.mode.w) x->x = server.mode.w > gw ? (server.mode.w - gw) / 2 : 0;
				if (x->y + gh > server.mode.h) x->y = server.mode.h > gh + top ? (server.mode.h - gh + top) / 2 : top;
			}
			focus_toplevel(x);
		}
	} else if (s && s->mapped && server.resizing == x) {
		// Dragging the left or top edge moves the window by what it grew.
		struct box f = server.resize_from;
		int gw = x->geom_set ? x->geom.w : s->w, gh = x->geom_set ? x->geom.h : s->h;
		if (server.resize_edges & XDG_TOPLEVEL_RESIZE_EDGE_LEFT) x->x = f.x + f.w - gw;
		if (server.resize_edges & XDG_TOPLEVEL_RESIZE_EDGE_TOP) x->y = f.y + f.h - gh;
	} else if (s && !s->mapped && x->mapped) {
		x->mapped = false;
		if (server.kbd_focus == s) seat_kbd_focus(NULL);
	}
}

static void toplevel_destroy_req(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void toplevel_set_parent(struct wl_client *c, struct wl_resource *r, struct wl_resource *p) {}

static void toplevel_set_title(struct wl_client *c, struct wl_resource *r, const char *t) {
	struct xdgsurf *x = xdg_from(r);
	free(x->title);
	x->title = strdup(t);
}

static void toplevel_set_app_id(struct wl_client *c, struct wl_resource *r, const char *t) {
	struct xdgsurf *x = xdg_from(r);
	free(x->app_id);
	x->app_id = strdup(t);
}

static void toplevel_show_menu(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial, int32_t x, int32_t y) {}

static void toplevel_move(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial) {
	struct xdgsurf *x = xdg_from(r);
	if (!server.buttons) return;
	server.moving = x;
	server.move_dx = (int)server.cx - x->x;
	server.move_dy = (int)server.cy - x->y;
}

// An interactive resize, from a client that draws its own frame: while a
// button is held, the pointer's motion becomes configures of the new size,
// and the edges opposite the dragged ones stay put (xdg_commit).
static void toplevel_resize(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial, uint32_t edges) {
	struct xdgsurf *x = xdg_from(r);
	if (!x || !server.buttons || !x->mapped || !x->surface || x->fullscreen || x->maximized) return;
	if (edges == XDG_TOPLEVEL_RESIZE_EDGE_NONE) return;
	server.resizing = x;
	server.resize_edges = edges;
	server.resize_cx = (int)server.cx;
	server.resize_cy = (int)server.cy;
	server.resize_from = (struct box){x->x, x->y, x->geom_set ? x->geom.w : x->surface->w, x->geom_set ? x->geom.h : x->surface->h};
	send_configure(x, server.resize_from.w, server.resize_from.h);
}

void resize_motion(double px, double py) {
	struct xdgsurf *x = server.resizing;
	uint32_t e = server.resize_edges;
	int dx = (int)px - server.resize_cx, dy = (int)py - server.resize_cy;
	int w = server.resize_from.w, h = server.resize_from.h;
	if (e & XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) w += dx;
	if (e & XDG_TOPLEVEL_RESIZE_EDGE_LEFT) w -= dx;
	if (e & XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM) h += dy;
	if (e & XDG_TOPLEVEL_RESIZE_EDGE_TOP) h -= dy;
	if (w < 64) w = 64;
	if (h < 32) h = 32;
	send_configure(x, w, h);
}

void resize_end(void) {
	struct xdgsurf *x = server.resizing;
	if (!x) return;
	server.resizing = NULL;
	if (x->configured) send_configure(x, 0, 0);
}
static void toplevel_set_size(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) {}

static void toplevel_set_maximized(struct wl_client *c, struct wl_resource *r) {
	struct xdgsurf *x = xdg_from(r);
	int top = x->ssd ? TITLE_H : 0;
	x->maximized = true;
	x->x = 0;
	x->y = top;
	// Before the first commit, its configure answers that.
	if (x->configured) send_configure(x, server.mode.w, server.mode.h - top);
}

static void toplevel_unset(struct wl_client *c, struct wl_resource *r) {
	struct xdgsurf *x = xdg_from(r);
	x->maximized = x->fullscreen = false;
	if (x->configured) send_configure(x, 0, 0);
}

static void toplevel_set_fullscreen(struct wl_client *c, struct wl_resource *r, struct wl_resource *out) {
	struct xdgsurf *x = xdg_from(r);
	x->fullscreen = true;
	x->x = x->y = 0;
	if (x->configured) send_configure(x, server.mode.w, server.mode.h);
}

static void toplevel_set_minimized(struct wl_client *c, struct wl_resource *r) {}

static const struct xdg_toplevel_interface toplevel_impl = {
	.destroy = toplevel_destroy_req,
	.set_parent = toplevel_set_parent,
	.set_title = toplevel_set_title,
	.set_app_id = toplevel_set_app_id,
	.show_window_menu = toplevel_show_menu,
	.move = toplevel_move,
	.resize = toplevel_resize,
	.set_max_size = toplevel_set_size,
	.set_min_size = toplevel_set_size,
	.set_maximized = toplevel_set_maximized,
	.unset_maximized = toplevel_unset,
	.set_fullscreen = toplevel_set_fullscreen,
	.unset_fullscreen = toplevel_unset,
	.set_minimized = toplevel_set_minimized,
};

static void role_gone(struct wl_resource *r) {
	struct xdgsurf *x = xdg_from(r);
	if (!x) return;
	x->role_res = NULL;
	x->mapped = false;
	wl_list_remove(&x->link);
	wl_list_init(&x->link);
	if (server.moving == x) server.moving = NULL;
	if (server.resizing == x) server.resizing = NULL;
	if (x->surface && server.kbd_focus == x->surface) seat_kbd_focus(NULL);
	// Popups of this one go too.
	struct xdgsurf *p;
	wl_list_for_each(p, &server.popups, link) if (p->parent == x) p->parent = NULL;
	if (x->role == XDG_TOPLEVEL && server.kbd_focus == NULL && !wl_list_empty(&server.toplevels)) {
		struct xdgsurf *top = wl_container_of(server.toplevels.prev, top, link);
		focus_toplevel(top);
	}
	schedule_repaint();
}

static void popup_destroy_req(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void popup_grab(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t serial) {}

static void popup_reposition(struct wl_client *c, struct wl_resource *r, struct wl_resource *pos, uint32_t token);

static const struct xdg_popup_interface popup_impl = {popup_destroy_req, popup_grab, popup_reposition};

// Positioners carry their fields in an xdgsurf-shaped scratch struct.
struct positioner {
	struct box anchor;
	int w, h, ox, oy;
	uint32_t anchor_edge, gravity, constraint;
};

static void pos_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void pos_set_size(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) {
	struct positioner *p = wl_resource_get_user_data(r);
	p->w = w, p->h = h;
}
static void pos_set_anchor_rect(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {
	struct positioner *p = wl_resource_get_user_data(r);
	p->anchor = (struct box){x, y, w, h};
}
static void pos_set_anchor(struct wl_client *c, struct wl_resource *r, uint32_t a) { ((struct positioner *)wl_resource_get_user_data(r))->anchor_edge = a; }
static void pos_set_gravity(struct wl_client *c, struct wl_resource *r, uint32_t g) { ((struct positioner *)wl_resource_get_user_data(r))->gravity = g; }
static void pos_set_constraint(struct wl_client *c, struct wl_resource *r, uint32_t v) { ((struct positioner *)wl_resource_get_user_data(r))->constraint = v; }
static void pos_set_offset(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y) {
	struct positioner *p = wl_resource_get_user_data(r);
	p->ox = x, p->oy = y;
}
static void pos_set_reactive(struct wl_client *c, struct wl_resource *r) {}
static void pos_set_parent_size(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) {}
static void pos_set_parent_configure(struct wl_client *c, struct wl_resource *r, uint32_t s) {}

static const struct xdg_positioner_interface pos_impl = {
	pos_destroy, pos_set_size, pos_set_anchor_rect, pos_set_anchor, pos_set_gravity, pos_set_constraint,
	pos_set_offset, pos_set_reactive, pos_set_parent_size, pos_set_parent_configure,
};

static void pos_gone(struct wl_resource *r) { free(wl_resource_get_user_data(r)); }

static void apply_positioner(struct xdgsurf *x, struct wl_resource *pos) {
	struct positioner *p = wl_resource_get_user_data(pos);
	x->anchor = p->anchor;
	x->pw = p->w;
	x->ph = p->h;
	x->ox = p->ox;
	x->oy = p->oy;
	x->panchor = p->anchor_edge;
	x->pgravity = p->gravity;
	x->pconstraint = p->constraint;
}

static void popup_reposition(struct wl_client *c, struct wl_resource *r, struct wl_resource *pos, uint32_t token) {
	struct xdgsurf *x = xdg_from(r);
	apply_positioner(x, pos);
	xdg_popup_send_repositioned(r, token);
	place_popup(x);
	send_configure(x, 0, 0);
}

static void xdgsurf_destroy_req(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void xdgsurf_get_toplevel(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct xdgsurf *x = xdg_from(r);
	x->role_res = wl_resource_create(c, &xdg_toplevel_interface, wl_resource_get_version(r), id);
	if (!x->role_res) {
		wl_client_post_no_memory(c);
		return;
	}
	x->role = XDG_TOPLEVEL;
	wl_resource_set_implementation(x->role_res, &toplevel_impl, x, role_gone);
	// Xwayland's root is the X11 desktop: it fills the output, under the
	// Wayland windows. It runs rootful but not -fullscreen, since a
	// fullscreen root keeps its first size and is only scaled; a windowed
	// one takes the size of each configure, so it follows output_resized.
	if (c == server.xwayland) {
		x->desktop = x->fullscreen = true;
		wl_list_insert(&server.toplevels, &x->link);
	} else
		wl_list_insert(server.toplevels.prev, &x->link);
}

static void xdgsurf_get_popup(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *parent, struct wl_resource *pos) {
	struct xdgsurf *x = xdg_from(r);
	x->role_res = wl_resource_create(c, &xdg_popup_interface, wl_resource_get_version(r), id);
	if (!x->role_res) {
		wl_client_post_no_memory(c);
		return;
	}
	x->role = XDG_POPUP;
	x->parent = parent ? xdg_from(parent) : NULL;
	apply_positioner(x, pos);
	wl_resource_set_implementation(x->role_res, &popup_impl, x, role_gone);
	wl_list_insert(server.popups.prev, &x->link);
}

static void xdgsurf_set_geometry(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h) {
	struct xdgsurf *xs = xdg_from(r);
	xs->pgeom = (struct box){x, y, w, h};
	xs->pgeom_set = true;
}

static void xdgsurf_ack(struct wl_client *c, struct wl_resource *r, uint32_t serial) {}

static const struct xdg_surface_interface xdgsurf_impl = {
	xdgsurf_destroy_req, xdgsurf_get_toplevel, xdgsurf_get_popup, xdgsurf_set_geometry, xdgsurf_ack,
};

static void xdgsurf_gone(struct wl_resource *r) {
	struct xdgsurf *x = xdg_from(r);
	if (x->role_res) {
		wl_resource_set_user_data(x->role_res, NULL);
		wl_list_remove(&x->link);
		if (server.moving == x) server.moving = NULL;
	}
	if (server.resizing == x) server.resizing = NULL;
	struct xdgsurf *p;
	wl_list_for_each(p, &server.popups, link) if (p->parent == x) p->parent = NULL;
	if (x->deco) wl_resource_set_user_data(x->deco, NULL);
	if (x->surface) {
		x->surface->xdg = NULL;
		x->surface->role = ROLE_NONE;
		if (server.kbd_focus == x->surface) seat_kbd_focus(NULL);
	}
	free(x->title);
	free(x->app_id);
	free(x);
	schedule_repaint();
}

static void wm_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void wm_create_positioner(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct positioner *p = calloc(1, sizeof *p);
	struct wl_resource *pr = wl_resource_create(c, &xdg_positioner_interface, wl_resource_get_version(r), id);
	if (!p || !pr) {
		free(p);
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(pr, &pos_impl, p, pos_gone);
}

static void wm_get_xdg_surface(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *sr) {
	struct surface *s = surface_from(sr);
	if (s->role != ROLE_NONE) {
		wl_resource_post_error(r, XDG_WM_BASE_ERROR_ROLE, "surface has another role");
		return;
	}
	struct xdgsurf *x = calloc(1, sizeof *x);
	x->res = wl_resource_create(c, &xdg_surface_interface, wl_resource_get_version(r), id);
	if (!x->res) {
		free(x);
		wl_client_post_no_memory(c);
		return;
	}
	x->surface = s;
	wl_list_init(&x->link);
	s->role = ROLE_XDG;
	s->xdg = x;
	wl_resource_set_implementation(x->res, &xdgsurf_impl, x, xdgsurf_gone);
}

static void wm_pong(struct wl_client *c, struct wl_resource *r, uint32_t serial) {}

static const struct xdg_wm_base_interface wm_impl = {wm_destroy, wm_create_positioner, wm_get_xdg_surface, wm_pong};

static void bind_wm(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &xdg_wm_base_interface, version, id);
	if (r) wl_resource_set_implementation(r, &wm_impl, NULL, NULL);
}

// ---- xdg-decoration: windows get h9wl's title bar unless they draw their own ----

static void deco_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void deco_set_mode(struct wl_client *c, struct wl_resource *r, uint32_t mode) {
	struct xdgsurf *x = wl_resource_get_user_data(r);
	if (!x) return;
	// A client that draws its own frame (Chromium, by default) gets its
	// way; any other mode, or none, is h9wl's title bar.
	bool ssd = mode != ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE;
	if (x->mapped && ssd != x->ssd && !x->fullscreen && !x->maximized) x->y += ssd ? TITLE_H : -TITLE_H;
	x->ssd = ssd;
	schedule_repaint();
	if (!x->configured) return;  // the initial configure answers it
	zxdg_toplevel_decoration_v1_send_configure(r, deco_mode(x));
	send_configure(x, 0, 0);
}

static void deco_unset_mode(struct wl_client *c, struct wl_resource *r) { deco_set_mode(c, r, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE); }

static const struct zxdg_toplevel_decoration_v1_interface deco_impl = {deco_destroy, deco_set_mode, deco_unset_mode};

static void deco_gone(struct wl_resource *r) {
	struct xdgsurf *x = wl_resource_get_user_data(r);
	if (x) {
		x->deco = NULL;
		x->ssd = false;
		schedule_repaint();
	}
}

static void decomgr_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void decomgr_get(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *tl) {
	struct xdgsurf *x = xdg_from(tl);
	struct wl_resource *d = wl_resource_create(c, &zxdg_toplevel_decoration_v1_interface, wl_resource_get_version(r), id);
	if (!d) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(d, &deco_impl, x, deco_gone);
	if (x) {
		x->deco = d;
		x->ssd = true;
	}
}

static const struct zxdg_decoration_manager_v1_interface decomgr_impl = {decomgr_destroy, decomgr_get};

static void bind_decomgr(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &zxdg_decoration_manager_v1_interface, version, id);
	if (r) wl_resource_set_implementation(r, &decomgr_impl, NULL, NULL);
}

// ---- wp_viewporter ----

static void vp_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void vp_set_source(struct wl_client *c, struct wl_resource *r, wl_fixed_t x, wl_fixed_t y, wl_fixed_t w, wl_fixed_t h) {
	struct surface *s = wl_resource_get_user_data(r);
	if (!s) return;
	if (x == wl_fixed_from_int(-1)) {
		s->pvp_src_set = false;
		return;
	}
	s->pvp_src_set = true;
	s->pvp_src[0] = wl_fixed_to_double(x);
	s->pvp_src[1] = wl_fixed_to_double(y);
	s->pvp_src[2] = wl_fixed_to_double(w);
	s->pvp_src[3] = wl_fixed_to_double(h);
}

static void vp_set_destination(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) {
	struct surface *s = wl_resource_get_user_data(r);
	if (!s) return;
	s->pvp_dst_set = w > 0 && h > 0;
	s->pvp_dst[0] = w;
	s->pvp_dst[1] = h;
}

static const struct wp_viewport_interface vp_impl = {vp_destroy, vp_set_source, vp_set_destination};

static void vp_gone(struct wl_resource *r) {
	struct surface *s = wl_resource_get_user_data(r);
	if (s) {
		s->viewport = NULL;
		s->pvp_src_set = s->pvp_dst_set = false;
	}
}

static void vporter_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void vporter_get(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *sr) {
	struct surface *s = surface_from(sr);
	struct wl_resource *v = wl_resource_create(c, &wp_viewport_interface, 1, id);
	if (!v) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(v, &vp_impl, s, vp_gone);
	s->viewport = v;
}

static const struct wp_viewporter_interface vporter_impl = {vporter_destroy, vporter_get};

static void bind_viewporter(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wp_viewporter_interface, version, id);
	if (r) wl_resource_set_implementation(r, &vporter_impl, NULL, NULL);
}

// ---- wp_presentation: feedback follows scanout's frame events ----

static void fb_gone(struct wl_resource *r) { wl_list_remove(wl_resource_get_link(r)); }

static void pres_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void pres_feedback(struct wl_client *c, struct wl_resource *r, struct wl_resource *sr, uint32_t id) {
	struct surface *s = surface_from(sr);
	struct wl_resource *fb = wl_resource_create(c, &wp_presentation_feedback_interface, 1, id);
	if (!fb) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(fb, NULL, NULL, fb_gone);
	wl_list_insert(s->presfb.prev, wl_resource_get_link(fb));
}

static const struct wp_presentation_interface pres_impl = {pres_destroy, pres_feedback};

static void bind_presentation(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wp_presentation_interface, version, id);
	if (!r) return;
	wl_resource_set_implementation(r, &pres_impl, NULL, NULL);
	wp_presentation_send_clock_id(r, CLOCK_MONOTONIC);
}

// ---- wl_output ----

static void output_release(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static const struct wl_output_interface output_impl = {output_release};

static void output_gone(struct wl_resource *r) { wl_list_remove(wl_resource_get_link(r)); }

// bound is true on a bind and false on a resize: wl_output's name and
// description are sent once, after binding, and Xwayland refuses a second
// name ("An output named 'h9' already exists") and so never resizes its
// root.
static void output_send(struct wl_resource *r, bool bound) {
	int v = wl_resource_get_version(r);
	// 96 dpi, as h9's window has no physical size to report.
	wl_output_send_geometry(r, 0, 0, server.mode.w * 254 / 960, server.mode.h * 254 / 960, WL_OUTPUT_SUBPIXEL_UNKNOWN, "h9", "window", WL_OUTPUT_TRANSFORM_NORMAL);
	wl_output_send_mode(r, WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED, server.mode.w, server.mode.h, 60000);
	if (v >= WL_OUTPUT_SCALE_SINCE_VERSION) wl_output_send_scale(r, server.mode.scale);
	if (bound && v >= WL_OUTPUT_NAME_SINCE_VERSION) wl_output_send_name(r, "h9");
	if (bound && v >= WL_OUTPUT_DESCRIPTION_SINCE_VERSION) wl_output_send_description(r, "h9's window");
	if (v >= WL_OUTPUT_DONE_SINCE_VERSION) wl_output_send_done(r);
}

static void bind_output(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wl_output_interface, version, id);
	if (!r) return;
	wl_resource_set_implementation(r, &output_impl, NULL, output_gone);
	wl_list_insert(&server.outputs, wl_resource_get_link(r));
	output_send(r, true);
}

void output_resized(int w, int h, int scale) {
	if (w == server.mode.w && h == server.mode.h && scale == server.mode.scale) return;
	server.mode = (struct output_mode){w, h, scale};
	render_resize(w, h);
	struct wl_resource *r;
	wl_resource_for_each(r, &server.outputs) output_send(r, false);
	// Fullscreen and maximized windows take the new size, and Xwayland's
	// root, a fullscreen window to h9wl, resizes the X screen to it.
	struct xdgsurf *x;
	wl_list_for_each(x, &server.toplevels, link) if (x->configured && (x->fullscreen || x->maximized)) send_configure(x, 0, 0);
	schedule_repaint();
}

// ---- compositing ----

static void draw_surface(struct surface *s, int x, int y, struct box *dmg) {
	struct rtex *tex = s && s->gbuf ? gpubuf_tex(s->gbuf) : s ? s->tex : NULL;
	if (!s || !s->mapped || !tex) return;
	struct box dst = {x, y, s->w, s->h};
	double src[4] = {0, 0, s->bw, s->bh};
	if (s->vp_src_set) {
		src[0] = s->vp_src[0] * s->scale;
		src[1] = s->vp_src[1] * s->scale;
		src[2] = s->vp_src[2] * s->scale;
		src[3] = s->vp_src[3] * s->scale;
	}
	static const float white[4] = {1, 1, 1, 1};
	render_quad(tex, dst, src, white, s->opaque_alpha);
	struct subsurf *ss;
	wl_list_for_each(ss, &s->subs, link) draw_surface(ss->surface, x + ss->x, y + ss->y, dmg);
}

static void fill(struct box b, const float col[4]) { render_quad(NULL, b, NULL, col, false); }

static void draw_cursor(void) {
	if (server.cursor_hidden) return;
	int x = (int)server.cx, y = (int)server.cy;
	if (server.cursor && server.cursor->mapped) {
		draw_surface(server.cursor, x - server.cursor_hx, y - server.cursor_hy, NULL);
		return;
	}
	// A small arrow, as rows of a staircase.
	for (int i = 0; i < 12; i++) {
		fill((struct box){x, y + i, i + 2, 1}, cursor_edge);
		if (i > 1 && i < 11) fill((struct box){x + 1, y + i, i - 1, 1}, cursor_col);
	}
}

static void repaint(void) {
	render_begin();
	struct xdgsurf *x;
	wl_list_for_each(x, &server.toplevels, link) {
		struct surface *s = x->surface;
		if (!x->mapped || !s) continue;
		int gx = x->geom_set ? x->geom.x : 0, gy = x->geom_set ? x->geom.y : 0;
		int gw = x->geom_set ? x->geom.w : s->w, gh = x->geom_set ? x->geom.h : s->h;
		if (x->ssd && !x->fullscreen) {
			fill((struct box){x->x - BORDER, x->y - TITLE_H, gw + 2 * BORDER, gh + TITLE_H + BORDER}, border_col);
			fill((struct box){x->x, x->y - TITLE_H + BORDER, gw, TITLE_H - BORDER}, server.kbd_focus == s ? bar_focus : bar_other);
		}
		draw_surface(s, x->x - gx, x->y - gy, NULL);
	}
	wl_list_for_each(x, &server.popups, link) {
		if (!x->mapped || !x->surface) continue;
		int gx = x->geom_set ? x->geom.x : 0, gy = x->geom_set ? x->geom.y : 0;
		draw_surface(x->surface, x->x - gx, x->y - gy, NULL);
	}
	draw_cursor();
	render_end((struct box){0, 0, server.mode.w, server.mode.h});
	server.frames++;
}

static int repaint_timer(void *data) {
	if (server.frame_pending) {
		// The last present hasn't shown yet; frame_done repaints.
		return 0;
	}
	if (!server.repaint_wanted) return 0;
	server.repaint_wanted = false;
	server.frame_pending = true;
	repaint();
	return 0;
}

void schedule_repaint(void) {
	if (server.repaint_wanted) return;
	server.repaint_wanted = true;
	if (!server.frame_pending) wl_event_source_timer_update(server.repaint_timer, 1);
}

// frame_done is called when the frame last presented has shown, at
// CLOCK_MONOTONIC time ns: frame callbacks and presentation feedback fire.
void frame_done(uint64_t ns) {
	server.frame_pending = false;
	if (!ns) ns = now_ns();
	uint32_t ms = (uint32_t)(ns / 1000000);
	struct surface *s;
	wl_list_for_each(s, &server.surfaces, link) {
		struct wl_resource *cb, *tmp;
		wl_resource_for_each_safe(cb, tmp, &s->frames) {
			wl_callback_send_done(cb, ms);
			wl_resource_destroy(cb);
		}
		wl_resource_for_each_safe(cb, tmp, &s->presfb) {
			struct wl_client *c = wl_resource_get_client(cb);
			struct wl_resource *out;
			wl_resource_for_each(out, &server.outputs) if (wl_resource_get_client(out) == c) wp_presentation_feedback_send_sync_output(cb, out);
			uint64_t sec = ns / 1000000000ull;
			wp_presentation_feedback_send_presented(cb, (uint32_t)(sec >> 32), (uint32_t)sec, (uint32_t)(ns % 1000000000ull), 16666667,
				(uint32_t)(server.frames >> 32), (uint32_t)server.frames, WP_PRESENTATION_FEEDBACK_KIND_VSYNC);
			wl_resource_destroy(cb);
		}
	}
	if (server.repaint_wanted) wl_event_source_timer_update(server.repaint_timer, 1);
}

void after_frame(void) { gpubuf_after_frame(); }

// ---- hit testing and focus ----

static struct surface *hit(struct surface *s, int x, int y, double px, double py, double *sx, double *sy) {
	if (!s || !s->mapped) return NULL;
	struct subsurf *ss;
	wl_list_for_each_reverse(ss, &s->subs, link) {
		struct surface *h = hit(ss->surface, x + ss->x, y + ss->y, px, py, sx, sy);
		if (h) return h;
	}
	if (px >= x && py >= y && px < x + s->w && py < y + s->h) {
		*sx = px - x;
		*sy = py - y;
		return s;
	}
	return NULL;
}

struct surface *surface_at(double px, double py, double *sx, double *sy) {
	struct xdgsurf *x;
	wl_list_for_each_reverse(x, &server.popups, link) {
		if (!x->mapped || !x->surface) continue;
		int gx = x->geom_set ? x->geom.x : 0, gy = x->geom_set ? x->geom.y : 0;
		struct surface *h = hit(x->surface, x->x - gx, x->y - gy, px, py, sx, sy);
		if (h) return h;
	}
	wl_list_for_each_reverse(x, &server.toplevels, link) {
		if (!x->mapped || !x->surface) continue;
		int gx = x->geom_set ? x->geom.x : 0, gy = x->geom_set ? x->geom.y : 0;
		struct surface *h = hit(x->surface, x->x - gx, x->y - gy, px, py, sx, sy);
		if (h) return h;
		int gw = x->geom_set ? x->geom.w : x->surface->w;
		if (x->ssd && px >= x->x && px < x->x + gw && py >= x->y - TITLE_H && py < x->y) {
			// The title bar: a press there moves the window.
			*sx = *sy = -1;
			return x->surface;
		}
	}
	return NULL;
}

void focus_toplevel(struct xdgsurf *x) {
	if (!x || !x->surface) return;
	if (x->role == XDG_TOPLEVEL && !x->desktop) {
		wl_list_remove(&x->link);
		wl_list_insert(server.toplevels.prev, &x->link);
	}
	struct surface *old = server.kbd_focus;
	seat_kbd_focus(x->surface);
	if (old && old != x->surface && old->xdg && old->xdg->mapped) send_configure(old->xdg, 0, 0);
	if (x->configured) send_configure(x, 0, 0);
	schedule_repaint();
}

// ---- main ----

// crashed reports where, for addr2line against the unstripped binary:
// the program counter less the executable's load address.
static void crashed(int sig, siginfo_t *si, void *uc) {
	ucontext_t *u = uc;
#if defined(__x86_64__)
	uintptr_t pc = (uintptr_t)u->uc_mcontext.gregs[REG_RIP];
#elif defined(__aarch64__)
	uintptr_t pc = (uintptr_t)u->uc_mcontext.pc;
#else
	uintptr_t pc = 0;
#endif
	extern char __executable_start;
	char buf[160];
	int n = snprintf(buf, sizeof buf, "h9wl: signal %d at %p, pc %#lx (offset %#lx)\n", sig, si->si_addr, (unsigned long)pc,
		(unsigned long)(pc - (uintptr_t)&__executable_start));
	if (write(2, buf, n) < 0) (void)0;
	_exit(128 + sig);
}

static void usage(void) {
	fprintf(stderr, "usage: h9wl [--size WxH] [--offscreen] [--dump FILE.ppm] [--socket NAME] [--xwayland] [-- PROGRAM ARGS...]\n");
	fprintf(stderr, "  with a program, h9wl exits when it does, with its status\n");
	exit(2);
}

static int on_signal(int sig, void *data) {
	wl_display_terminate(server.display);
	return 0;
}

static int on_render_fd(int fd, uint32_t mask, void *data) {
	render_poll();
	return 0;
}

// The program h9wl was started with: when it exits, so does h9wl.
static pid_t prog_pid = -1;
static int prog_status;

static int on_sigchld(int sig, void *data) {
	pid_t pid;
	int st;
	while ((pid = waitpid(-1, &st, WNOHANG)) > 0)
		if (pid == prog_pid) {
			prog_status = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
			wl_display_terminate(server.display);
		}
	return 0;
}

static int poll_timer(void *data) {
	static int n;
	if (getenv("H9WL_DEBUG") && ++n % 250 == 0) fprintf(stderr, "h9wl: tick %d, frames %llu, pending %d\n", n, (unsigned long long)server.frames, server.frame_pending);
	render_tick();
	wl_event_source_timer_update(server.poll_timer, 4);
	return 0;
}


int main(int argc, char **argv) {
	int w = 1024, h = 768;
	bool offscreen = false, xwayland = false;
	char **prog = NULL;
	server.socket = "wayland-0";
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--size") && i + 1 < argc) {
			if (sscanf(argv[++i], "%dx%d", &w, &h) != 2) usage();
		} else if (!strcmp(argv[i], "--offscreen")) {
			offscreen = true;
		} else if (!strcmp(argv[i], "--dump") && i + 1 < argc) {
			server.dump = argv[++i];
			offscreen = true;
		} else if (!strcmp(argv[i], "--socket") && i + 1 < argc) {
			server.socket = argv[++i];
		} else if (!strcmp(argv[i], "--xwayland")) {
			xwayland = true;
		} else if (!strcmp(argv[i], "--")) {
			prog = argv + i + 1;
			break;
		} else {
			usage();
		}
	}
	signal(SIGPIPE, SIG_IGN);
#if defined(__x86_64__)
	struct sigaction sa = {.sa_sigaction = crashed, .sa_flags = SA_SIGINFO};
	sigaction(SIGSEGV, &sa, NULL);
	sigaction(SIGBUS, &sa, NULL);
	sigaction(SIGILL, &sa, NULL);
#endif
	// The event loop takes these through signalfd, so every thread must
	// block them, and libwebgpu_h9 starts a thread in render_init.
	sigset_t sigs;
	sigemptyset(&sigs);
	sigaddset(&sigs, SIGCHLD);
	sigaddset(&sigs, SIGTERM);
	sigaddset(&sigs, SIGINT);
	pthread_sigmask(SIG_BLOCK, &sigs, NULL);

	wl_list_init(&server.surfaces);
	wl_list_init(&server.toplevels);
	wl_list_init(&server.popups);
	wl_list_init(&server.outputs);
	wl_list_init(&server.seats);
	server.mode = (struct output_mode){w, h, 1};
	server.cx = w / 2.0;
	server.cy = h / 2.0;

	server.display = wl_display_create();
	server.loop = wl_display_get_event_loop(server.display);

	// render_init claims scanout unless --offscreen, and then the screen's
	// size replaces --size by an output_resized from render_tick.
	if (render_init(w, h, !offscreen, server.dump) < 0) return 1;

	if (wl_display_add_socket(server.display, server.socket) < 0) {
		fprintf(stderr, "h9wl: can't listen on %s: %s (is XDG_RUNTIME_DIR set?)\n", server.socket, strerror(errno));
		return 1;
	}
	setenv("WAYLAND_DISPLAY", server.socket, 1);

	wl_display_init_shm(server.display);
	wl_display_add_shm_format(server.display, WL_SHM_FORMAT_ABGR8888);
	wl_display_add_shm_format(server.display, WL_SHM_FORMAT_XBGR8888);
	wl_global_create(server.display, &wl_compositor_interface, 6, NULL, bind_compositor);
	wl_global_create(server.display, &wl_subcompositor_interface, 1, NULL, bind_subcompositor);
	wl_global_create(server.display, &wl_output_interface, 4, NULL, bind_output);
	wl_global_create(server.display, &xdg_wm_base_interface, 5, NULL, bind_wm);
	wl_global_create(server.display, &zxdg_decoration_manager_v1_interface, 1, NULL, bind_decomgr);
	wl_global_create(server.display, &wp_viewporter_interface, 1, NULL, bind_viewporter);
	wl_global_create(server.display, &wp_presentation_interface, 1, NULL, bind_presentation);
	seat_init();
	data_init();
	gpubuf_init();

	server.repaint_timer = wl_event_loop_add_timer(server.loop, repaint_timer, NULL);
	server.poll_timer = wl_event_loop_add_timer(server.loop, poll_timer, NULL);
	wl_event_source_timer_update(server.poll_timer, 4);
	int rfd = render_poll_fd();
	if (rfd >= 0) wl_event_loop_add_fd(server.loop, rfd, WL_EVENT_READABLE, on_render_fd, NULL);
	wl_event_loop_add_signal(server.loop, SIGTERM, on_signal, NULL);
	wl_event_loop_add_signal(server.loop, SIGINT, on_signal, NULL);
	wl_event_loop_add_signal(server.loop, SIGCHLD, on_sigchld, NULL);

	input_init();
	if (xwayland) xwayland_init(":0");
	schedule_repaint();

	fprintf(stderr, "h9wl: listening on %s, %dx%d, %s\n", server.socket, server.mode.w, server.mode.h, server.scanout ? "scanout" : "offscreen");
	if (prog) {
		pid_t pid = prog_pid = fork();
		if (pid == 0) {
			sigset_t none;
			sigemptyset(&none);
			sigprocmask(SIG_SETMASK, &none, NULL);
			execvp(prog[0], prog);
			fprintf(stderr, "h9wl: %s: %s\n", prog[0], strerror(errno));
			_exit(127);
		}
	}
	wl_display_run(server.display);
	wl_display_destroy_clients(server.display);
	wl_display_destroy(server.display);
	return prog_status;
}
