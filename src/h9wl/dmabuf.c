// zwp_linux_dmabuf_v1 (version 3) for buffers of GBM's h9 backend
// (design/gpu-dmabuf.md). Spike: a "dmabuf" is a memfd whose header names
// a gpu-sharing token (h9_dmabuf.h), so a buffer is shown exactly like an
// h9_gpu_buffer_v1 one: imported once, begin before showing, end before
// release. Only single-plane 8-bit RGB formats with the linear modifier.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "h9wl.h"
#include "proto/linux-dmabuf-v1-protocol.h"
#include "../gpu/vulkan/dmabuf/h9_dmabuf.h"

static const uint32_t formats[] = {H9_DRM_ARGB8888, H9_DRM_XRGB8888, H9_DRM_ABGR8888, H9_DRM_XBGR8888};

struct params {
	int fd;
	uint32_t stride;
	bool used;
};

static void params_gone(struct wl_resource *r) {
	struct params *p = wl_resource_get_user_data(r);
	if (p->fd >= 0) close(p->fd);
	free(p);
}

static void params_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void params_add(struct wl_client *c, struct wl_resource *r, int32_t fd, uint32_t plane, uint32_t offset, uint32_t stride, uint32_t mod_hi, uint32_t mod_lo) {
	struct params *p = wl_resource_get_user_data(r);
	if (plane != 0) {
		close(fd);
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "plane %u: only one plane", plane);
		return;
	}
	if (p->fd >= 0) {
		close(fd);
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_SET, "plane 0 already set");
		return;
	}
	uint64_t mod = (uint64_t)mod_hi << 32 | mod_lo;
	if (offset != 0 || (mod != H9_DRM_MOD_LINEAR && mod != H9_DRM_MOD_INVALID)) {
		close(fd);
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "offset %u modifier %#llx", offset, (unsigned long long)mod);
		return;
	}
	p->fd = fd;
	p->stride = stride;
}

// import makes the buffer, or returns NULL having said why to the client.
static struct wl_resource *import(struct wl_client *c, struct wl_resource *r, uint32_t id, int32_t w, int32_t h, uint32_t format) {
	struct params *p = wl_resource_get_user_data(r);
	if (p->used) {
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params already used");
		return NULL;
	}
	p->used = true;
	if (p->fd < 0) {
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "no plane 0");
		return NULL;
	}
	struct h9_dmabuf d;
	int rgba = h9_dmabuf_rgba(format);
	if (h9_dmabuf_read(p->fd, &d) < 0 || d.fourcc != format || (int32_t)d.width != w || (int32_t)d.height != h || rgba < 0) {
		fprintf(stderr, "h9wl: dmabuf %dx%d %.4s is not an h9 one (or doesn't match it)\n", w, h, (char *)&format);
		return NULL;
	}
	struct rtex *tex = rtex_import(d.token, w, h, rgba);
	if (getenv("H9WL_DEBUG")) fprintf(stderr, "h9wl: dmabuf %dx%d %.4s %s: %s\n", w, h, (char *)&format, d.token, tex ? "imported" : "import failed");
	if (!tex) return NULL;
	return gpubuf_new(c, id, tex);
}

static void params_create(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h, uint32_t format, uint32_t flags) {
	struct wl_resource *b = import(c, r, 0, w, h, format);
	if (b) zwp_linux_buffer_params_v1_send_created(r, b);
	else if (wl_resource_get_client(r)) zwp_linux_buffer_params_v1_send_failed(r);
}

static void params_create_immed(struct wl_client *c, struct wl_resource *r, uint32_t id, int32_t w, int32_t h, uint32_t format, uint32_t flags) {
	if (!import(c, r, id, w, h, format))
		wl_resource_post_error(r, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER, "importing the dmabuf failed");
}

static const struct zwp_linux_buffer_params_v1_interface params_impl = {
	params_destroy, params_add, params_create, params_create_immed,
};

static void dmabuf_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static void dmabuf_create_params(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct params *p = calloc(1, sizeof *p);
	p->fd = -1;
	struct wl_resource *pr = wl_resource_create(c, &zwp_linux_buffer_params_v1_interface, wl_resource_get_version(r), id);
	if (!pr) {
		free(p);
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(pr, &params_impl, p, params_gone);
}

static const struct zwp_linux_dmabuf_v1_interface dmabuf_impl = {dmabuf_destroy, dmabuf_create_params};

static void bind_dmabuf(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &zwp_linux_dmabuf_v1_interface, version, id);
	if (!r) return;
	wl_resource_set_implementation(r, &dmabuf_impl, NULL, NULL);
	for (size_t i = 0; i < sizeof formats / sizeof formats[0]; i++) {
		zwp_linux_dmabuf_v1_send_format(r, formats[i]);
		if (version >= 3) zwp_linux_dmabuf_v1_send_modifier(r, formats[i], 0, (uint32_t)H9_DRM_MOD_LINEAR);
	}
}

void dmabuf_init(void) {
	// Only where the GPU is h9's, so textures can be shared.
	if (render_can_share()) wl_global_create(server.display, &zwp_linux_dmabuf_v1_interface, 3, NULL, bind_dmabuf);
}
