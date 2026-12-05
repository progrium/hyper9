/*
 * The gpu-dmabuf spike's stand-in for a dmabuf: a memfd whose first bytes
 * name a gpu-sharing token (design/gpu-dmabuf.md). It passes between
 * processes like a dmabuf, so GBM (h9_gbm.so), the Vulkan driver, and
 * h9wl can use it where Linux has one, until the render node gives real
 * ones. Its size is the image's (stride times height), so size checks
 * pass, but its bytes aren't the pixels: a CPU map sees this header and
 * zeros.
 */
#ifndef H9_DMABUF_H
#define H9_DMABUF_H

#include <stdint.h>
#include <string.h>
#include <unistd.h>

#define H9_DMABUF_MAGIC "h9dmabuf"

struct h9_dmabuf {
	char magic[8];
	char token[72];    /* gpu-sharing's token, NUL-terminated */
	uint32_t width, height;
	uint32_t fourcc;   /* DRM_FORMAT_* */
	uint32_t stride;
};

/* Reads fd's header; 0, or -1 if fd isn't one. */
static inline int h9_dmabuf_read(int fd, struct h9_dmabuf *d) {
	if (pread(fd, d, sizeof *d, 0) != (ssize_t)sizeof *d) return -1;
	if (memcmp(d->magic, H9_DMABUF_MAGIC, 8) != 0) return -1;
	d->token[sizeof d->token - 1] = 0;
	return 0;
}

/* DRM fourccs, without drm_fourcc.h. */
#define H9_FOURCC(a, b, c, d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define H9_DRM_ARGB8888 H9_FOURCC('A', 'R', '2', '4')
#define H9_DRM_XRGB8888 H9_FOURCC('X', 'R', '2', '4')
#define H9_DRM_ABGR8888 H9_FOURCC('A', 'B', '2', '4')
#define H9_DRM_XBGR8888 H9_FOURCC('X', 'B', '2', '4')
#define H9_DRM_MOD_LINEAR 0ull
#define H9_DRM_MOD_INVALID 0x00ffffffffffffffull

/* The texture format gpu-sharing makes for a fourcc: 1 for rgba8unorm, 0
 * for bgra8unorm, -1 for one it can't. DRM's names are little-endian
 * words, so ARGB8888 is B, G, R, A in memory. */
static inline int h9_dmabuf_rgba(uint32_t fourcc) {
	switch (fourcc) {
	case H9_DRM_ARGB8888: case H9_DRM_XRGB8888: return 0;
	case H9_DRM_ABGR8888: case H9_DRM_XBGR8888: return 1;
	default: return -1;
	}
}

#endif
