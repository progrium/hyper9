/*
 * h9_gbm.so: a GBM backend for h9 guests (design/gpu-dmabuf.md, a spike).
 * libgbm loads it as /usr/lib/gbm/h9_gbm.so for a device whose driver is
 * named h9, or with GBM_BACKEND=h9 whatever the fd is. Its buffers are
 * gpu-sharing textures, made on a #G connection of its own and handed on
 * as h9_dmabuf memfds (h9_dmabuf.h), which the Vulkan driver and h9wl
 * import by their tokens.
 *
 * H9GBM_DEBUG=1 logs each call that makes, imports, or maps a buffer.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <gbm.h>
#include "gbm_backend_abi.h"

#include <webgpu/webgpu.h>
#include "h9gpu_client.h"

#include "h9_dmabuf.h"

struct h9_gbm_device {
	struct gbm_device base;
	pthread_mutex_t mu;
	WGPUInstance instance;
	WGPUDevice dev;
	uint32_t next_handle;
	/* Spike: the memory lives while the exporter's texture does, not while
	 * a dmabuf fd does, so a bo destroyed right after it's handed to the
	 * compositor would take its memory before the compositor imports it.
	 * The last few destroyed bos' textures are kept a while for that. */
	WGPUTexture late[16];
	unsigned nlate;
};

struct h9_bo {
	struct gbm_bo base;
	int fd;              /* the h9_dmabuf memfd */
	uint64_t modifier;
	WGPUTexture tex;     /* ours, if we made it: holds the memory */
};

static int debug = -1;

static void dbg(const char *fmt, ...) {
	if (debug < 0) debug = getenv("H9GBM_DEBUG") != NULL;
	if (!debug) return;
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "h9gbm: ");
	vfprintf(stderr, fmt, ap);
	fprintf(stderr, "\n");
	va_end(ap);
}

static void cb_adapter(WGPURequestAdapterStatus st, WGPUAdapter a, WGPUStringView m, void *u1, void *u2) {
	*(WGPUAdapter *)u1 = st == WGPURequestAdapterStatus_Success ? a : NULL;
	*(int *)u2 = 1;
}

static void cb_device(WGPURequestDeviceStatus st, WGPUDevice d, WGPUStringView m, void *u1, void *u2) {
	*(WGPUDevice *)u1 = st == WGPURequestDeviceStatus_Success ? d : NULL;
	*(int *)u2 = 1;
}

static void wait_for(WGPUInstance in, int *done) {
	while (!*done) {
		wgpuInstanceProcessEvents(in);
		if (!*done) sched_yield();
	}
}

/* The #G connection, made at the first buffer, so a process that only
 * imports never opens one. Under mu. */
static int connect_gpu(struct h9_gbm_device *g) {
	if (g->dev) return 0;
	g->instance = wgpuCreateInstance(NULL);
	if (!g->instance) return -1;
	WGPUAdapter a = NULL;
	int done = 0;
	WGPURequestAdapterOptions o = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
	wgpuInstanceRequestAdapter(g->instance, &o,
		(WGPURequestAdapterCallbackInfo){.mode = WGPUCallbackMode_AllowProcessEvents, .callback = cb_adapter, .userdata1 = &a, .userdata2 = &done});
	wait_for(g->instance, &done);
	if (!a) return -1;
	done = 0;
	WGPUDeviceDescriptor dd = WGPU_DEVICE_DESCRIPTOR_INIT;
	wgpuAdapterRequestDevice(a, &dd,
		(WGPURequestDeviceCallbackInfo){.mode = WGPUCallbackMode_AllowProcessEvents, .callback = cb_device, .userdata1 = &g->dev, .userdata2 = &done});
	wait_for(g->instance, &done);
	wgpuAdapterRelease(a);
	return g->dev ? 0 : -1;
}

static int supported(uint32_t format) { return h9_dmabuf_rgba(format) >= 0; }

static int dev_is_format_supported(struct gbm_device *gbm, uint32_t format, uint32_t usage) {
	return supported(format);
}

static int dev_plane_count(struct gbm_device *gbm, uint32_t format, uint64_t modifier) {
	if (!supported(format)) return -1;
	if (modifier != H9_DRM_MOD_LINEAR && modifier != H9_DRM_MOD_INVALID) return -1;
	return 1;
}

static struct h9_bo *bo_new(struct gbm_device *gbm, uint32_t w, uint32_t h, uint32_t format, int fd) {
	struct h9_gbm_device *g = (struct h9_gbm_device *)gbm;
	struct h9_bo *bo = calloc(1, sizeof *bo);
	if (!bo) return NULL;
	bo->base.gbm = gbm;
	bo->base.v0.width = w;
	bo->base.v0.height = h;
	bo->base.v0.format = format;
	bo->base.v0.stride = w * 4;
	pthread_mutex_lock(&g->mu);
	bo->base.v0.handle.u32 = ++g->next_handle;
	pthread_mutex_unlock(&g->mu);
	bo->fd = fd;
	bo->modifier = H9_DRM_MOD_LINEAR;
	return bo;
}

static struct gbm_bo *bo_create(struct gbm_device *gbm, uint32_t w, uint32_t h, uint32_t format, uint32_t usage,
				const uint64_t *mods, const unsigned int count) {
	struct h9_gbm_device *g = (struct h9_gbm_device *)gbm;
	int rgba = h9_dmabuf_rgba(format);
	dbg("create %ux%u %.4s usage %#x, %u modifiers", w, h, (char *)&format, usage, count);
	if (rgba < 0 || w == 0 || h == 0) {
		errno = EINVAL;
		return NULL;
	}
	if (count > 0) {
		int ok = 0;
		for (unsigned i = 0; i < count; i++)
			if (mods[i] == H9_DRM_MOD_LINEAR || mods[i] == H9_DRM_MOD_INVALID) ok = 1;
		if (!ok) {
			errno = EINVAL;
			return NULL;
		}
	}
	pthread_mutex_lock(&g->mu);
	if (connect_gpu(g) < 0) {
		pthread_mutex_unlock(&g->mu);
		dbg("no GPU device");
		errno = ENODEV;
		return NULL;
	}
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopySrc |
		   WGPUTextureUsage_CopyDst;
	td.size = (WGPUExtent3D){w, h, 1};
	td.format = rgba ? WGPUTextureFormat_RGBA8Unorm : WGPUTextureFormat_BGRA8Unorm;
	uint32_t hd[4];
	WGPUTexture tex = h9gpuReserveTexture(g->dev, &td, hd);
	char cmd[160], token[128] = "";
	snprintf(cmd, sizeof cmd, "export %u %u %u %u %u %u %s", hd[0], hd[1], hd[2], hd[3], w, h,
		 rgba ? "rgba8unorm" : "bgra8unorm");
	int rc = h9gpuCtl(g->instance, cmd, token, sizeof token);
	if (rc == 0) {
		/* Made in use by us: hand it on at once, since whoever draws
		 * into it next begins it on their own connection. */
		snprintf(cmd, sizeof cmd, "end %u %u", hd[0], hd[1]);
		rc = h9gpuCtl(g->instance, cmd, NULL, 0);
	}
	pthread_mutex_unlock(&g->mu);
	if (rc < 0) {
		dbg("export failed: %s", strerror(errno));
		wgpuTextureRelease(tex);
		return NULL;
	}
	int fd = memfd_create("h9dmabuf", MFD_CLOEXEC);
	struct h9_dmabuf d = {.width = w, .height = h, .fourcc = format, .stride = w * 4};
	memcpy(d.magic, H9_DMABUF_MAGIC, 8);
	snprintf(d.token, sizeof d.token, "%s", token);
	if (fd < 0 || ftruncate(fd, (off_t)w * h * 4 > (off_t)sizeof d ? (off_t)w * h * 4 : (off_t)sizeof d) < 0 ||
	    pwrite(fd, &d, sizeof d, 0) != (ssize_t)sizeof d) {
		if (fd >= 0) close(fd);
		wgpuTextureRelease(tex);
		return NULL;
	}
	struct h9_bo *bo = bo_new(gbm, w, h, format, fd);
	if (!bo) {
		close(fd);
		wgpuTextureRelease(tex);
		return NULL;
	}
	bo->tex = tex;
	dbg("made %s", d.token);
	return &bo->base;
}

static struct gbm_bo *bo_import(struct gbm_device *gbm, uint32_t type, void *buffer, uint32_t usage) {
	int fd = -1;
	uint64_t mod = H9_DRM_MOD_LINEAR;
	if (type == GBM_BO_IMPORT_FD) {
		struct gbm_import_fd_data *d = buffer;
		fd = d->fd;
	} else if (type == GBM_BO_IMPORT_FD_MODIFIER) {
		struct gbm_import_fd_modifier_data *d = buffer;
		if (d->num_fds != 1) {
			errno = EINVAL;
			return NULL;
		}
		fd = d->fds[0];
		mod = d->modifier;
	} else {
		dbg("import of type %#x refused", type);
		errno = EINVAL;
		return NULL;
	}
	struct h9_dmabuf d;
	if (h9_dmabuf_read(fd, &d) < 0) {
		dbg("import of fd %d: not an h9 dmabuf", fd);
		errno = EINVAL;
		return NULL;
	}
	int own = fcntl(fd, F_DUPFD_CLOEXEC, 0);
	struct h9_bo *bo = bo_new(gbm, d.width, d.height, d.fourcc, own);
	if (!bo) {
		close(own);
		return NULL;
	}
	bo->modifier = mod == H9_DRM_MOD_INVALID ? H9_DRM_MOD_LINEAR : mod;
	dbg("imported %s", d.token);
	return &bo->base;
}

static void *bo_map(struct gbm_bo *b, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t flags,
		    uint32_t *stride, void **map_data) {
	/* An open issue the spike measures: who maps, and how often. */
	fprintf(stderr, "h9gbm: gbm_bo_map %ux%u at %u,%u flags %#x refused (no CPU access yet)\n", w, h, x, y, flags);
	errno = ENOSYS;
	return NULL;
}

static void bo_unmap(struct gbm_bo *b, void *map_data) {}

static int bo_write(struct gbm_bo *b, const void *buf, size_t n) {
	errno = ENOSYS;
	return -1;
}

static int bo_get_fd(struct gbm_bo *b) { return fcntl(((struct h9_bo *)b)->fd, F_DUPFD_CLOEXEC, 0); }
static int bo_get_planes(struct gbm_bo *b) { return 1; }

static union gbm_bo_handle bo_get_handle(struct gbm_bo *b, int plane) { return b->v0.handle; }

static int bo_get_plane_fd(struct gbm_bo *b, int plane) {
	if (plane != 0) {
		errno = EINVAL;
		return -1;
	}
	return bo_get_fd(b);
}

static uint32_t bo_get_stride(struct gbm_bo *b, int plane) { return plane == 0 ? b->v0.stride : 0; }
static uint32_t bo_get_offset(struct gbm_bo *b, int plane) { return 0; }
static uint64_t bo_get_modifier(struct gbm_bo *b) { return ((struct h9_bo *)b)->modifier; }

static void bo_destroy(struct gbm_bo *b) {
	struct h9_bo *bo = (struct h9_bo *)b;
	if (b->v0.destroy_user_data) b->v0.destroy_user_data(b, b->v0.user_data);
	if (bo->tex) {
		struct h9_gbm_device *g = (struct h9_gbm_device *)b->gbm;
		struct h9_dmabuf d;
		if (h9_dmabuf_read(bo->fd, &d) == 0) dbg("destroy %s", d.token);
		pthread_mutex_lock(&g->mu);
		WGPUTexture old = g->late[g->nlate % 16];
		g->late[g->nlate++ % 16] = bo->tex;
		if (old) wgpuTextureRelease(old);
		pthread_mutex_unlock(&g->mu);
	}
	close(bo->fd);
	free(bo);
}

static struct gbm_surface *surface_create(struct gbm_device *gbm, uint32_t w, uint32_t h, uint32_t format,
					  uint32_t flags, const uint64_t *mods, const unsigned count) {
	dbg("gbm_surface_create refused");
	errno = ENOSYS;
	return NULL;
}

static void dev_destroy(struct gbm_device *gbm) {
	struct h9_gbm_device *g = (struct h9_gbm_device *)gbm;
	if (g->dev) wgpuDeviceRelease(g->dev);
	if (g->instance) wgpuInstanceRelease(g->instance);
	pthread_mutex_destroy(&g->mu);
	free(g);
}

static struct gbm_device *create_device(int fd, uint32_t version) {
	struct h9_gbm_device *g = calloc(1, sizeof *g);
	if (!g) return NULL;
	pthread_mutex_init(&g->mu, NULL);
	struct gbm_device_v0 *v = &g->base.v0;
	v->backend_version = version;
	v->fd = fd;
	v->name = "h9";
	v->destroy = dev_destroy;
	v->is_format_supported = dev_is_format_supported;
	v->get_format_modifier_plane_count = dev_plane_count;
	v->bo_create = bo_create;
	v->bo_import = bo_import;
	v->bo_map = bo_map;
	v->bo_unmap = bo_unmap;
	v->bo_write = bo_write;
	v->bo_get_fd = bo_get_fd;
	v->bo_get_planes = bo_get_planes;
	v->bo_get_handle = bo_get_handle;
	v->bo_get_plane_fd = bo_get_plane_fd;
	v->bo_get_stride = bo_get_stride;
	v->bo_get_offset = bo_get_offset;
	v->bo_get_modifier = bo_get_modifier;
	v->bo_destroy = bo_destroy;
	v->surface_create = surface_create;
	dbg("device on fd %d", fd);
	return &g->base;
}

static const struct gbm_backend backend = {
	.v0 = {.backend_version = GBM_BACKEND_ABI_VERSION, .backend_name = "h9", .create_device = create_device},
};

__attribute__((visibility("default"))) const struct gbm_backend *gbmint_get_backend(const struct gbm_core *core) {
	return &backend;
}
