// h9wl's renderer: textured quads with webgpu.h (design/wayland-compositor.md).
//
// The same code runs on Dawn natively (a host, for development) and on
// libwebgpu_h9 in a guest, where every call goes over #G to the host's GPU.
// Each surface has a texture its wl_shm buffers are uploaded into; a frame
// is one render pass drawing every visible surface as a quad, into scanout's
// ring (gpu-screen) or into an offscreen texture that --dump writes out.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <webgpu/webgpu.h>

#include "h9wl.h"

// libwebgpu_h9's extensions (src/gpu/client/h9gpu_client.h). They're weak:
// on Dawn natively they're absent, and h9wl renders offscreen.
extern int h9gpuCtl(WGPUInstance, const char *cmd, char *reply, size_t n) __attribute__((weak));
extern int h9gpuOpen(WGPUInstance, const char *name, int flags) __attribute__((weak));
extern WGPUTexture h9gpuReserveTexture(WGPUDevice, const WGPUTextureDescriptor *, uint32_t handle[4]) __attribute__((weak));

enum { MAXDRAWS = 4096, SLOT = 256, RING = 3 };

struct rtex {
	WGPUTexture tex;
	WGPUTextureView view;
	WGPUBindGroup bg;
	int w, h;
	bool rgba;
	bool shared;  // imported from another connection (gpu-sharing)
	uint32_t handle[4];
};

struct uniforms {
	float rect[4];   // x, y, w, h in output pixels
	float out[4];    // output w, h
	float color[4];  // multiplier, premultiplied
	float uv[4];     // u, v, du, dv
	float flags[4];  // x: ignore alpha
};

struct draw {
	struct rtex *t;
};

static struct {
	WGPUInstance instance;
	WGPUDevice device;
	WGPUQueue queue;
	WGPURenderPipeline pipeline;
	WGPUBindGroupLayout bgl;
	WGPUSampler sampler;
	WGPUBuffer ubuf;
	struct rtex *white;
	struct uniforms *u;  // MAXDRAWS slots of SLOT bytes
	struct draw draws[MAXDRAWS];
	int ndraws;
	int w, h;
	WGPUTextureFormat format;

	// Offscreen.
	WGPUTexture off;
	WGPUTextureView offview;
	WGPUBuffer readback;
	bool mapping, missed;
	const char *dump;

	// Scanout.
	bool scanout;
	int scanfd;
	int evpipe[2];
	WGPUTexture ring[RING];
	WGPUTextureView ringview[RING];
	int nring, cur;
	int rw, rh;  // the ring's size
	uint32_t devid[2];
	bool claimed;
} R = {.scanfd = -1, .evpipe = {-1, -1}};

static const char shader[] =
	"struct U { rect: vec4f, out: vec4f, color: vec4f, uv: vec4f, flags: vec4f };\n"
	"@group(0) @binding(0) var<uniform> u: U;\n"
	"@group(0) @binding(1) var t: texture_2d<f32>;\n"
	"@group(0) @binding(2) var s: sampler;\n"
	"struct V { @builtin(position) p: vec4f, @location(0) uv: vec2f };\n"
	"@vertex fn vs(@builtin(vertex_index) i: u32) -> V {\n"
	"  let c = vec2f(f32(i & 1u), f32(i >> 1u));\n"
	"  let px = u.rect.xy + c * u.rect.zw;\n"
	"  var o: V;\n"
	"  o.p = vec4f(px.x / u.out.x * 2.0 - 1.0, 1.0 - px.y / u.out.y * 2.0, 0.0, 1.0);\n"
	"  o.uv = u.uv.xy + c * u.uv.zw;\n"
	"  return o;\n"
	"}\n"
	"@fragment fn fs(v: V) -> @location(0) vec4f {\n"
	"  var c = textureSample(t, s, v.uv);\n"
	"  if (u.flags.x > 0.5) { c.a = 1.0; }\n"
	"  return c * u.color;\n"
	"}\n";

static WGPUStringView sv(const char *s) { return (WGPUStringView){s, WGPU_STRLEN}; }

static void die(const char *what, WGPUStringView msg) {
	fprintf(stderr, "h9wl: %s: %.*s\n", what, msg.data ? (int)(msg.length == WGPU_STRLEN ? strlen(msg.data) : msg.length) : 0, msg.data ? msg.data : "");
	exit(1);
}

static void wait(WGPUFuture f, const char *what) {
	WGPUFutureWaitInfo w = {f, 0};
	WGPUWaitStatus st = wgpuInstanceWaitAny(R.instance, 1, &w, 10ull * 1000 * 1000 * 1000);
	if (st != WGPUWaitStatus_Success || !w.completed) {
		fprintf(stderr, "h9wl: waiting for %s: status %d\n", what, (int)st);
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

static void on_error(WGPUDevice const *d, WGPUErrorType t, WGPUStringView msg, void *u1, void *u2) {
	// A validation error is a bug in h9wl; keep going, as a frame may be lost.
	fprintf(stderr, "h9wl: GPU error %d: %.*s\n", (int)t, (int)(msg.length == WGPU_STRLEN ? strlen(msg.data) : msg.length), msg.data);
}

static void on_lost(WGPUDevice const *d, WGPUDeviceLostReason r, WGPUStringView msg, void *u1, void *u2) {
	if (r != WGPUDeviceLostReason_Destroyed && r != WGPUDeviceLostReason_CallbackCancelled) die("device lost", msg);
}

static void rtex_bind(struct rtex *t);
static int ctl(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

struct rtex *rtex_new(int w, int h, bool rgba) {
	struct rtex *t = calloc(1, sizeof *t);
	t->w = w;
	t->h = h;
	t->rgba = rgba;
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopyDst;
	td.size = (WGPUExtent3D){w, h, 1};
	td.format = rgba ? WGPUTextureFormat_RGBA8Unorm : WGPUTextureFormat_BGRA8Unorm;
	t->tex = wgpuDeviceCreateTexture(R.device, &td);
	rtex_bind(t);
	return t;
}

bool render_can_share(void) { return h9gpuCtl && h9gpuReserveTexture; }

// rtex_import makes a texture of the one another connection exported with
// token (gpu-sharing's "import"). h9wl has access to it only between
// rtex_begin and rtex_end.
struct rtex *rtex_import(const char *token, int w, int h, bool rgba) {
	if (!render_can_share()) return NULL;
	struct rtex *t = calloc(1, sizeof *t);
	t->w = w;
	t->h = h;
	t->rgba = rgba;
	t->shared = true;
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding;
	td.size = (WGPUExtent3D){w, h, 1};
	td.format = rgba ? WGPUTextureFormat_RGBA8Unorm : WGPUTextureFormat_BGRA8Unorm;
	t->tex = h9gpuReserveTexture(R.device, &td, t->handle);
	if (!t->tex || ctl("import %s %u %u %u %u", token, t->handle[0], t->handle[1], t->handle[2], t->handle[3]) < 0) {
		if (t->tex) wgpuTextureRelease(t->tex);
		free(t);
		return NULL;
	}
	rtex_bind(t);
	return t;
}

int rtex_begin(struct rtex *t) { return ctl("begin %u %u", t->handle[0], t->handle[1]); }
int rtex_end(struct rtex *t) { return ctl("end %u %u", t->handle[0], t->handle[1]); }

static void rtex_bind(struct rtex *t) {
	t->view = wgpuTextureCreateView(t->tex, NULL);
	WGPUBindGroupEntry e[3] = {WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT};
	e[0].binding = 0;
	e[0].buffer = R.ubuf;
	e[0].size = sizeof(struct uniforms);
	e[1].binding = 1;
	e[1].textureView = t->view;
	e[2].binding = 2;
	e[2].sampler = R.sampler;
	WGPUBindGroupDescriptor bd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
	bd.layout = R.bgl;
	bd.entryCount = 3;
	bd.entries = e;
	t->bg = wgpuDeviceCreateBindGroup(R.device, &bd);
}

void rtex_free(struct rtex *t) {
	if (!t) return;
	// A frame being drawn may still name it.
	for (int i = 0; i < R.ndraws; i++)
		if (R.draws[i].t == t) R.draws[i].t = NULL;
	wgpuBindGroupRelease(t->bg);
	wgpuTextureViewRelease(t->view);
	if (!t->shared) wgpuTextureDestroy(t->tex);
	wgpuTextureRelease(t->tex);
	free(t);
}

int rtex_w(struct rtex *t) { return t->w; }
int rtex_h(struct rtex *t) { return t->h; }
bool rtex_rgba(struct rtex *t) { return t->rgba; }

void rtex_upload(struct rtex *t, const void *data, int stride, struct box b) {
	WGPUTexelCopyTextureInfo dst = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
	dst.texture = t->tex;
	dst.origin = (WGPUOrigin3D){b.x, b.y, 0};
	WGPUTexelCopyBufferLayout l = WGPU_TEXEL_COPY_BUFFER_LAYOUT_INIT;
	l.bytesPerRow = stride;
	l.rowsPerImage = b.h;
	WGPUExtent3D ext = {b.w, b.h, 1};
	size_t size = (size_t)stride * (b.h - 1) + (size_t)b.w * 4;
	wgpuQueueWriteTexture(R.queue, &dst, data, size, &l, &ext);
}

static void make_offscreen(void) {
	if (R.offview) wgpuTextureViewRelease(R.offview);
	if (R.off) {
		wgpuTextureDestroy(R.off);
		wgpuTextureRelease(R.off);
	}
	if (R.readback) {
		wgpuBufferDestroy(R.readback);
		wgpuBufferRelease(R.readback);
		R.readback = NULL;
	}
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc;
	td.size = (WGPUExtent3D){R.w, R.h, 1};
	td.format = R.format;
	R.off = wgpuDeviceCreateTexture(R.device, &td);
	R.offview = wgpuTextureCreateView(R.off, NULL);
	if (R.dump) {
		WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
		bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
		bd.size = (uint64_t)((R.w * 4 + 255) & ~255) * R.h;
		R.readback = wgpuDeviceCreateBuffer(R.device, &bd);
	}
}

// ---- scanout ----

// The scanout reader: N/scanout's reads block until there are events, so a
// thread reads them and passes each line to the event loop through a pipe.
static void *scan_reader(void *arg) {
	char buf[4096];
	for (;;) {
		ssize_t n = read(R.scanfd, buf, sizeof buf);
		if (n < 0 && errno == EINTR) continue;
		if (n <= 0) {
			fprintf(stderr, "h9wl: reading scanout events: %s\n", n < 0 ? strerror(errno) : "end of file");
			exit(1);
		}
		if (write(R.evpipe[1], buf, n) != n) exit(1);
	}
	return NULL;
}

static int ctl(const char *fmt, ...) {
	char cmd[512];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(cmd, sizeof cmd, fmt, ap);
	va_end(ap);
	if (h9gpuCtl(R.instance, cmd, NULL, 0) < 0) {
		fprintf(stderr, "h9wl: \"%s\": %s\n", cmd, strerror(errno));
		return -1;
	}
	return 0;
}

static void make_ring(int w, int h) {
	for (int i = 0; i < R.nring; i++) {
		wgpuTextureViewRelease(R.ringview[i]);
		wgpuTextureRelease(R.ring[i]);
	}
	R.nring = 0;
	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopyDst;
	td.size = (WGPUExtent3D){w, h, 1};
	td.format = R.format;
	uint32_t hs[RING][4];
	for (int i = 0; i < RING; i++) {
		R.ring[i] = h9gpuReserveTexture(R.device, &td, hs[i]);
		if (!R.ring[i]) {
			fprintf(stderr, "h9wl: reserving a ring texture failed\n");
			exit(1);
		}
	}
	if (ctl("ring %d bgra8unorm %u %u", RING, hs[0][2], hs[0][3]) < 0) exit(1);
	for (int i = 0; i < RING; i++) {
		if (ctl("slot %d %u %u", i, hs[i][0], hs[i][1]) < 0) exit(1);
		R.ringview[i] = wgpuTextureCreateView(R.ring[i], NULL);
	}
	R.nring = RING;
	R.cur = 0;
	R.rw = w;
	R.rh = h;
}

static char evbuf[8192];
static size_t evlen;

static void scan_event(char *line) {
	if (getenv("H9WL_DEBUG")) fprintf(stderr, "h9wl: scanout: %s\n", line);
	int w, h, s;
	unsigned long long seq, ns;
	if (sscanf(line, "size %d %d %d", &w, &h, &s) == 3) {
		R.w = w;
		R.h = h;
		make_ring(w, h);
		output_resized(w, h, s > 0 ? s : 1);
		schedule_repaint();
	} else if (sscanf(line, "frame %llu %llu", &seq, &ns) == 2) {
		frame_done(0);
	} else {
		fprintf(stderr, "h9wl: scanout event: %s\n", line);
	}
}

int render_poll_fd(void) { return R.evpipe[0]; }

void render_poll(void) {
	ssize_t n = read(R.evpipe[0], evbuf + evlen, sizeof evbuf - 1 - evlen);
	if (n <= 0) return;
	evlen += n;
	char *p = evbuf, *nl;
	while ((nl = memchr(p, '\n', evbuf + evlen - p))) {
		*nl = 0;
		scan_event(p);
		p = nl + 1;
	}
	evlen -= p - evbuf;
	memmove(evbuf, p, evlen);
	if (evlen == sizeof evbuf - 1) evlen = 0;
}

void render_tick(void) { wgpuInstanceProcessEvents(R.instance); }

static int claim_scanout(void) {
	if (!h9gpuOpen || !h9gpuCtl || !h9gpuReserveTexture) {
		fprintf(stderr, "h9wl: this webgpu.h has no scanout (it isn't libwebgpu_h9); use --offscreen\n");
		return -1;
	}
	R.scanfd = h9gpuOpen(R.instance, "scanout", O_RDONLY);
	if (R.scanfd < 0) {
		fprintf(stderr, "h9wl: claiming scanout: %s (is the machine run with --gfx and --gpu?)\n", strerror(errno));
		return -1;
	}
	if (pipe2(R.evpipe, O_CLOEXEC | O_NONBLOCK) < 0) return -1;
	pthread_t t;
	pthread_create(&t, NULL, scan_reader, NULL);
	pthread_detach(t);
	R.scanout = true;
	server.scanout = true;
	return 0;
}

// ---- frames ----

int render_init(int w, int h, bool scanout, const char *dump) {
	WGPUInstanceFeatureName feat = WGPUInstanceFeatureName_TimedWaitAny;
	WGPUInstanceDescriptor idesc = WGPU_INSTANCE_DESCRIPTOR_INIT;
	idesc.requiredFeatureCount = 1;
	idesc.requiredFeatures = &feat;
	R.instance = wgpuCreateInstance(&idesc);
	if (!R.instance) {
		fprintf(stderr, "h9wl: wgpuCreateInstance failed\n");
		return -1;
	}
	WGPUAdapter adapter = NULL;
	WGPURequestAdapterCallbackInfo acb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
	acb.mode = WGPUCallbackMode_WaitAnyOnly;
	acb.callback = on_adapter;
	acb.userdata1 = &adapter;
	wait(wgpuInstanceRequestAdapter(R.instance, NULL, acb), "the adapter");
	WGPUDeviceDescriptor ddesc = WGPU_DEVICE_DESCRIPTOR_INIT;
	ddesc.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous;
	ddesc.deviceLostCallbackInfo.callback = on_lost;
	ddesc.uncapturedErrorCallbackInfo.callback = on_error;
	WGPURequestDeviceCallbackInfo dcb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
	dcb.mode = WGPUCallbackMode_WaitAnyOnly;
	dcb.callback = on_device;
	dcb.userdata1 = &R.device;
	wait(wgpuAdapterRequestDevice(adapter, &ddesc, dcb), "the device");
	R.queue = wgpuDeviceGetQueue(R.device);
	R.format = WGPUTextureFormat_BGRA8Unorm;
	R.w = w;
	R.h = h;
	R.dump = dump;

	WGPUShaderSourceWGSL wgsl = WGPU_SHADER_SOURCE_WGSL_INIT;
	wgsl.code = sv(shader);
	WGPUShaderModuleDescriptor smd = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
	smd.nextInChain = &wgsl.chain;
	WGPUShaderModule sm = wgpuDeviceCreateShaderModule(R.device, &smd);

	WGPUBindGroupLayoutEntry le[3] = {WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT, WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT, WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT};
	le[0].binding = 0;
	le[0].visibility = WGPUShaderStage_Vertex | WGPUShaderStage_Fragment;
	le[0].buffer.type = WGPUBufferBindingType_Uniform;
	le[0].buffer.hasDynamicOffset = true;
	le[0].buffer.minBindingSize = sizeof(struct uniforms);
	le[1].binding = 1;
	le[1].visibility = WGPUShaderStage_Fragment;
	le[1].texture.sampleType = WGPUTextureSampleType_Float;
	le[1].texture.viewDimension = WGPUTextureViewDimension_2D;
	le[2].binding = 2;
	le[2].visibility = WGPUShaderStage_Fragment;
	le[2].sampler.type = WGPUSamplerBindingType_Filtering;
	WGPUBindGroupLayoutDescriptor bgld = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
	bgld.entryCount = 3;
	bgld.entries = le;
	R.bgl = wgpuDeviceCreateBindGroupLayout(R.device, &bgld);
	WGPUPipelineLayoutDescriptor pld = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
	pld.bindGroupLayoutCount = 1;
	pld.bindGroupLayouts = &R.bgl;
	WGPUPipelineLayout pl = wgpuDeviceCreatePipelineLayout(R.device, &pld);

	WGPUBlendState blend = WGPU_BLEND_STATE_INIT;
	blend.color = (WGPUBlendComponent){WGPUBlendOperation_Add, WGPUBlendFactor_One, WGPUBlendFactor_OneMinusSrcAlpha};
	blend.alpha = (WGPUBlendComponent){WGPUBlendOperation_Add, WGPUBlendFactor_One, WGPUBlendFactor_OneMinusSrcAlpha};
	WGPUColorTargetState ct = WGPU_COLOR_TARGET_STATE_INIT;
	ct.format = R.format;
	ct.blend = &blend;
	WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
	fs.module = sm;
	fs.entryPoint = sv("fs");
	fs.targetCount = 1;
	fs.targets = &ct;
	WGPURenderPipelineDescriptor rpd = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
	rpd.layout = pl;
	rpd.vertex.module = sm;
	rpd.vertex.entryPoint = sv("vs");
	rpd.primitive.topology = WGPUPrimitiveTopology_TriangleStrip;
	rpd.fragment = &fs;
	R.pipeline = wgpuDeviceCreateRenderPipeline(R.device, &rpd);

	WGPUSamplerDescriptor sd = WGPU_SAMPLER_DESCRIPTOR_INIT;
	sd.magFilter = WGPUFilterMode_Linear;
	sd.minFilter = WGPUFilterMode_Linear;
	R.sampler = wgpuDeviceCreateSampler(R.device, &sd);

	WGPUBufferDescriptor ubd = WGPU_BUFFER_DESCRIPTOR_INIT;
	ubd.usage = WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst;
	ubd.size = (uint64_t)MAXDRAWS * SLOT;
	R.ubuf = wgpuDeviceCreateBuffer(R.device, &ubd);
	R.u = calloc(MAXDRAWS, SLOT);

	R.white = rtex_new(1, 1, true);
	static const uint8_t px[4] = {255, 255, 255, 255};
	rtex_upload(R.white, px, 4, (struct box){0, 0, 1, 1});

	if (scanout) {
		if (claim_scanout() < 0) return -1;
		// The first size event makes the ring and sets the output's size.
	} else {
		make_offscreen();
	}
	return 0;
}

void render_resize(int w, int h) {
	if (R.scanout) return;  // the ring follows size events
	R.w = w;
	R.h = h;
	make_offscreen();
}

void render_begin(void) { R.ndraws = 0; }

void render_quad(struct rtex *t, struct box dst, const double *src, const float color[4], bool opaque) {
	if (R.ndraws == MAXDRAWS || box_empty(dst)) return;
	if (!t) t = R.white;
	struct uniforms *u = (struct uniforms *)((char *)R.u + (size_t)R.ndraws * SLOT);
	u->rect[0] = dst.x, u->rect[1] = dst.y, u->rect[2] = dst.w, u->rect[3] = dst.h;
	u->out[0] = R.w, u->out[1] = R.h;
	memcpy(u->color, color, sizeof u->color);
	if (src) {
		u->uv[0] = src[0] / t->w, u->uv[1] = src[1] / t->h;
		u->uv[2] = src[2] / t->w, u->uv[3] = src[3] / t->h;
	} else {
		u->uv[0] = u->uv[1] = 0, u->uv[2] = u->uv[3] = 1;
	}
	u->flags[0] = opaque ? 1 : 0;
	R.draws[R.ndraws++].t = t;
}

static void write_ppm(const uint8_t *p, int stride) {
	char tmp[4096];
	snprintf(tmp, sizeof tmp, "%s.tmp", R.dump);
	FILE *f = fopen(tmp, "wb");
	if (!f) return;
	fprintf(f, "P6\n%d %d\n255\n", R.w, R.h);
	uint8_t *row = malloc((size_t)R.w * 3);
	for (int y = 0; y < R.h; y++) {
		const uint8_t *s = p + (size_t)y * stride;
		for (int x = 0; x < R.w; x++) {
			row[x * 3] = s[x * 4 + 2];
			row[x * 3 + 1] = s[x * 4 + 1];
			row[x * 3 + 2] = s[x * 4];
		}
		fwrite(row, 1, (size_t)R.w * 3, f);
	}
	free(row);
	fclose(f);
	rename(tmp, R.dump);
}

static void on_mapped(WGPUMapAsyncStatus st, WGPUStringView msg, void *u1, void *u2) {
	WGPUBuffer b = u1;
	R.mapping = false;
	if (st == WGPUMapAsyncStatus_Success && b == R.readback) {
		int stride = (R.w * 4 + 255) & ~255;
		const uint8_t *p = wgpuBufferGetConstMappedRange(b, 0, (size_t)stride * R.h);
		if (p) write_ppm(p, stride);
		wgpuBufferUnmap(b);
	}
	wgpuBufferRelease(b);
	frame_done(0);
	// A frame drawn while this one was being read wasn't written out.
	if (R.missed) {
		R.missed = false;
		schedule_repaint();
	}
}

static void on_done(WGPUQueueWorkDoneStatus st, WGPUStringView msg, void *u1, void *u2) { frame_done(0); }

void render_end(struct box damage) {
	WGPUTextureView target;
	int slot = 0;
	if (R.scanout) {
		if (!R.nring) {
			// No size event yet: nothing to draw into.
			frame_done(0);
			return;
		}
		slot = R.cur;
		target = R.ringview[slot];
	} else {
		target = R.offview;
	}
	for (int i = 0; i < R.ndraws; i++) {
		struct uniforms *u = (struct uniforms *)((char *)R.u + (size_t)i * SLOT);
		u->out[0] = R.scanout ? R.rw : R.w;
		u->out[1] = R.scanout ? R.rh : R.h;
	}
	if (R.ndraws) wgpuQueueWriteBuffer(R.queue, R.ubuf, 0, R.u, (size_t)R.ndraws * SLOT);

	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(R.device, NULL);
	WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
	ca.view = target;
	ca.loadOp = WGPULoadOp_Clear;
	ca.storeOp = WGPUStoreOp_Store;
	ca.clearValue = (WGPUColor){0.18, 0.20, 0.23, 1.0};
	WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
	rp.colorAttachmentCount = 1;
	rp.colorAttachments = &ca;
	WGPURenderPassEncoder pass = wgpuCommandEncoderBeginRenderPass(enc, &rp);
	wgpuRenderPassEncoderSetPipeline(pass, R.pipeline);
	for (int i = 0; i < R.ndraws; i++) {
		struct rtex *t = R.draws[i].t;
		if (!t) continue;
		uint32_t off = (uint32_t)i * SLOT;
		wgpuRenderPassEncoderSetBindGroup(pass, 0, t->bg, 1, &off);
		wgpuRenderPassEncoderDraw(pass, 4, 1, 0, 0);
	}
	wgpuRenderPassEncoderEnd(pass);
	wgpuRenderPassEncoderRelease(pass);

	bool readback = !R.scanout && R.readback && !R.mapping;
	if (!R.scanout && R.readback && R.mapping) R.missed = true;
	if (readback) {
		WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
		src.texture = R.off;
		WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
		dst.buffer = R.readback;
		dst.layout.bytesPerRow = (R.w * 4 + 255) & ~255;
		dst.layout.rowsPerImage = R.h;
		WGPUExtent3D ext = {R.w, R.h, 1};
		wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
	}
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(R.queue, 1, &cmd);
	wgpuCommandBufferRelease(cmd);
	wgpuCommandEncoderRelease(enc);

	if (R.scanout) {
		damage = box_intersect(damage, (struct box){0, 0, R.rw, R.rh});
		ctl("present %d %d %d %d %d", slot, damage.x, damage.y, damage.w, damage.h);
		R.cur = (R.cur + 1) % R.nring;
		after_frame();
		// frame_done follows the "frame" event.
	} else if (readback) {
		after_frame();
		R.mapping = true;
		wgpuBufferAddRef(R.readback);
		WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
		cb.mode = WGPUCallbackMode_AllowProcessEvents;
		cb.callback = on_mapped;
		cb.userdata1 = R.readback;
		wgpuBufferMapAsync(R.readback, WGPUMapMode_Read, 0, (size_t)((R.w * 4 + 255) & ~255) * R.h, cb);
	} else {
		after_frame();
		WGPUQueueWorkDoneCallbackInfo cb = WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT;
		cb.mode = WGPUCallbackMode_AllowProcessEvents;
		cb.callback = on_done;
		wgpuQueueOnSubmittedWorkDone(R.queue, cb);
	}
}
