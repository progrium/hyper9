// Spike stand-in for the render node's DRM_IOCTL_VERSION (design/gpu-
// dmabuf.md): LD_PRELOAD it so drmGetVersion on a device that isn't DRM
// (the spike points Chromium's --render-node-override at /dev/null)
// answers "h9", as #G's render node will.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

// libdrm's drmVersion (xf86drm.h), whose layout is its stable ABI.
typedef struct {
	int version_major, version_minor, version_patchlevel;
	int name_len;
	char *name;
	int date_len;
	char *date;
	int desc_len;
	char *desc;
} drmVersion, *drmVersionPtr;

drmVersionPtr drmGetVersion(int fd) {
	static drmVersionPtr (*real)(int);
	if (!real) real = (drmVersionPtr(*)(int))dlsym(RTLD_NEXT, "drmGetVersion");
	drmVersionPtr v = real ? real(fd) : NULL;
	if (v) return v;
	v = calloc(1, sizeof *v);
	v->version_major = 1;
	v->name = strdup("h9");
	v->name_len = 2;
	v->date = strdup("20261205");
	v->date_len = 8;
	v->desc = strdup("h9 GPU (spike)");
	v->desc_len = strlen(v->desc);
	return v;
}
