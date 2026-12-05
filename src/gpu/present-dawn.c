/*
 * The presenter's Dawn device (design/gpu-screen.md, present.h), with
 * -Dgpu=dawn: the screen texture is a bgra8unorm texture on a Dawn
 * device of h9's own, the screen device. Flushes upload the damaged
 * rectangles with wgpuQueueWriteTexture, and a present draws the screen
 * texture with a blit pass, scaled to fit, into the window surface's
 * current texture, or into an offscreen texture of the same size for the
 * headless screen, which readback copies into a mapped buffer.
 *
 * Every call is on the presenter's kproc, so the device is used from one
 * thread. H9_GPU_BACKEND (vulkan, metal, d3d12, null, or swiftshader for
 * Vulkan's CPU fallback) picks the adapter's backend; unset is Dawn's
 * default.
 */

#include "u.h"
#include "lib.h"
#include "dat.h"
#include "fns.h"
#include "error.h"

#include <draw.h>
#include <memdraw.h>
#include "screen.h"
#include "present.h"

#include <webgpu/webgpu.h>

typedef struct Dawn Dawn;
struct Dawn {
	WGPUInstance	inst;
	WGPUAdapter	adapter;
	WGPUDevice	dev;
	WGPUQueue	queue;
	WGPUSurface	surface;
	WGPUTextureFormat	surfmt;
	int	surfdx, surfdy;	/* the surface's configured size */
	WGPUTexture	tex;	/* the screen texture */
	WGPUTextureView	texview;
	WGPUTexture	off;	/* the headless screen's offscreen texture */
	WGPUTextureView	offview;
	WGPUBuffer	rb;	/* readback */
	long	rbpitch;
	WGPUSampler	sampler;
	WGPURenderPipeline	pipe;
	WGPUTextureFormat	pipefmt;
	WGPUBindGroupLayout	bgl;
	WGPUBindGroup	bg;
	int	dx, dy;
	char	lost[128];
};

static Dawn dawn;

static WGPUStringView
sv(char *s)
{
	WGPUStringView v;

	v.data = s;
	v.length = strlen(s);
	return v;
}

static void
svcopy(char *dst, int n, WGPUStringView v)
{
	size_t l;

	l = v.length == WGPU_STRLEN ? (v.data ? strlen(v.data) : 0) : v.length;
	if(l >= (size_t)n)
		l = n-1;
	if(l > 0)
		memmove(dst, v.data, l);
	dst[l] = 0;
}

/* A fullscreen triangle sampling the screen texture, scaled to fit. */
static char blitwgsl[] =
	"@group(0) @binding(0) var s: sampler;\n"
	"@group(0) @binding(1) var t: texture_2d<f32>;\n"
	"struct V { @builtin(position) p: vec4f, @location(0) uv: vec2f };\n"
	"@vertex fn vs(@builtin(vertex_index) i: u32) -> V {\n"
	"	var o: V;\n"
	"	let xy = vec2f(f32((i << 1u) & 2u), f32(i & 2u));\n"
	"	o.p = vec4f(xy * 2.0 - 1.0, 0.0, 1.0);\n"
	"	o.uv = vec2f(xy.x, 1.0 - xy.y);\n"
	"	return o;\n"
	"}\n"
	"@fragment fn fs(v: V) -> @location(0) vec4f {\n"
	"	return vec4f(textureSample(t, s, v.uv).rgb, 1.0);\n"
	"}\n";

typedef struct Wait Wait;
struct Wait {
	int	done;
	int	ok;
	void	*obj;
	char	msg[128];
};

static void
adaptercb(WGPURequestAdapterStatus st, WGPUAdapter a, WGPUStringView msg, void *u1, void *u2)
{
	Wait *w;

	USED(u2);
	w = u1;
	w->done = 1;
	w->ok = st == WGPURequestAdapterStatus_Success;
	w->obj = a;
	svcopy(w->msg, sizeof w->msg, msg);
}

static void
devicecb(WGPURequestDeviceStatus st, WGPUDevice d, WGPUStringView msg, void *u1, void *u2)
{
	Wait *w;

	USED(u2);
	w = u1;
	w->done = 1;
	w->ok = st == WGPURequestDeviceStatus_Success;
	w->obj = d;
	svcopy(w->msg, sizeof w->msg, msg);
}

static void
mapcb(WGPUMapAsyncStatus st, WGPUStringView msg, void *u1, void *u2)
{
	Wait *w;

	USED(u2);
	w = u1;
	w->done = 1;
	w->ok = st == WGPUMapAsyncStatus_Success;
	svcopy(w->msg, sizeof w->msg, msg);
}

static void
lostcb(WGPUDevice const *d, WGPUDeviceLostReason why, WGPUStringView msg, void *u1, void *u2)
{
	Dawn *g;

	USED(d);
	USED(u2);
	g = u1;
	if(why == WGPUDeviceLostReason_Destroyed)
		return;
	svcopy(g->lost, sizeof g->lost, msg);
	if(g->lost[0] == 0)
		strcpy(g->lost, "device lost");
}

static void
errorcb(WGPUDevice const *d, WGPUErrorType type, WGPUStringView msg, void *u1, void *u2)
{
	char buf[256];

	USED(d);
	USED(u1);
	USED(u2);
	svcopy(buf, sizeof buf, msg);
	iprint("h9: presenter: dawn error %d: %s\n", (int)type, buf);
}

static int
waitfor(Dawn *g, WGPUFuture f, Wait *w)
{
	WGPUFutureWaitInfo wi;

	memset(&wi, 0, sizeof wi);
	wi.future = f;
	if(wgpuInstanceWaitAny(g->inst, 1, &wi, UINT64_MAX) != WGPUWaitStatus_Success)
		return -1;
	return w->done ? 0 : -1;
}

static WGPUBackendType
backendtype(void)
{
	char *s;

	s = getenv("H9_GPU_BACKEND");
	if(s == nil)
		return WGPUBackendType_Undefined;
	if(strcmp(s, "vulkan") == 0 || strcmp(s, "swiftshader") == 0)
		return WGPUBackendType_Vulkan;
	if(strcmp(s, "metal") == 0)
		return WGPUBackendType_Metal;
	if(strcmp(s, "d3d12") == 0)
		return WGPUBackendType_D3D12;
	if(strcmp(s, "null") == 0)
		return WGPUBackendType_Null;
	return WGPUBackendType_Undefined;
}

static int
mkpipe(Dawn *g, WGPUTextureFormat fmt, char *err, int nerr)
{
	WGPUShaderSourceWGSL wgsl;
	WGPUShaderModuleDescriptor smd;
	WGPUShaderModule sm;
	WGPURenderPipelineDescriptor pd;
	WGPUFragmentState fs;
	WGPUColorTargetState ct;
	WGPUBindGroupLayoutEntry ble[2];
	WGPUBindGroupLayoutDescriptor bgld;
	WGPUPipelineLayoutDescriptor pld;
	WGPUPipelineLayout pl;

	if(g->pipe != nil && g->pipefmt == fmt)
		return 0;
	if(g->pipe != nil){
		wgpuRenderPipelineRelease(g->pipe);
		g->pipe = nil;
	}
	if(g->bgl == nil){
		memset(ble, 0, sizeof ble);
		ble[0].binding = 0;
		ble[0].visibility = WGPUShaderStage_Fragment;
		ble[0].sampler.type = WGPUSamplerBindingType_Filtering;
		ble[1].binding = 1;
		ble[1].visibility = WGPUShaderStage_Fragment;
		ble[1].texture.sampleType = WGPUTextureSampleType_Float;
		ble[1].texture.viewDimension = WGPUTextureViewDimension_2D;
		memset(&bgld, 0, sizeof bgld);
		bgld.entryCount = 2;
		bgld.entries = ble;
		g->bgl = wgpuDeviceCreateBindGroupLayout(g->dev, &bgld);
	}
	memset(&wgsl, 0, sizeof wgsl);
	wgsl.chain.sType = WGPUSType_ShaderSourceWGSL;
	wgsl.code = sv(blitwgsl);
	memset(&smd, 0, sizeof smd);
	smd.nextInChain = &wgsl.chain;
	sm = wgpuDeviceCreateShaderModule(g->dev, &smd);
	memset(&pld, 0, sizeof pld);
	pld.bindGroupLayoutCount = 1;
	pld.bindGroupLayouts = &g->bgl;
	pl = wgpuDeviceCreatePipelineLayout(g->dev, &pld);
	memset(&ct, 0, sizeof ct);
	ct.format = fmt;
	ct.writeMask = WGPUColorWriteMask_All;
	memset(&fs, 0, sizeof fs);
	fs.module = sm;
	fs.entryPoint = sv("fs");
	fs.targetCount = 1;
	fs.targets = &ct;
	memset(&pd, 0, sizeof pd);
	pd.layout = pl;
	pd.vertex.module = sm;
	pd.vertex.entryPoint = sv("vs");
	pd.fragment = &fs;
	pd.primitive.topology = WGPUPrimitiveTopology_TriangleList;
	pd.multisample.count = 1;
	pd.multisample.mask = ~0u;
	g->pipe = wgpuDeviceCreateRenderPipeline(g->dev, &pd);
	wgpuPipelineLayoutRelease(pl);
	wgpuShaderModuleRelease(sm);
	if(g->pipe == nil){
		snprint(err, nerr, "can't make the blit pipeline");
		return -1;
	}
	g->pipefmt = fmt;
	return 0;
}

static void
freetex(Dawn *g)
{
	if(g->bg){ wgpuBindGroupRelease(g->bg); g->bg = nil; }
	if(g->texview){ wgpuTextureViewRelease(g->texview); g->texview = nil; }
	if(g->tex){ wgpuTextureDestroy(g->tex); wgpuTextureRelease(g->tex); g->tex = nil; }
	if(g->offview){ wgpuTextureViewRelease(g->offview); g->offview = nil; }
	if(g->off){ wgpuTextureDestroy(g->off); wgpuTextureRelease(g->off); g->off = nil; }
	if(g->rb){ wgpuBufferDestroy(g->rb); wgpuBufferRelease(g->rb); g->rb = nil; }
}

static WGPUTexture
mktex(Dawn *g, int dx, int dy, WGPUTextureUsage usage)
{
	WGPUTextureDescriptor td;

	memset(&td, 0, sizeof td);
	td.usage = usage;
	td.dimension = WGPUTextureDimension_2D;
	td.size.width = dx;
	td.size.height = dy;
	td.size.depthOrArrayLayers = 1;
	td.format = WGPUTextureFormat_BGRA8Unorm;
	td.mipLevelCount = 1;
	td.sampleCount = 1;
	return wgpuDeviceCreateTexture(g->dev, &td);
}

static int
mktextures(Dawn *g, int dx, int dy, char *err, int nerr)
{
	WGPUBindGroupEntry be[2];
	WGPUBindGroupDescriptor bgd;
	WGPUBufferDescriptor bd;

	freetex(g);
	g->tex = mktex(g, dx, dy, WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopySrc);
	if(g->tex == nil){
		snprint(err, nerr, "can't make a %dx%d screen texture", dx, dy);
		return -1;
	}
	g->texview = wgpuTextureCreateView(g->tex, nil);
	memset(be, 0, sizeof be);
	be[0].binding = 0;
	be[0].sampler = g->sampler;
	be[1].binding = 1;
	be[1].textureView = g->texview;
	memset(&bgd, 0, sizeof bgd);
	bgd.layout = g->bgl;
	bgd.entryCount = 2;
	bgd.entries = be;
	g->bg = wgpuDeviceCreateBindGroup(g->dev, &bgd);
	if(g->surface == nil){
		g->off = mktex(g, dx, dy, WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_TextureBinding);
		if(g->off == nil){
			snprint(err, nerr, "can't make a %dx%d offscreen texture", dx, dy);
			return -1;
		}
		g->offview = wgpuTextureCreateView(g->off, nil);
		g->rbpitch = (4L*dx + 255) & ~255L;
		memset(&bd, 0, sizeof bd);
		bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
		bd.size = g->rbpitch*dy;
		g->rb = wgpuDeviceCreateBuffer(g->dev, &bd);
	}
	g->dx = dx;
	g->dy = dy;
	return 0;
}

static int
configure(Dawn *g, int dx, int dy)
{
	WGPUSurfaceConfiguration sc;

	memset(&sc, 0, sizeof sc);
	sc.device = g->dev;
	sc.format = g->surfmt;
	sc.usage = WGPUTextureUsage_RenderAttachment;
	sc.width = dx;
	sc.height = dy;
	sc.alphaMode = WGPUCompositeAlphaMode_Opaque;
	sc.presentMode = WGPUPresentMode_Fifo;
	wgpuSurfaceConfigure(g->surface, &sc);
	g->surfdx = dx;
	g->surfdy = dy;
	return 0;
}

/*
 * The WGPUSurfaceSource* chain for a backend's native window: the Cocoa
 * backend's (src/host/gfx-cocoa.m) wraps its CAMetalLayer. Backends
 * without one present through their own flush.
 */
__attribute__((weak)) void*
h9_present_surface_source(void *window)
{
	USED(window);
	return nil;
}

static int
dawnopen(H9pdev *d, int dx, int dy, void *window, char *err, int nerr)
{
	Dawn *g;
	WGPUInstanceDescriptor id;
	WGPUInstanceFeatureName feats[1];
	WGPURequestAdapterOptions ao;
	WGPURequestAdapterCallbackInfo aci;
	WGPUDeviceDescriptor dd;
	WGPURequestDeviceCallbackInfo dci;
	WGPUSamplerDescriptor sd;
	WGPUSurfaceDescriptor sfd;
	WGPUSurfaceCapabilities caps;
	Wait w;
	char *s;

	g = d->aux;
	memset(&id, 0, sizeof id);
	feats[0] = WGPUInstanceFeatureName_TimedWaitAny;
	id.requiredFeatureCount = 1;
	id.requiredFeatures = feats;
	g->inst = wgpuCreateInstance(&id);
	if(g->inst == nil){
		snprint(err, nerr, "can't make a Dawn instance");
		return -1;
	}
	if(window != nil){
		memset(&sfd, 0, sizeof sfd);
		sfd.nextInChain = h9_present_surface_source(window);
		g->surface = wgpuInstanceCreateSurface(g->inst, &sfd);
		if(g->surface == nil){
			snprint(err, nerr, "can't make a surface on the window");
			goto bad;
		}
	}
	memset(&ao, 0, sizeof ao);
	ao.backendType = backendtype();
	ao.compatibleSurface = g->surface;
	s = getenv("H9_GPU_BACKEND");
	if(s != nil && strcmp(s, "swiftshader") == 0)
		ao.forceFallbackAdapter = 1;
	memset(&w, 0, sizeof w);
	memset(&aci, 0, sizeof aci);
	aci.mode = WGPUCallbackMode_WaitAnyOnly;
	aci.callback = adaptercb;
	aci.userdata1 = &w;
	if(waitfor(g, wgpuInstanceRequestAdapter(g->inst, &ao, aci), &w) < 0 || !w.ok){
		snprint(err, nerr, "no adapter%s%s", w.msg[0] ? ": " : "", w.msg);
		goto bad;
	}
	g->adapter = w.obj;

	memset(&dd, 0, sizeof dd);
	dd.label = sv("h9 screen");
	dd.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous;
	dd.deviceLostCallbackInfo.callback = lostcb;
	dd.deviceLostCallbackInfo.userdata1 = g;
	dd.uncapturedErrorCallbackInfo.callback = errorcb;
	memset(&w, 0, sizeof w);
	memset(&dci, 0, sizeof dci);
	dci.mode = WGPUCallbackMode_WaitAnyOnly;
	dci.callback = devicecb;
	dci.userdata1 = &w;
	if(waitfor(g, wgpuAdapterRequestDevice(g->adapter, &dd, dci), &w) < 0 || !w.ok){
		snprint(err, nerr, "no device%s%s", w.msg[0] ? ": " : "", w.msg);
		goto bad;
	}
	g->dev = w.obj;
	g->queue = wgpuDeviceGetQueue(g->dev);

	memset(&sd, 0, sizeof sd);
	sd.addressModeU = sd.addressModeV = sd.addressModeW = WGPUAddressMode_ClampToEdge;
	sd.magFilter = WGPUFilterMode_Linear;
	sd.minFilter = WGPUFilterMode_Linear;
	sd.mipmapFilter = WGPUMipmapFilterMode_Nearest;
	sd.lodMaxClamp = 32;
	sd.maxAnisotropy = 1;
	g->sampler = wgpuDeviceCreateSampler(g->dev, &sd);

	if(g->surface != nil){
		memset(&caps, 0, sizeof caps);
		wgpuSurfaceGetCapabilities(g->surface, g->adapter, &caps);
		g->surfmt = caps.formatCount > 0 ? caps.formats[0] : WGPUTextureFormat_BGRA8Unorm;
		wgpuSurfaceCapabilitiesFreeMembers(caps);
		configure(g, dx, dy);
	}
	if(mkpipe(g, g->surface ? g->surfmt : WGPUTextureFormat_BGRA8Unorm, err, nerr) < 0)
		goto bad;
	if(mktextures(g, dx, dy, err, nerr) < 0)
		goto bad;
	return 0;
bad:
	d->close(d);
	return -1;
}

static int
dawnresize(H9pdev *d, int dx, int dy, char *err, int nerr)
{
	Dawn *g;

	g = d->aux;
	if(mktextures(g, dx, dy, err, nerr) < 0)
		return -1;
	if(g->surface != nil)
		configure(g, dx, dy);
	return 0;
}

static void
dawnupload(H9pdev *d, Rectangle r, uchar *src, long stride)
{
	Dawn *g;
	WGPUTexelCopyTextureInfo dst;
	WGPUTexelCopyBufferLayout lay;
	WGPUExtent3D ext;

	g = d->aux;
	memset(&dst, 0, sizeof dst);
	dst.texture = g->tex;
	dst.origin.x = r.min.x;
	dst.origin.y = r.min.y;
	dst.aspect = WGPUTextureAspect_All;
	memset(&lay, 0, sizeof lay);
	lay.bytesPerRow = stride;
	lay.rowsPerImage = Dy(r);
	ext.width = Dx(r);
	ext.height = Dy(r);
	ext.depthOrArrayLayers = 1;
	wgpuQueueWriteTexture(g->queue, &dst, src, stride*(Dy(r)-1) + 4L*Dx(r), &lay, &ext);
}

static void
blit(Dawn *g, WGPUTextureView target)
{
	WGPUCommandEncoder enc;
	WGPURenderPassColorAttachment ca;
	WGPURenderPassDescriptor rp;
	WGPURenderPassEncoder pass;
	WGPUCommandBuffer cb;

	enc = wgpuDeviceCreateCommandEncoder(g->dev, nil);
	memset(&ca, 0, sizeof ca);
	ca.view = target;
	ca.depthSlice = WGPU_DEPTH_SLICE_UNDEFINED;
	ca.loadOp = WGPULoadOp_Clear;
	ca.storeOp = WGPUStoreOp_Store;
	memset(&rp, 0, sizeof rp);
	rp.colorAttachmentCount = 1;
	rp.colorAttachments = &ca;
	pass = wgpuCommandEncoderBeginRenderPass(enc, &rp);
	wgpuRenderPassEncoderSetPipeline(pass, g->pipe);
	wgpuRenderPassEncoderSetBindGroup(pass, 0, g->bg, 0, nil);
	wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
	wgpuRenderPassEncoderEnd(pass);
	wgpuRenderPassEncoderRelease(pass);
	cb = wgpuCommandEncoderFinish(enc, nil);
	wgpuQueueSubmit(g->queue, 1, &cb);
	wgpuCommandBufferRelease(cb);
	wgpuCommandEncoderRelease(enc);
}

static int
dawnpresent(H9pdev *d, H9frame *f, char *err, int nerr)
{
	Dawn *g;
	WGPUSurfaceTexture st;
	WGPUTextureView v;

	g = d->aux;
	wgpuInstanceProcessEvents(g->inst);
	if(g->lost[0]){
		snprint(err, nerr, "%s", g->lost);
		return -1;
	}
	f->tex = g->tex;
	if(g->surface == nil){
		blit(g, g->offview);
		return 0;
	}
	memset(&st, 0, sizeof st);
	wgpuSurfaceGetCurrentTexture(g->surface, &st);
	switch(st.status){
	case WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal:
	case WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal:
		break;
	case WGPUSurfaceGetCurrentTextureStatus_Outdated:
	case WGPUSurfaceGetCurrentTextureStatus_Timeout:
		/* The window changed size under us: reconfigure and skip it. */
		if(st.texture)
			wgpuTextureRelease(st.texture);
		configure(g, g->surfdx, g->surfdy);
		return 0;
	default:
		if(st.texture)
			wgpuTextureRelease(st.texture);
		snprint(err, nerr, "surface texture status %d", (int)st.status);
		return -1;
	}
	v = wgpuTextureCreateView(st.texture, nil);
	blit(g, v);
	wgpuTextureViewRelease(v);
	wgpuSurfacePresent(g->surface);
	wgpuTextureRelease(st.texture);
	return 0;
}

static int
dawnhold(H9pdev *d, int held, char *err, int nerr)
{
	Dawn *g;

	USED(err);
	USED(nerr);
	g = d->aux;
	if(g->surface == nil)
		return 0;
	if(held)
		wgpuSurfaceUnconfigure(g->surface);
	else
		configure(g, g->dx, g->dy);
	return 0;
}

static int
dawnreadback(H9pdev *d, uchar *buf, long n, char *err, int nerr)
{
	Dawn *g;
	WGPUCommandEncoder enc;
	WGPUTexelCopyTextureInfo src;
	WGPUTexelCopyBufferInfo dst;
	WGPUExtent3D ext;
	WGPUCommandBuffer cb;
	WGPUBufferMapCallbackInfo mci;
	const uchar *p;
	Wait w;
	int y;

	g = d->aux;
	if(g->off == nil){
		snprint(err, nerr, "no offscreen texture: the screen is a window");
		return -1;
	}
	if(n < 4L*g->dx*g->dy){
		snprint(err, nerr, "buffer too small");
		return -1;
	}
	enc = wgpuDeviceCreateCommandEncoder(g->dev, nil);
	memset(&src, 0, sizeof src);
	src.texture = g->off;
	src.aspect = WGPUTextureAspect_All;
	memset(&dst, 0, sizeof dst);
	dst.buffer = g->rb;
	dst.layout.bytesPerRow = g->rbpitch;
	dst.layout.rowsPerImage = g->dy;
	ext.width = g->dx;
	ext.height = g->dy;
	ext.depthOrArrayLayers = 1;
	wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
	cb = wgpuCommandEncoderFinish(enc, nil);
	wgpuQueueSubmit(g->queue, 1, &cb);
	wgpuCommandBufferRelease(cb);
	wgpuCommandEncoderRelease(enc);
	memset(&w, 0, sizeof w);
	memset(&mci, 0, sizeof mci);
	mci.mode = WGPUCallbackMode_WaitAnyOnly;
	mci.callback = mapcb;
	mci.userdata1 = &w;
	if(waitfor(g, wgpuBufferMapAsync(g->rb, WGPUMapMode_Read, 0, g->rbpitch*g->dy, mci), &w) < 0 || !w.ok){
		snprint(err, nerr, "map failed%s%s", w.msg[0] ? ": " : "", w.msg);
		return -1;
	}
	p = wgpuBufferGetConstMappedRange(g->rb, 0, g->rbpitch*g->dy);
	for(y = 0; y < g->dy; y++)
		memmove(buf + 4L*g->dx*y, p + g->rbpitch*y, 4L*g->dx);
	wgpuBufferUnmap(g->rb);
	return 0;
}

static void
dawnclose(H9pdev *d)
{
	Dawn *g;

	g = d->aux;
	freetex(g);
	if(g->pipe){ wgpuRenderPipelineRelease(g->pipe); g->pipe = nil; }
	if(g->bgl){ wgpuBindGroupLayoutRelease(g->bgl); g->bgl = nil; }
	if(g->sampler){ wgpuSamplerRelease(g->sampler); g->sampler = nil; }
	if(g->surface){ wgpuSurfaceUnconfigure(g->surface); wgpuSurfaceRelease(g->surface); g->surface = nil; }
	if(g->queue){ wgpuQueueRelease(g->queue); g->queue = nil; }
	if(g->dev){ wgpuDeviceDestroy(g->dev); wgpuDeviceRelease(g->dev); g->dev = nil; }
	if(g->adapter){ wgpuAdapterRelease(g->adapter); g->adapter = nil; }
	if(g->inst){ wgpuInstanceRelease(g->inst); g->inst = nil; }
}

static H9pdev dawndev = {
	.name = "dawn",
	.open = dawnopen,
	.resize = dawnresize,
	.upload = dawnupload,
	.present = dawnpresent,
	.hold = dawnhold,
	.readback = dawnreadback,
	.close = dawnclose,
	.aux = &dawn,
};

H9pdev *h9_pdawn = &dawndev;
