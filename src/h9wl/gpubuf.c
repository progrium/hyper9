// h9_gpu_buffer_v1: wl_buffers of textures that programs export on their
// own GPU connections (design/wayland-compositor.md, gpu-sharing), shown
// with no copy. h9wl imports each token once, writes "begin" before
// showing the buffer, and "end" before releasing it: after the first frame
// that no longer uses it, when the surface has another buffer.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "h9wl.h"
#include "proto/h9-gpu-buffer-v1-protocol.h"

struct gpubuf {
	struct wl_resource *res;
	struct rtex *tex;
	struct surface *surf;  // the surface showing it, if any
	bool held;             // h9wl has access (between begin and end)
	bool releasing;
	bool opaque;           // bgrx8unorm or rgbx8unorm: alpha ignored
	struct wl_list link;   // releasing
};

static struct wl_list releasing;

static void buffer_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static const struct wl_buffer_interface buffer_impl = {buffer_destroy};

static void buffer_gone(struct wl_resource *r) {
	struct gpubuf *b = wl_resource_get_user_data(r);
	if (b->releasing) wl_list_remove(&b->link);
	if (b->held) rtex_end(b->tex);
	if (b->surf && b->surf->gbuf == b) {
		b->surf->gbuf = NULL;
		b->surf->mapped = false;
		schedule_repaint();
	}
	rtex_free(b->tex);
	free(b);
}

struct gpubuf *gpubuf_from(struct wl_resource *buffer) {
	if (!wl_resource_instance_of(buffer, &wl_buffer_interface, &buffer_impl)) return NULL;
	return wl_resource_get_user_data(buffer);
}

struct rtex *gpubuf_tex(struct gpubuf *b) { return b->tex; }
bool gpubuf_opaque(struct gpubuf *b) { return b->opaque; }

// gpubuf_take gets access to b for showing it; false if the program
// still has it (it didn't write "end" before committing).
bool gpubuf_take(struct gpubuf *b) {
	if (b->releasing) {
		// Committed again before its release went out: still h9wl's.
		wl_list_remove(&b->link);
		b->releasing = false;
	}
	if (!b->held) {
		if (rtex_begin(b->tex) < 0) return false;
		b->held = true;
	}
	return true;
}

// gpubuf_drop gives b back after the next frame.
void gpubuf_drop(struct gpubuf *b) {
	if (b->surf && b->surf->gbuf == b) b->surf->gbuf = NULL;
	b->surf = NULL;
	if (b->releasing) return;
	b->releasing = true;
	wl_list_insert(releasing.prev, &b->link);
}

void gpubuf_after_frame(void) {
	struct gpubuf *b, *t;
	wl_list_for_each_safe(b, t, &releasing, link) {
		wl_list_remove(&b->link);
		b->releasing = false;
		if (b->held) {
			rtex_end(b->tex);
			b->held = false;
		}
		wl_buffer_send_release(b->res);
	}
}

static void mgr_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void mgr_create_buffer(struct wl_client *c, struct wl_resource *r, uint32_t id, const char *token, int32_t w, int32_t h, uint32_t format) {
	if (format > (wl_resource_get_version(r) >= 2 ? H9_GPU_BUFFER_V1_FORMAT_RGBX8UNORM : H9_GPU_BUFFER_V1_FORMAT_RGBA8UNORM)) {
		wl_resource_post_error(r, H9_GPU_BUFFER_V1_ERROR_INVALID_FORMAT, "format %u", format);
		return;
	}
	if (w <= 0 || h <= 0) {
		wl_resource_post_error(r, H9_GPU_BUFFER_V1_ERROR_INVALID_SIZE, "size %dx%d", w, h);
		return;
	}
	bool rgba = format == H9_GPU_BUFFER_V1_FORMAT_RGBA8UNORM || format == H9_GPU_BUFFER_V1_FORMAT_RGBX8UNORM;
	struct rtex *tex = rtex_import(token, w, h, rgba);
	if (!tex) {
		wl_resource_post_error(r, H9_GPU_BUFFER_V1_ERROR_IMPORT_FAILED, "importing the texture failed");
		return;
	}
	struct gpubuf *b = calloc(1, sizeof *b);
	b->res = wl_resource_create(c, &wl_buffer_interface, 1, id);
	if (!b->res) {
		rtex_free(tex);
		free(b);
		wl_client_post_no_memory(c);
		return;
	}
	b->tex = tex;
	b->opaque = format >= H9_GPU_BUFFER_V1_FORMAT_BGRX8UNORM;
	wl_resource_set_implementation(b->res, &buffer_impl, b, buffer_gone);
}

static const struct h9_gpu_buffer_v1_interface mgr_impl = {mgr_destroy, mgr_create_buffer};

static void bind_mgr(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &h9_gpu_buffer_v1_interface, version, id);
	if (r) wl_resource_set_implementation(r, &mgr_impl, NULL, NULL);
}

void gpubuf_init(void) {
	wl_list_init(&releasing);
	// Only where the GPU is h9's, so textures can be shared.
	if (render_can_share()) wl_global_create(server.display, &h9_gpu_buffer_v1_interface, 2, NULL, bind_mgr);
}

void gpubuf_attach(struct gpubuf *b, struct surface *s) { b->surf = s; }
