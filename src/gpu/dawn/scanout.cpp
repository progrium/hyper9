// Scanout on the Dawn backend (design/gpu-screen.md): a #G connection
// takes the screen while N/scanout is open, renders into a ring of
// textures h9 makes on its own device and injects behind handles it
// reserved, and presents them. Everything runs on the connection's
// kproc, inside an h9gpu_conn_* call (server.cpp's Scope), after every
// wire frame written before it, so the rendering a present shows has
// been submitted on the same queue, and no fence is needed.
//
//	ring K FORMAT DEV GEN	K textures (2 to 4) at the screen's size, in
//				bgra8unorm or rgba8unorm, on the client's
//				device DEV GEN
//	slot I ID GEN		ring texture I behind the client's reserved
//				texture handle
//	present I [X0 Y0 X1 Y1]...	shows ring texture I, with damage
//
// A present blits the slot into the surface scanout made from the
// window's CAMetalLayer on the connection's instance, or, on the headless
// screen (and windows the presenter doesn't draw yet), reads it back and
// hands the pixels to the presenter.
// Each present that reaches the screen is a "frame SEQ NS" event.

#include "conn.h"

// The presenter's side of scanout (src/gpu/present.h, gpu-screen's
// presenter), declared here so this builds before it, with weak defaults
// that refuse a claim.
extern "C" {
int h9_present_claim(void* owner, void (*resized)(void* owner, int w, int h, int scale), char* err, int nerr);
void h9_present_release(void* owner);
// The CAMetalLayer on macOS; NULL for the headless screen, and for windows
// the presenter doesn't draw, which take frames as the headless screen does.
void* h9_present_native(void);
// Headless: BGRA pixels, rows stride bytes apart, and damaged rectangles
// (drawterm's Rectangle: min.x, min.y, max.x, max.y), all of it for none.
void h9_present_frame(void* owner, unsigned char* bgra, int w, int h, long stride, const int* rects, int nrects);
}

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

namespace {

void seterr(char* err, size_t nerr, const char* s) {
    if (err != nullptr && nerr > 0) snprintf(err, nerr, "%s", s);
}

const DawnProcTable& N() { return h9gpu_dawn_native_procs(); }

uint64_t nowNs() {
    return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch())
                        .count());
}

struct Scan {
    h9gpu_conn* c;
    void* layer = nullptr;  // the CAMetalLayer, or none: frames as headless
    // The screen's size, as the presenter last said, and whether it has
    // changed since the last event.
    std::atomic<int> w{0}, h{0}, scale{1};
    std::atomic<bool> resized{false};

    WGPUDevice dev = nullptr;
    dawn::wire::Handle devh{};  // the client's handle for dev
    WGPUTextureFormat fmt = WGPUTextureFormat_BGRA8Unorm;
    int k = 0;
    uint32_t rw = 0, rh = 0;  // the ring's size
    WGPUTexture ring[4] = {};
    bool injected[4] = {};
    uint64_t seq = 0;

    // The window's surface, configured with dev.
    WGPUSurface surface = nullptr;
    WGPUDevice surfaceDev = nullptr;
    uint32_t sw = 0, sh = 0;
    WGPURenderPipeline blit = nullptr;
    WGPUSampler sampler = nullptr;
    WGPUTextureFormat blitFmt = WGPUTextureFormat_Undefined;

    // The headless screen's readback.
    WGPUBuffer rb = nullptr;
    uint64_t rbSize = 0;
    std::vector<uint8_t> px;
};

void onResized(void* owner, int w, int h, int scale) {
    Scan* s = static_cast<Scan*>(owner);
    s->w = w;
    s->h = h;
    s->scale = scale;
    s->resized = true;
}

// The size event, when the presenter has said something new.
void sizeEvent(Scan* s) {
    if (!s->resized.exchange(false)) return;
    if (s->c->cfg.event == nullptr) return;
    char b[64];
    snprintf(b, sizeof b, "size %d %d %d", s->w.load(), s->h.load(), s->scale.load());
    s->c->cfg.event(s->c->cfg.ctx, b);
}

void dropRing(Scan* s) {
    for (int i = 0; i < s->k; i++) {
        if (s->ring[i] == nullptr) continue;
        N().textureDestroy(s->ring[i]);
        // Our reference, which track counted; the wire server's, if it
        // took one, comes back when the client lets go of the handle.
        s->c->release(s->ring[i]);
        N().textureRelease(s->ring[i]);
        s->ring[i] = nullptr;
        s->injected[i] = false;
    }
    s->k = 0;
}

void dropSurface(Scan* s) {
    if (s->surface != nullptr) {
        if (s->surfaceDev != nullptr) N().surfaceUnconfigure(s->surface);
        N().surfaceRelease(s->surface);
    }
    s->surface = nullptr;
    s->surfaceDev = nullptr;
    if (s->blit != nullptr) N().renderPipelineRelease(s->blit);
    if (s->sampler != nullptr) N().samplerRelease(s->sampler);
    s->blit = nullptr;
    s->sampler = nullptr;
    if (s->rb != nullptr) {
        N().bufferDestroy(s->rb);
        N().bufferRelease(s->rb);
    }
    s->rb = nullptr;
    s->rbSize = 0;
}

void dropAll(Scan* s) {
    dropRing(s);
    dropSurface(s);
    if (s->dev != nullptr) N().deviceRelease(s->dev);
    s->dev = nullptr;
}

std::unordered_map<h9gpu_conn*, Scan*>& scans() {
    static std::unordered_map<h9gpu_conn*, Scan*> m;
    return m;
}
std::mutex scansMu;

Scan* scanOf(h9gpu_conn* c) {
    std::lock_guard<std::mutex> l(scansMu);
    auto it = scans().find(c);
    return it == scans().end() ? nullptr : it->second;
}

int ring(Scan* s, int argc, const char* const* argv, char* err, size_t nerr) {
    if (argc != 5) {
        seterr(err, nerr, "ring takes K FORMAT DEVICE GEN");
        return -1;
    }
    int k = atoi(argv[1]);
    WGPUTextureFormat fmt;
    if (strcmp(argv[2], "bgra8unorm") == 0)
        fmt = WGPUTextureFormat_BGRA8Unorm;
    else if (strcmp(argv[2], "rgba8unorm") == 0)
        fmt = WGPUTextureFormat_RGBA8Unorm;
    else
        fmt = WGPUTextureFormat_Undefined;
    if (k < 2 || k > 4 || fmt == WGPUTextureFormat_Undefined) {
        seterr(err, nerr, "ring takes K, 2 to 4, and bgra8unorm or rgba8unorm");
        return -1;
    }
    dawn::wire::Handle devh{uint32_t(strtoul(argv[3], nullptr, 0)), uint32_t(strtoul(argv[4], nullptr, 0))};
    WGPUDevice d = s->c->server->GetDevice(devh.id, devh.generation);
    if (d == nullptr) {
        seterr(err, nerr, "ring: no such device");
        return -1;
    }
    dropRing(s);
    if (s->dev != d) {
        dropSurface(s);
        if (s->dev != nullptr) N().deviceRelease(s->dev);
        N().deviceAddRef(d);
        s->dev = d;
    }
    s->devh = devh;
    uint32_t w = uint32_t(s->w.load()), h = uint32_t(s->h.load());
    if (w == 0 || h == 0) {
        seterr(err, nerr, "ring: the screen has no size");
        return -1;
    }
    int64_t bytes = int64_t(w) * h * 4;
    WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
    td.label = WGPUStringView{"h9 scanout", WGPU_STRLEN};
    td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_TextureBinding |
               WGPUTextureUsage_CopyDst;
    td.dimension = WGPUTextureDimension_2D;
    td.size = {w, h, 1};
    td.format = fmt;
    for (int i = 0; i < k; i++) {
        if (!s->c->charge(bytes)) {
            s->k = i;
            dropRing(s);
            seterr(err, nerr, "out of memory");
            return -1;
        }
        s->ring[i] = N().deviceCreateTexture(d, &td);
        s->c->track(s->ring[i], bytes);
    }
    s->k = k;
    s->fmt = fmt;
    s->rw = w;
    s->rh = h;
    return 0;
}

int slot(Scan* s, int argc, const char* const* argv, char* err, size_t nerr) {
    int i = argc == 4 ? atoi(argv[1]) : -1;
    if (i < 0 || i >= s->k) {
        seterr(err, nerr, "slot takes I, in the ring, and ID GEN");
        return -1;
    }
    dawn::wire::Handle h{uint32_t(strtoul(argv[2], nullptr, 0)), uint32_t(strtoul(argv[3], nullptr, 0))};
    if (!s->c->server->InjectTexture(s->ring[i], h, s->devh)) {
        seterr(err, nerr, "slot: the handle isn't a reserved texture");
        return -1;
    }
    s->c->addRef(s->ring[i]);
    s->injected[i] = true;
    return 0;
}

bool waitMap(Scan* s, WGPUBuffer b, uint64_t size) {
    struct R {
        bool done = false, ok = false;
    } r;
    WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
    cb.mode = WGPUCallbackMode_AllowProcessEvents;
    cb.callback = [](WGPUMapAsyncStatus st, WGPUStringView, void* u, void*) {
        R* r = static_cast<R*>(u);
        r->done = true;
        r->ok = st == WGPUMapAsyncStatus_Success;
    };
    cb.userdata1 = &r;
    N().bufferMapAsync(b, WGPUMapMode_Read, 0, size, cb);
    for (int i = 0; i < 20000 && !r.done; i++) {
        N().instanceProcessEvents(s->c->instance);
        N().deviceTick(s->dev);
        if (!r.done) std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
    return r.ok;
}

// The headless screen: read the slot back and hand it to the presenter.
int presentHeadless(Scan* s, int i, const int* rects, int nrects, char* err, size_t nerr) {
    uint32_t stride = (s->rw * 4 + 255) & ~255u;
    uint64_t size = uint64_t(stride) * s->rh;
    if (s->rb == nullptr || s->rbSize != size) {
        if (s->rb != nullptr) {
            N().bufferDestroy(s->rb);
            N().bufferRelease(s->rb);
        }
        WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
        bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
        bd.size = size;
        s->rb = N().deviceCreateBuffer(s->dev, &bd);
        s->rbSize = size;
    }
    WGPUCommandEncoder enc = N().deviceCreateCommandEncoder(s->dev, nullptr);
    WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
    src.texture = s->ring[i];
    WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
    dst.buffer = s->rb;
    dst.layout.bytesPerRow = stride;
    dst.layout.rowsPerImage = s->rh;
    WGPUExtent3D ext = {s->rw, s->rh, 1};
    N().commandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
    WGPUCommandBuffer cmd = N().commandEncoderFinish(enc, nullptr);
    WGPUQueue q = N().deviceGetQueue(s->dev);
    N().queueSubmit(q, 1, &cmd);
    N().commandBufferRelease(cmd);
    N().commandEncoderRelease(enc);
    N().queueRelease(q);
    if (!waitMap(s, s->rb, size)) {
        seterr(err, nerr, "present: the readback failed");
        return -1;
    }
    const uint8_t* p = static_cast<const uint8_t*>(N().bufferGetConstMappedRange(s->rb, 0, size));
    if (s->fmt == WGPUTextureFormat_RGBA8Unorm) {
        s->px.assign(p, p + size);
        for (size_t o = 0; o + 3 < s->px.size(); o += 4) std::swap(s->px[o], s->px[o + 2]);
        p = s->px.data();
    }
    h9_present_frame(s, const_cast<unsigned char*>(p), int(s->rw), int(s->rh), long(stride), rects, nrects);
    N().bufferUnmap(s->rb);
    return 0;
}

const char* kBlitWgsl = R"(
@group(0) @binding(0) var t: texture_2d<f32>;
@group(0) @binding(1) var smp: sampler;
struct V { @builtin(position) p: vec4f, @location(0) uv: vec2f };
@vertex fn vs(@builtin(vertex_index) i: u32) -> V {
    let xy = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
    return V(vec4f(xy * vec2f(2.0, -2.0) + vec2f(-1.0, 1.0), 0.0, 1.0), xy);
}
@fragment fn fs(v: V) -> @location(0) vec4f { return textureSample(t, smp, v.uv); }
)";

bool makeSurface(Scan* s, char* err, size_t nerr) {
    WGPUSurfaceDescriptor sd = WGPU_SURFACE_DESCRIPTOR_INIT;
    WGPUSurfaceSourceMetalLayer metal = WGPU_SURFACE_SOURCE_METAL_LAYER_INIT;
    metal.layer = s->layer;
    sd.nextInChain = &metal.chain;
    s->surface = N().instanceCreateSurface(s->c->instance, &sd);
    if (s->surface == nullptr) {
        seterr(err, nerr, "present: the window's surface didn't make");
        return false;
    }
    return true;
}

bool configure(Scan* s, char* err, size_t nerr) {
    if (s->surface == nullptr && !makeSurface(s, err, nerr)) return false;
    uint32_t w = uint32_t(s->w.load()), h = uint32_t(s->h.load());
    if (s->surfaceDev == s->dev && s->sw == w && s->sh == h) return true;
    WGPUSurfaceConfiguration sc = WGPU_SURFACE_CONFIGURATION_INIT;
    sc.device = s->dev;
    sc.format = WGPUTextureFormat_BGRA8Unorm;
    sc.usage = WGPUTextureUsage_RenderAttachment;
    sc.width = w;
    sc.height = h;
    sc.presentMode = WGPUPresentMode_Fifo;
    sc.alphaMode = WGPUCompositeAlphaMode_Auto;
    N().surfaceConfigure(s->surface, &sc);
    s->surfaceDev = s->dev;
    s->sw = w;
    s->sh = h;
    if (s->blit == nullptr || s->blitFmt != sc.format) {
        if (s->blit != nullptr) N().renderPipelineRelease(s->blit);
        WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
        src.code = WGPUStringView{kBlitWgsl, WGPU_STRLEN};
        WGPUShaderModuleDescriptor md = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
        md.nextInChain = &src.chain;
        WGPUShaderModule m = N().deviceCreateShaderModule(s->dev, &md);
        WGPUColorTargetState ct = WGPU_COLOR_TARGET_STATE_INIT;
        ct.format = sc.format;
        WGPUFragmentState fs = WGPU_FRAGMENT_STATE_INIT;
        fs.module = m;
        fs.entryPoint = WGPUStringView{"fs", WGPU_STRLEN};
        fs.targetCount = 1;
        fs.targets = &ct;
        WGPURenderPipelineDescriptor pd = WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT;
        pd.vertex.module = m;
        pd.vertex.entryPoint = WGPUStringView{"vs", WGPU_STRLEN};
        pd.fragment = &fs;
        s->blit = N().deviceCreateRenderPipeline(s->dev, &pd);
        s->blitFmt = sc.format;
        N().shaderModuleRelease(m);
        if (s->sampler == nullptr) {
            WGPUSamplerDescriptor smd = WGPU_SAMPLER_DESCRIPTOR_INIT;
            smd.magFilter = WGPUFilterMode_Linear;
            smd.minFilter = WGPUFilterMode_Linear;
            s->sampler = N().deviceCreateSampler(s->dev, &smd);
        }
    }
    return true;
}

// A window: draw the slot into the surface's texture, scaled to fit when
// the ring is an old size, and present.
int presentWindow(Scan* s, int i, char* err, size_t nerr) {
    if (!configure(s, err, nerr)) return -1;
    WGPUSurfaceTexture st = WGPU_SURFACE_TEXTURE_INIT;
    N().surfaceGetCurrentTexture(s->surface, &st);
    if (st.texture == nullptr || (st.status != WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal &&
                                  st.status != WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal)) {
        if (st.texture != nullptr) N().textureRelease(st.texture);
        // An out-of-date surface is configured again on the next present.
        s->sw = 0;
        return 0;
    }
    WGPUTextureView dstv = N().textureCreateView(st.texture, nullptr);
    WGPUTextureView srcv = N().textureCreateView(s->ring[i], nullptr);
    WGPUBindGroupEntry be[2] = {WGPU_BIND_GROUP_ENTRY_INIT, WGPU_BIND_GROUP_ENTRY_INIT};
    be[0].binding = 0;
    be[0].textureView = srcv;
    be[1].binding = 1;
    be[1].sampler = s->sampler;
    WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
    bgd.layout = N().renderPipelineGetBindGroupLayout(s->blit, 0);
    bgd.entryCount = 2;
    bgd.entries = be;
    WGPUBindGroup bg = N().deviceCreateBindGroup(s->dev, &bgd);
    WGPUCommandEncoder enc = N().deviceCreateCommandEncoder(s->dev, nullptr);
    WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
    ca.view = dstv;
    ca.loadOp = WGPULoadOp_Clear;
    ca.storeOp = WGPUStoreOp_Store;
    WGPURenderPassDescriptor rpd = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
    rpd.colorAttachmentCount = 1;
    rpd.colorAttachments = &ca;
    WGPURenderPassEncoder pass = N().commandEncoderBeginRenderPass(enc, &rpd);
    N().renderPassEncoderSetPipeline(pass, s->blit);
    N().renderPassEncoderSetBindGroup(pass, 0, bg, 0, nullptr);
    N().renderPassEncoderDraw(pass, 3, 1, 0, 0);
    N().renderPassEncoderEnd(pass);
    WGPUCommandBuffer cmd = N().commandEncoderFinish(enc, nullptr);
    WGPUQueue q = N().deviceGetQueue(s->dev);
    N().queueSubmit(q, 1, &cmd);
    N().surfacePresent(s->surface);
    N().queueRelease(q);
    N().commandBufferRelease(cmd);
    N().renderPassEncoderRelease(pass);
    N().commandEncoderRelease(enc);
    N().bindGroupRelease(bg);
    N().bindGroupLayoutRelease(bgd.layout);
    N().textureViewRelease(srcv);
    N().textureViewRelease(dstv);
    N().textureRelease(st.texture);
    return 0;
}

int present(Scan* s, int argc, const char* const* argv, char* err, size_t nerr) {
    int i = argc >= 2 ? atoi(argv[1]) : -1;
    if (i < 0 || i >= s->k || !s->injected[i] || (argc - 2) % 4 != 0) {
        seterr(err, nerr, "present takes a slot of the ring, and rectangles of 4");
        return -1;
    }
    std::vector<int> rects;
    for (int a = 2; a < argc; a++) rects.push_back(atoi(argv[a]));
    int rc = s->layer == nullptr ? presentHeadless(s, i, rects.data(), int(rects.size() / 4), err, nerr)
                                               : presentWindow(s, i, err, nerr);
    if (rc < 0) return rc;
    s->seq++;
    if (s->c->cfg.event != nullptr) {
        char b[64];
        snprintf(b, sizeof b, "frame %llu %llu", (unsigned long long)s->seq, (unsigned long long)nowNs());
        s->c->cfg.event(s->c->cfg.ctx, b);
    }
    return 0;
}

}  // namespace

int h9gpu_dawn_scanout_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    if (argc < 1) return H9GPU_EUNKNOWN;
    bool ours = strcmp(argv[0], "ring") == 0 || strcmp(argv[0], "slot") == 0 || strcmp(argv[0], "present") == 0;
    if (!ours) return H9GPU_EUNKNOWN;
    Scan* s = scanOf(c);
    if (s == nullptr) {
        seterr(err, nerr, "scanout isn't claimed");
        return -1;
    }
    sizeEvent(s);
    switch (argv[0][0]) {
        case 'r':
            return ring(s, argc, argv, err, nerr);
        case 's':
            return slot(s, argc, argv, err, nerr);
        default:
            return present(s, argc, argv, err, nerr);
    }
}

// Called on each tick, for size events while the client waits.
int h9gpu_dawn_scanout_tick(h9gpu_conn* c) {
    Scan* s = scanOf(c);
    if (s == nullptr) return 0;
    sizeEvent(s);
    return 1;
}

extern "C" int h9gpu_conn_scanout(h9gpu_conn* c, int claim, char* err, size_t nerr) {
    if (!claim) {
        Scan* s;
        {
            std::lock_guard<std::mutex> l(scansMu);
            auto it = scans().find(c);
            if (it == scans().end()) return 0;
            s = it->second;
            scans().erase(it);
        }
        h9_present_release(s);
        dropAll(s);
        delete s;
        return 0;
    }
    if (scanOf(c) != nullptr) return 0;
    Scan* s = new Scan();
    s->c = c;
    if (h9_present_claim(s, onResized, err, int(nerr)) < 0) {
        delete s;
        return -1;
    }
    s->layer = h9_present_native();
    {
        std::lock_guard<std::mutex> l(scansMu);
        scans()[c] = s;
    }
    sizeEvent(s);
    return 0;
}

// Until the presenter has scanout, a claim fails.
extern "C" __attribute__((weak)) int h9_present_claim(void*, void (*)(void*, int, int, int), char* err, int nerr) {
    seterr(err, size_t(nerr), "no screen: the presenter has no scanout");
    return -1;
}
extern "C" __attribute__((weak)) void h9_present_release(void*) {}
extern "C" __attribute__((weak)) void* h9_present_native(void) { return nullptr; }
extern "C" __attribute__((weak)) void h9_present_frame(void*, unsigned char*, int, int, long, const int*, int) {}
