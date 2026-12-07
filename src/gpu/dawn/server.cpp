// The GPU device's Dawn backend (design/gpu-device.md): h9gpu.h over
// Dawn's wire server.
//
// Each connection has a WireServer and its own Dawn instance. The
// proposal asks for one instance per process, but an instance's
// ProcessEvents ticks every device made on it and runs their callbacks
// on the calling thread, so with a shared instance one connection's
// kproc would run another's callbacks while that one is in
// HandleCommands. An instance of its own keeps every Dawn call for a
// connection on its kproc.
//
// The client is untrusted, as a renderer is in Chrome:
//   - the instance is made with unsafe APIs and testing and
//     experimental WGSL off;
//   - RequestAdapter and RequestDevice lose whatever chained structs
//     the client sent (adapter and device toggles, in particular), the
//     adapter is the one h9 picks, the features are kept to WebGPU's,
//     and the device always gets h9's toggles (no SPIR-V, validation
//     and robustness on);
//   - GetInfo tells the vendor and backend only, unless adapter_full;
//   - surfaces can't be made: the guest has no window handles to give.
//
// Accounting is in the proc table: buffer, texture, and query set
// creates charge their size through the connection's charge callback
// before calling Dawn, and the last release or a destroy gives it
// back.

#include "conn.h"

#include <dawn/dawn_proc_table.h>
#include <dawn/native/DawnNative.h>
#include <dawn/wire/WireServer.h>
#include <webgpu/webgpu.h>

#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {

void seterr(char* err, size_t nerr, const char* fmt, ...) {
    if (err == nullptr || nerr == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, nerr, fmt, ap);
    va_end(ap);
}

std::string sv(WGPUStringView s) {
    if (s.data == nullptr) return {};
    if (s.length == WGPU_STRLEN) return std::string(s.data);
    return std::string(s.data, s.length);
}

// Process-wide settings, from h9gpu_init.
struct Global {
    std::once_flag once;
    int rc = -1;
    std::string error;
    bool lowPower = false;
    WGPUBackendType backend = WGPUBackendType_Undefined;  // undefined: Dawn's default
    std::string backendName = "none";
    DawnProcTable native{};
    DawnProcTable wrapped{};
};
Global g;

// The connection whose kproc is in a h9gpu_conn_* call on this thread.
thread_local h9gpu_conn* tlsConn = nullptr;

}  // namespace

namespace {
void timeline(const char* what, uint64_t n);
}
void h9gpu_timeline(const char* what, uint64_t n) { timeline(what, n); }

namespace {

struct Scope {
    h9gpu_conn* prev;
    const Out* prevOut;
    explicit Scope(h9gpu_conn* c) : prev(tlsConn), prevOut(tlsOut) {
        tlsConn = c;
        tlsOut = c != nullptr ? &c->out : nullptr;
    }
    ~Scope() {
        tlsConn = prev;
        tlsOut = prevOut;
    }
};

// ---- H9_GPU_PROFILE ---------------------------------------------------

bool gProfile = false;
bool gTimeline = false;  // H9_GPU_PROFILE=timeline
// The profile's GPU fields, which a work-done callback on Dawn's own
// thread (Metal's) updates while the kproc reads them.
std::mutex gProfMu;

uint64_t nowNs();
void timeline(const char* what, uint64_t n) {
    if (gTimeline) fprintf(stderr, "h9tl s %llu %s %llu\n", (unsigned long long)nowNs(), what, (unsigned long long)n);
}

uint64_t nowNs() {
    return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch())
                        .count());
}

// Times one call into Dawn, adding it to a counter of the connection's
// profile, if profiling.
struct Timed {
    uint64_t* total;
    uint64_t t0;
    Timed(uint64_t h9gpu_conn::Profile::*field, uint64_t h9gpu_conn::Profile::*count) : total(nullptr), t0(0) {
        if (!gProfile || tlsConn == nullptr) return;
        total = &(tlsConn->prof.*field);
        if (count != nullptr) (tlsConn->prof.*count)++;
        t0 = nowNs();
    }
    ~Timed() {
        if (total != nullptr) *total += nowNs() - t0;
    }
};

// Every few seconds: the share of the window each part took, and per
// submit, which for llama.cpp's generation is close to per token over
// its submit batch count.
void profileReport(h9gpu_conn* c) {
    std::lock_guard<std::mutex> l(gProfMu);
    auto& p = c->prof;
    uint64_t now = nowNs();
    if (p.since == 0) {
        p = {};
        p.since = now;
        return;
    }
    uint64_t wall = now - p.since;
    if (wall < 3000000000ull) return;
    auto ms = [](uint64_t ns) { return double(ns) / 1e6; };
    double sw = double(wall) / 1e9;
    fprintf(stderr,
            "h9 gpu profile: %.1f s: %llu frames (%.0f KB/s); handle %.1f ms/s (submit %.1f, finish %.1f, "
            "bind groups %.1f, writes %.1f), tick %.1f ms/s (%llu ticks); %llu submits, %llu bind groups, "
            "%llu writes; GPU busy %.1f ms/s, submit to GPU done %.0f us on average; GPU idle %.1f ms/s, %.1f ms/s of it in %llu gaps of 1 ms or more\n",
            sw, (unsigned long long)p.frames, double(p.bytes) / 1024 / sw, ms(p.handle) / sw, ms(p.submit) / sw,
            ms(p.finish) / sw, ms(p.bindgroup) / sw, ms(p.write) / sw, ms(p.tick) / sw,
            (unsigned long long)p.ticks, (unsigned long long)p.submits, (unsigned long long)p.bindgroups,
            (unsigned long long)p.writes, ms(p.busy) / sw, p.gpudone ? double(p.gpu) / 1e3 / double(p.gpudone) : 0.0, ms(p.idle) / sw, ms(p.longidle) / sw,
            (unsigned long long)p.longidles);
    uint64_t last = p.lastdone, out = p.outstanding;
    p = {};
    p.since = now;
    p.lastdone = last;
    p.outstanding = out;
}

// ---- sizes, for the accounting --------------------------------------

struct BlockInfo {
    uint32_t bytes, w, h;
};

BlockInfo blockInfo(WGPUTextureFormat f) {
    switch (f) {
        case WGPUTextureFormat_R8Unorm:
        case WGPUTextureFormat_R8Snorm:
        case WGPUTextureFormat_R8Uint:
        case WGPUTextureFormat_R8Sint:
        case WGPUTextureFormat_Stencil8:
            return {1, 1, 1};
        case WGPUTextureFormat_R16Uint:
        case WGPUTextureFormat_R16Sint:
        case WGPUTextureFormat_R16Float:
        case WGPUTextureFormat_R16Unorm:
        case WGPUTextureFormat_R16Snorm:
        case WGPUTextureFormat_RG8Unorm:
        case WGPUTextureFormat_RG8Snorm:
        case WGPUTextureFormat_RG8Uint:
        case WGPUTextureFormat_RG8Sint:
        case WGPUTextureFormat_Depth16Unorm:
            return {2, 1, 1};
        case WGPUTextureFormat_RGBA16Uint:
        case WGPUTextureFormat_RGBA16Sint:
        case WGPUTextureFormat_RGBA16Float:
        case WGPUTextureFormat_RGBA16Unorm:
        case WGPUTextureFormat_RGBA16Snorm:
        case WGPUTextureFormat_RG32Float:
        case WGPUTextureFormat_RG32Uint:
        case WGPUTextureFormat_RG32Sint:
        case WGPUTextureFormat_Depth32FloatStencil8:
            return {8, 1, 1};
        case WGPUTextureFormat_RGBA32Float:
        case WGPUTextureFormat_RGBA32Uint:
        case WGPUTextureFormat_RGBA32Sint:
            return {16, 1, 1};
        case WGPUTextureFormat_BC1RGBAUnorm:
        case WGPUTextureFormat_BC1RGBAUnormSrgb:
        case WGPUTextureFormat_BC4RUnorm:
        case WGPUTextureFormat_BC4RSnorm:
        case WGPUTextureFormat_ETC2RGB8Unorm:
        case WGPUTextureFormat_ETC2RGB8UnormSrgb:
        case WGPUTextureFormat_ETC2RGB8A1Unorm:
        case WGPUTextureFormat_ETC2RGB8A1UnormSrgb:
        case WGPUTextureFormat_EACR11Unorm:
        case WGPUTextureFormat_EACR11Snorm:
            return {8, 4, 4};
        case WGPUTextureFormat_BC2RGBAUnorm:
        case WGPUTextureFormat_BC2RGBAUnormSrgb:
        case WGPUTextureFormat_BC3RGBAUnorm:
        case WGPUTextureFormat_BC3RGBAUnormSrgb:
        case WGPUTextureFormat_BC5RGUnorm:
        case WGPUTextureFormat_BC5RGSnorm:
        case WGPUTextureFormat_BC6HRGBUfloat:
        case WGPUTextureFormat_BC6HRGBFloat:
        case WGPUTextureFormat_BC7RGBAUnorm:
        case WGPUTextureFormat_BC7RGBAUnormSrgb:
        case WGPUTextureFormat_ETC2RGBA8Unorm:
        case WGPUTextureFormat_ETC2RGBA8UnormSrgb:
        case WGPUTextureFormat_EACRG11Unorm:
        case WGPUTextureFormat_EACRG11Snorm:
            return {16, 4, 4};
        default:
            // Every other format is 4 bytes a texel, or an ASTC format,
            // which is 16 bytes a block of at least 4x4: 4 bytes a texel
            // over-counts those, which is the safe side.
            return {4, 1, 1};
    }
}

int64_t textureBytes(const WGPUTextureDescriptor* d) {
    if (d == nullptr) return 0;
    BlockInfo b = blockInfo(d->format);
    uint64_t w = d->size.width, h = d->size.height, layers = d->size.depthOrArrayLayers;
    if (w == 0 || h == 0 || layers == 0) return 0;
    bool is3d = d->dimension == WGPUTextureDimension_3D;
    uint64_t total = 0;
    uint32_t mips = d->mipLevelCount == 0 ? 1 : d->mipLevelCount;
    if (mips > 32) mips = 32;
    for (uint32_t m = 0; m < mips; m++) {
        uint64_t mw = w >> m ? w >> m : 1, mh = h >> m ? h >> m : 1;
        uint64_t md = is3d ? (layers >> m ? layers >> m : 1) : layers;
        uint64_t bw = (mw + b.w - 1) / b.w, bh = (mh + b.h - 1) / b.h;
        total += bw * bh * md * b.bytes;
        if (total > (uint64_t(1) << 62)) break;
    }
    uint64_t samples = d->sampleCount == 0 ? 1 : d->sampleCount;
    total *= samples;
    return total > (uint64_t(1) << 62) ? int64_t(1) << 62 : int64_t(total);
}

// ---- the wrapped proc table -----------------------------------------

bool featureAllowed(WGPUFeatureName f) {
    // WebGPU's own features are numbered below 0x10000; Dawn's and
    // other vendors' extensions above. gpu-sharing adds its features on
    // the server side, not through the client's request.
    return uint32_t(f) > 0 && uint32_t(f) < 0x10000;
}

struct AdapterReq {
    WGPURequestAdapterCallbackInfo orig;
};

WGPUFuture wInstanceRequestAdapter(WGPUInstance instance, const WGPURequestAdapterOptions* options,
                                   WGPURequestAdapterCallbackInfo info) {
    WGPURequestAdapterOptions o = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
    if (options != nullptr) {
        o.featureLevel = options->featureLevel;
    }
    o.nextInChain = nullptr;  // no adapter toggles from the guest
    o.powerPreference = g.lowPower ? WGPUPowerPreference_LowPower : WGPUPowerPreference_HighPerformance;
    o.forceFallbackAdapter = false;
    o.backendType = g.backend;
    o.compatibleSurface = nullptr;
    return g.native.instanceRequestAdapter(instance, &o, info);
}

void wAdapterGetFeatures(WGPUAdapter adapter, WGPUSupportedFeatures* features) {
    g.native.adapterGetFeatures(adapter, features);
    if (features == nullptr || features->features == nullptr) return;
    // Filter in place: the array is Dawn's, freed by its own free call,
    // which only needs the pointer.
    auto* list = const_cast<WGPUFeatureName*>(features->features);
    size_t n = 0;
    for (size_t i = 0; i < features->featureCount; i++) {
        if (featureAllowed(list[i])) list[n++] = list[i];
    }
    features->featureCount = n;
}

WGPUBool wAdapterHasFeature(WGPUAdapter adapter, WGPUFeatureName f) {
    return featureAllowed(f) && g.native.adapterHasFeature(adapter, f);
}

void wDeviceGetFeatures(WGPUDevice device, WGPUSupportedFeatures* features) {
    g.native.deviceGetFeatures(device, features);
    if (features == nullptr || features->features == nullptr) return;
    auto* list = const_cast<WGPUFeatureName*>(features->features);
    size_t n = 0;
    for (size_t i = 0; i < features->featureCount; i++) {
        if (featureAllowed(list[i])) list[n++] = list[i];
    }
    features->featureCount = n;
}

void blankInfo(WGPUAdapterInfo* info) {
    // What a browser tells a page: the vendor and the backend. The
    // strings are Dawn's, freed by AdapterInfoFreeMembers, so they are
    // cut to empty rather than replaced.
    info->device.length = 0;
    info->description.length = 0;
    info->deviceID = 0;
}

WGPUStatus wAdapterGetInfo(WGPUAdapter adapter, WGPUAdapterInfo* info) {
    WGPUStatus s = g.native.adapterGetInfo(adapter, info);
    if (s == WGPUStatus_Success && info != nullptr && (tlsConn == nullptr || !tlsConn->cfg.adapter_full)) {
        blankInfo(info);
    }
    return s;
}

WGPUStatus wDeviceGetAdapterInfo(WGPUDevice device, WGPUAdapterInfo* info) {
    WGPUStatus s = g.native.deviceGetAdapterInfo(device, info);
    if (s == WGPUStatus_Success && info != nullptr && (tlsConn == nullptr || !tlsConn->cfg.adapter_full)) {
        blankInfo(info);
    }
    return s;
}

struct DeviceReq {
    h9gpu_conn* conn;
    WGPURequestDeviceCallbackInfo orig;
};
struct LostReq {
    h9gpu_conn* conn;
    WGPUDeviceLostCallbackInfo orig;
};

void onRequestDevice(WGPURequestDeviceStatus status, WGPUDevice device, WGPUStringView message, void* u1,
                     void*) {
    std::unique_ptr<DeviceReq> r(static_cast<DeviceReq*>(u1));
    if (status == WGPURequestDeviceStatus_Success && device != nullptr && r->conn != nullptr) {
        r->conn->devices.insert(device);
    }
    r->orig.callback(status, device, message, r->orig.userdata1, r->orig.userdata2);
}

void onDeviceLost(WGPUDevice const* device, WGPUDeviceLostReason reason, WGPUStringView message, void* u1,
                  void*) {
    std::unique_ptr<LostReq> r(static_cast<LostReq*>(u1));
    // Destroyed is the client's own device.Destroy(), and
    // CallbackCancelled the server going away: neither is a lost GPU.
    if (r->conn != nullptr && reason != WGPUDeviceLostReason_Destroyed &&
        reason != WGPUDeviceLostReason_CallbackCancelled) {
        std::string m = sv(message);
        r->conn->setLost(m.empty() ? "device lost" : m);
    }
    if (r->orig.callback != nullptr) {
        r->orig.callback(device, reason, message, r->orig.userdata1, r->orig.userdata2);
    }
}

const char* const kDeviceEnabledToggles[] = {"disallow_spirv"};
const char* const kDeviceDisabledToggles[] = {
    "skip_validation",       "disable_robustness",       "dump_shaders",
    "disable_symbol_renaming", "disable_lazy_clear_for_mapped_at_creation_buffer",
};

// H9_GPU_UNSAFE=1 in h9's environment, for measuring only: the toggles
// llama.cpp asks for natively, which take away the shader checks that keep
// a guest inside its own buffers and workgroup memory.
const char* const kUnsafeEnabledToggles[] = {"disallow_spirv", "disable_robustness", "disable_workgroup_init",
                                             "disable_polyfills_on_integer_div_and_mod"};
const char* const kUnsafeDisabledToggles[] = {
    "skip_validation", "dump_shaders", "disable_symbol_renaming",
    "disable_lazy_clear_for_mapped_at_creation_buffer",
};

bool unsafeToggles() {
    static const bool on = [] {
        const char* e = getenv("H9_GPU_UNSAFE");
        bool v = e != nullptr && *e != 0 && strcmp(e, "0") != 0;
        if (v) fprintf(stderr, "h9 gpu: H9_GPU_UNSAFE: shaders run without robustness checks\n");
        return v;
    }();
    return on;
}

WGPUFuture wAdapterRequestDevice(WGPUAdapter adapter, const WGPUDeviceDescriptor* descriptor,
                                 WGPURequestDeviceCallbackInfo info) {
    h9gpu_conn* c = tlsConn;
    WGPUDeviceDescriptor d = WGPU_DEVICE_DESCRIPTOR_INIT;
    if (descriptor != nullptr) d = *descriptor;

    // Refuse features outside the allowlist, as an unsupported one.
    for (size_t i = 0; i < d.requiredFeatureCount; i++) {
        if (!featureAllowed(d.requiredFeatures[i])) {
            // Ask Dawn for a device it must refuse, so the error reaches
            // the client through the normal callback and future.
            static const WGPUFeatureName bad[] = {WGPUFeatureName(0x7FFFFFFE)};
            d.requiredFeatures = bad;
            d.requiredFeatureCount = 1;
            break;
        }
    }

    // gpu-sharing's features, which only h9 uses: the guest can't ask for
    // them, and doesn't see them.
    std::vector<WGPUFeatureName> feats(d.requiredFeatures, d.requiredFeatures + d.requiredFeatureCount);
    if (d.requiredFeatureCount == 0 || featureAllowed(d.requiredFeatures[0])) {
        h9gpu_dawn_sharing_features(adapter, feats);
        d.requiredFeatures = feats.data();
        d.requiredFeatureCount = feats.size();
    }

    // h9's toggles, and nothing the client chained.
    WGPUDawnTogglesDescriptor toggles = WGPU_DAWN_TOGGLES_DESCRIPTOR_INIT;
    toggles.enabledToggles = kDeviceEnabledToggles;
    toggles.enabledToggleCount = sizeof kDeviceEnabledToggles / sizeof kDeviceEnabledToggles[0];
    toggles.disabledToggles = kDeviceDisabledToggles;
    toggles.disabledToggleCount = sizeof kDeviceDisabledToggles / sizeof kDeviceDisabledToggles[0];
    if (unsafeToggles()) {
        toggles.enabledToggles = kUnsafeEnabledToggles;
        toggles.enabledToggleCount = sizeof kUnsafeEnabledToggles / sizeof kUnsafeEnabledToggles[0];
        toggles.disabledToggles = kUnsafeDisabledToggles;
        toggles.disabledToggleCount = sizeof kUnsafeDisabledToggles / sizeof kUnsafeDisabledToggles[0];
    }
    d.nextInChain = &toggles.chain;

    auto* lr = new LostReq{c, d.deviceLostCallbackInfo};
    d.deviceLostCallbackInfo.callback = onDeviceLost;
    d.deviceLostCallbackInfo.userdata1 = lr;
    d.deviceLostCallbackInfo.userdata2 = nullptr;

    auto* r = new DeviceReq{c, info};
    WGPURequestDeviceCallbackInfo mine = info;
    mine.callback = onRequestDevice;
    mine.userdata1 = r;
    mine.userdata2 = nullptr;
    return g.native.adapterRequestDevice(adapter, &d, mine);
}

WGPUDevice wAdapterCreateDevice(WGPUAdapter, const WGPUDeviceDescriptor*) {
    return nullptr;  // only RequestDevice, which the wrapper above checks
}

WGPUSurface wInstanceCreateSurface(WGPUInstance, const WGPUSurfaceDescriptor*) {
    return nullptr;  // a guest has no window handles; gpu-screen presents
}

void wDeviceRelease(WGPUDevice device) {
    if (tlsConn != nullptr) tlsConn->devices.erase(device);
    g.native.deviceRelease(device);
}

WGPUBuffer wDeviceCreateBuffer(WGPUDevice device, const WGPUBufferDescriptor* desc) {
    h9gpu_conn* c = tlsConn;
    int64_t bytes = desc != nullptr ? int64_t(desc->size > (uint64_t(1) << 62) ? uint64_t(1) << 62 : desc->size) : 0;
    if (c != nullptr && bytes > 0 && !c->charge(bytes)) {
        g.native.deviceInjectError(device, WGPUErrorType_OutOfMemory,
                                   WGPUStringView{"h9: buffer is over --gpu-memory", WGPU_STRLEN});
        WGPUBufferDescriptor e = *desc;
        e.mappedAtCreation = false;
        return g.native.deviceCreateErrorBuffer(device, &e);
    }
    WGPUBuffer b = g.native.deviceCreateBuffer(device, desc);
    if (c != nullptr && bytes > 0) c->track(b, bytes);
    return b;
}

WGPUTexture wDeviceCreateTexture(WGPUDevice device, const WGPUTextureDescriptor* desc) {
    h9gpu_conn* c = tlsConn;
    int64_t bytes = textureBytes(desc);
    if (c != nullptr && bytes > 0 && !c->charge(bytes)) {
        g.native.deviceInjectError(device, WGPUErrorType_OutOfMemory,
                                   WGPUStringView{"h9: texture is over --gpu-memory", WGPU_STRLEN});
        return g.native.deviceCreateErrorTexture(device, desc);
    }
    WGPUTexture t = g.native.deviceCreateTexture(device, desc);
    if (c != nullptr && bytes > 0) c->track(t, bytes);
    return t;
}

WGPUQuerySet wDeviceCreateQuerySet(WGPUDevice device, const WGPUQuerySetDescriptor* desc) {
    h9gpu_conn* c = tlsConn;
    int64_t bytes = desc != nullptr ? int64_t(desc->count) * 8 : 0;
    if (c != nullptr && bytes > 0 && !c->charge(bytes)) {
        // Dawn has no error query set; this one is at most 32 KiB
        // (4096 queries), made but not charged, behind the OOM error.
        g.native.deviceInjectError(device, WGPUErrorType_OutOfMemory,
                                   WGPUStringView{"h9: query set is over --gpu-memory", WGPU_STRLEN});
        return g.native.deviceCreateQuerySet(device, desc);
    }
    WGPUQuerySet q = g.native.deviceCreateQuerySet(device, desc);
    if (c != nullptr && bytes > 0) c->track(q, bytes);
    return q;
}

#define WRAP_LIFE(T, name)                                     \
    void w##name##AddRef(T o) {                                \
        if (tlsConn != nullptr) tlsConn->addRef((void*)o);     \
        g.native.name##AddRef(o);                              \
    }                                                          \
    void w##name##Release(T o) {                               \
        if (tlsConn != nullptr) tlsConn->release((void*)o);    \
        g.native.name##Release(o);                             \
    }                                                          \
    void w##name##Destroy(T o) {                               \
        if (tlsConn != nullptr) tlsConn->destroy((void*)o);    \
        g.native.name##Destroy(o);                             \
    }

#define bufferAddRef bufferAddRef
WRAP_LIFE(WGPUBuffer, buffer)
WRAP_LIFE(WGPUTexture, texture)
WRAP_LIFE(WGPUQuerySet, querySet)

void wQueueSubmit(WGPUQueue q, size_t n, const WGPUCommandBuffer* cbs) {
    Timed t(&h9gpu_conn::Profile::submit, &h9gpu_conn::Profile::submits);
    g.native.queueSubmit(q, n, cbs);
    if (!gProfile || tlsConn == nullptr) return;
    // How long the GPU takes from this submit to its work done, which is
    // the GPU's own time plus any queueing behind earlier submits.
    WGPUQueueWorkDoneCallbackInfo info = {};
    // Spontaneous, so that on Metal it runs when the GPU finishes rather
    // than at the next tick.
    info.mode = WGPUCallbackMode_AllowSpontaneous;
    info.callback = [](WGPUQueueWorkDoneStatus status, WGPUStringView, void* c, void* t0) {
        if (status != WGPUQueueWorkDoneStatus_Success) return;
        std::lock_guard<std::mutex> l(gProfMu);
        auto& p = static_cast<h9gpu_conn*>(c)->prof;
        uint64_t now = nowNs(), start = uint64_t(reinterpret_cast<uintptr_t>(t0));
        p.gpu += now - start;
        p.gpudone++;
        // The queue runs in order, so the GPU was busy from the later of
        // this submit and the one before it finishing.
        p.busy += now - std::max(start, std::min(p.lastdone, now));
        p.lastdone = now;
        if (p.outstanding > 0) p.outstanding--;
        timeline("done", p.outstanding);
    };
    info.userdata1 = tlsConn;
    std::unique_lock<std::mutex> l(gProfMu);
    uint64_t now = nowNs();
    auto& p = tlsConn->prof;
    // Idle: the queue had finished everything before this submit.
    if (p.lastdone != 0 && p.outstanding == 0 && now > p.lastdone) {
        uint64_t gap = now - p.lastdone;
        p.idle += gap;
        if (gap >= 1000000) {
            p.longidle += gap;
            p.longidles++;
        }
    }
    p.outstanding++;
    timeline("submit", p.outstanding);
    info.userdata2 = reinterpret_cast<void*>(uintptr_t(now));
    l.unlock();
    g.native.queueOnSubmittedWorkDone(q, info);
}

WGPUCommandBuffer wCommandEncoderFinish(WGPUCommandEncoder e, const WGPUCommandBufferDescriptor* d) {
    Timed t(&h9gpu_conn::Profile::finish, nullptr);
    return g.native.commandEncoderFinish(e, d);
}

WGPUBindGroup wDeviceCreateBindGroup(WGPUDevice dev, const WGPUBindGroupDescriptor* d) {
    Timed t(&h9gpu_conn::Profile::bindgroup, &h9gpu_conn::Profile::bindgroups);
    return g.native.deviceCreateBindGroup(dev, d);
}

// The guest's work-done and map requests, for the timeline: when each
// was asked for and when Dawn answered it.
struct Answer {
    const char* what;
    WGPUQueueWorkDoneCallbackInfo wd;
    WGPUBufferMapCallbackInfo map;
};

WGPUFuture wQueueOnSubmittedWorkDone(WGPUQueue q, WGPUQueueWorkDoneCallbackInfo info) {
    if (!gTimeline) return g.native.queueOnSubmittedWorkDone(q, info);
    timeline("askdone", 0);
    auto* a = new Answer{"donecb", info, {}};
    WGPUQueueWorkDoneCallbackInfo w = info;
    w.userdata1 = a;
    w.userdata2 = nullptr;
    w.callback = [](WGPUQueueWorkDoneStatus st, WGPUStringView m, void* u, void*) {
        std::unique_ptr<Answer> a(static_cast<Answer*>(u));
        timeline(a->what, uint64_t(st));
        if (a->wd.callback != nullptr) a->wd.callback(st, m, a->wd.userdata1, a->wd.userdata2);
    };
    return g.native.queueOnSubmittedWorkDone(q, w);
}

WGPUFuture wBufferMapAsync(WGPUBuffer b, WGPUMapMode mode, size_t off, size_t n, WGPUBufferMapCallbackInfo info) {
    if (!gTimeline) return g.native.bufferMapAsync(b, mode, off, n, info);
    timeline("askmap", n);
    auto* a = new Answer{"mapcb", {}, info};
    WGPUBufferMapCallbackInfo w = info;
    w.userdata1 = a;
    w.userdata2 = nullptr;
    w.callback = [](WGPUMapAsyncStatus st, WGPUStringView m, void* u, void*) {
        std::unique_ptr<Answer> a(static_cast<Answer*>(u));
        timeline(a->what, uint64_t(st));
        if (a->map.callback != nullptr) a->map.callback(st, m, a->map.userdata1, a->map.userdata2);
    };
    return g.native.bufferMapAsync(b, mode, off, n, w);
}

const void* wBufferGetConstMappedRange(WGPUBuffer b, size_t off, size_t n) {
    if (!gTimeline) return g.native.bufferGetConstMappedRange(b, off, n);
    timeline("getrange", n);
    const void* r = g.native.bufferGetConstMappedRange(b, off, n);
    timeline("gotrange", n);
    return r;
}

void wQueueWriteBuffer(WGPUQueue q, WGPUBuffer b, uint64_t off, const void* data, size_t n) {
    timeline("write", n);
    Timed t(&h9gpu_conn::Profile::write, &h9gpu_conn::Profile::writes);
    g.native.queueWriteBuffer(q, b, off, data, n);
}

// The wire's map data, copied with memcpy. Dawn's own inline transfer
// service copies a readback into the return frame a byte at a time
// (std::ranges::copy into volatile bytes): for llama.cpp's 600 KB of logits a
// token. The format is the inline service's, raw bytes, so the client's
// inline service reads it. H9_GPU_COPY=dawn uses Dawn's.
class CopyTransfer final : public dawn::wire::server::MemoryTransferService {
  public:
    class Handle final : public MemoryHandle {
      public:
        size_t GetSerializeDataUpdateSize(size_t, size_t size) const override { return size; }
        void SerializeDataUpdate(std::span<volatile std::byte> out, size_t, size_t size,
                                 std::span<const std::byte> data) const override {
            if (size > out.size() || size > data.size()) return;
            timeline("copy", size);
            // The frame's own memory, which only this thread writes now.
            memcpy(const_cast<std::byte*>(out.data()), data.data(), size);
            timeline("copied", size);
        }
        bool DeserializeDataUpdate(std::span<const std::byte> in, size_t, size_t size,
                                   std::span<std::byte> target) override {
            if (size > in.size() || size > target.size()) return false;
            memcpy(target.data(), in.data(), size);
            return true;
        }
    };
    // The inline service's handle is a 64-bit shared memory id, 0 for none;
    // h9 has no shared memory manager, so every handle is inline.
    std::unique_ptr<MemoryHandle> DeserializeMemoryHandle(std::span<const std::byte> creation) override {
        if (creation.size() != sizeof(uint64_t)) return nullptr;
        return std::make_unique<Handle>();
    }
};

bool useCopyTransfer() {
    const char* e = getenv("H9_GPU_COPY");
    return e == nullptr || strcmp(e, "dawn") != 0;
}

bool useSpontaneous() {
#if defined(__APPLE__)
    const char* e = getenv("H9_GPU_SPONTANEOUS");
    return e == nullptr || strcmp(e, "0") != 0;
#else
    return false;
#endif
}

void initProcs() {
    const char* pe = getenv("H9_GPU_PROFILE");
    gProfile = pe != nullptr && *pe != 0 && strcmp(pe, "0") != 0;
    gTimeline = pe != nullptr && strcmp(pe, "timeline") == 0;
    g.native = dawn::native::GetProcs();
    g.wrapped = g.native;
    DawnProcTable& p = g.wrapped;
    p.instanceRequestAdapter = wInstanceRequestAdapter;
    p.instanceCreateSurface = wInstanceCreateSurface;
    p.adapterGetFeatures = wAdapterGetFeatures;
    p.adapterHasFeature = wAdapterHasFeature;
    p.adapterGetInfo = wAdapterGetInfo;
    p.adapterRequestDevice = wAdapterRequestDevice;
    p.adapterCreateDevice = wAdapterCreateDevice;
    p.deviceGetFeatures = wDeviceGetFeatures;
    p.deviceGetAdapterInfo = wDeviceGetAdapterInfo;
    p.deviceRelease = wDeviceRelease;
    p.deviceCreateBuffer = wDeviceCreateBuffer;
    p.deviceCreateTexture = wDeviceCreateTexture;
    p.deviceCreateQuerySet = wDeviceCreateQuerySet;
    p.bufferAddRef = wbufferAddRef;
    p.bufferRelease = wbufferRelease;
    p.bufferDestroy = wbufferDestroy;
    p.textureAddRef = wtextureAddRef;
    p.textureRelease = wtextureRelease;
    p.textureDestroy = wtextureDestroy;
    p.querySetAddRef = wquerySetAddRef;
    p.querySetRelease = wquerySetRelease;
    p.querySetDestroy = wquerySetDestroy;
    p.queueSubmit = wQueueSubmit;
    p.commandEncoderFinish = wCommandEncoderFinish;
    p.deviceCreateBindGroup = wDeviceCreateBindGroup;
    p.queueWriteBuffer = wQueueWriteBuffer;
    p.queueOnSubmittedWorkDone = wQueueOnSubmittedWorkDone;
    p.bufferMapAsync = wBufferMapAsync;
    p.bufferGetConstMappedRange = wBufferGetConstMappedRange;
}

const char* const kInstanceDisabledToggles[] = {
    "allow_unsafe_apis",
    "expose_wgsl_testing_features",
    "expose_wgsl_experimental_features",
};

WGPUInstance newInstance() {
    WGPUDawnTogglesDescriptor toggles = WGPU_DAWN_TOGGLES_DESCRIPTOR_INIT;
    toggles.disabledToggles = kInstanceDisabledToggles;
    toggles.disabledToggleCount = sizeof kInstanceDisabledToggles / sizeof kInstanceDisabledToggles[0];
    WGPUInstanceDescriptor d = WGPU_INSTANCE_DESCRIPTOR_INIT;
    d.nextInChain = &toggles.chain;
    return g.native.createInstance(&d);
}

const char* backendName(WGPUBackendType t) {
    switch (t) {
        case WGPUBackendType_Null: return "null";
        case WGPUBackendType_Vulkan: return "vulkan";
        case WGPUBackendType_Metal: return "metal";
        case WGPUBackendType_D3D12: return "d3d12";
        case WGPUBackendType_D3D11: return "d3d11";
        case WGPUBackendType_OpenGL: return "opengl";
        case WGPUBackendType_OpenGLES: return "opengles";
        default: return "unknown";
    }
}

const char* vendorName(uint32_t id) {
    switch (id) {
        case 0x1002: return "amd";
        case 0x106b: return "apple";
        case 0x10de: return "nvidia";
        case 0x8086: return "intel";
        case 0x13b5: return "arm";
        case 0x5143: return "qualcomm";
        case 0x1414: return "microsoft";
        case 0x1ae0: return "google";
        case 0x10005: return "mesa";
        default: return nullptr;
    }
}

// Picks the adapter once, so h9gpu_init can fail with Dawn's reason
// (no Vulkan driver, say) before any connection is made.
void doInit() {
    initProcs();
    const char* be = getenv("H9_GPU_BACKEND");  // host tests: null or vulkan
    if (be != nullptr && strcmp(be, "null") == 0) g.backend = WGPUBackendType_Null;
    if (be != nullptr && strcmp(be, "vulkan") == 0) g.backend = WGPUBackendType_Vulkan;

    WGPUInstance inst = newInstance();
    if (inst == nullptr) {
        g.error = "dawn: can't create an instance";
        return;
    }
    struct R {
        WGPUAdapter a = nullptr;
        std::string msg;
        bool done = false;
    } r;
    WGPURequestAdapterOptions o = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
    o.powerPreference = g.lowPower ? WGPUPowerPreference_LowPower : WGPUPowerPreference_HighPerformance;
    o.backendType = g.backend;
    WGPURequestAdapterCallbackInfo cb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
    cb.mode = WGPUCallbackMode_AllowProcessEvents;
    cb.callback = [](WGPURequestAdapterStatus s, WGPUAdapter a, WGPUStringView m, void* u, void*) {
        R* r = static_cast<R*>(u);
        r->done = true;
        if (s == WGPURequestAdapterStatus_Success) r->a = a;
        else r->msg = sv(m);
    };
    cb.userdata1 = &r;
    g.native.instanceRequestAdapter(inst, &o, cb);
    for (int i = 0; i < 1000 && !r.done; i++) g.native.instanceProcessEvents(inst);
    if (r.a == nullptr) {
        g.error = r.msg.empty() ? "dawn: no GPU adapter" : "dawn: " + r.msg;
        g.native.instanceRelease(inst);
        return;
    }
    WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
    g.native.adapterGetInfo(r.a, &info);
    g.backendName = backendName(info.backendType);
    g.native.adapterInfoFreeMembers(info);
    g.native.adapterRelease(r.a);
    g.native.instanceRelease(inst);
    g.rc = 0;
}

}  // namespace

const DawnProcTable& h9gpu_dawn_native_procs() { return g.native; }

extern "C" {

int h9gpu_init(const h9gpu_config* cfg, char* err, size_t nerr) {
    if (cfg != nullptr) g.lowPower = cfg->low_power != 0;
    std::call_once(g.once, doInit);
    if (g.rc != 0) seterr(err, nerr, "%s", g.error.c_str());
    return g.rc;
}

// The Dawn commit the library was built from, as 40 lowercase hex
// digits: the proc table's copy of dawn::kDawnVersion, the same bytes
// the guest library reports in ctl's version.
const char* h9gpu_revision(void) {
    static char rev[41];
    static std::once_flag once;
    std::call_once(once, [] {
        DawnProcTable p = dawn::native::GetProcs();
        for (int i = 0; i < 20; i++) snprintf(rev + 2 * i, 3, "%02x", unsigned(p.version[i]));
    });
    return rev;
}

const char* h9gpu_backend(void) { return g.backendName.c_str(); }

h9gpu_conn* h9gpu_conn_new(const h9gpu_conn_config* cfg, char* err, size_t nerr) {
    if (g.rc != 0) {
        seterr(err, nerr, "%s", g.error.empty() ? "gpu: not initialized" : g.error.c_str());
        return nullptr;
    }
    auto c = std::make_unique<h9gpu_conn>();
    if (cfg != nullptr) c->cfg = *cfg;
    c->instance = newInstance();
    if (c->instance == nullptr) {
        seterr(err, nerr, "dawn: can't create an instance");
        return nullptr;
    }
    dawn::wire::WireServerDescriptor d;
    d.procs = &g.wrapped;
    d.serializer = &c->out;
    // Callbacks run when Dawn has the result, on its own thread where the
    // backend completes work spontaneously (Metal), rather than at #G's
    // next tick; out wakes the kproc to send their frames. Vulkan
    // completes work only in ProcessEvents, where spontaneous callbacks
    // only cost each one a flush of its own.
    // H9_GPU_SPONTANEOUS=0 turns them off, for comparing.
    d.useSpontaneousCallbacks = useSpontaneous();
    if (useCopyTransfer()) {
        c->transfer = std::make_unique<CopyTransfer>();
        d.memoryTransferService = c->transfer.get();
    }
    c->out.wake = c->cfg.wake;
    c->out.wakectx = c->cfg.ctx;
    c->server = std::make_unique<dawn::wire::WireServer>(d);
    return c.release();
}

int h9gpu_conn_inject(h9gpu_conn* c, uint32_t id, uint32_t gen, char* err, size_t nerr) {
    Scope s(c);
    if (c->injected) {
        seterr(err, nerr, "instance already injected");
        return -1;
    }
    if (!c->server->InjectInstance(c->instance, dawn::wire::Handle{id, gen})) {
        seterr(err, nerr, "bad instance handle %u %u", id, gen);
        return -1;
    }
    c->injected = true;
    c->drain();
    return 0;
}

int h9gpu_conn_handle(h9gpu_conn* c, const uint8_t* frame, size_t len, char* err, size_t nerr) {
    Scope s(c);
    if (!c->injected) {
        seterr(err, nerr, "no instance injected");
        return -1;
    }
    uint64_t t0 = gProfile ? nowNs() : 0;
    timeline("frame", len);
    bool ok = c->server->HandleCommands(
        std::span<const volatile std::byte>(reinterpret_cast<const volatile std::byte*>(frame), len));
    if (gProfile) {
        c->prof.handle += nowNs() - t0;
        timeline("handled", len);
        c->prof.frames++;
        c->prof.bytes += len;
    }
    c->drain();
    if (!ok) {
        seterr(err, nerr, "dawn wire: malformed commands");
        c->setLost("protocol error");
        return -1;
    }
    return 0;
}

int h9gpu_conn_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    Scope s(c);
    c->reply.clear();
    int rc = h9gpu_dawn_sharing_ctl(c, argc, argv, err, nerr);
    if (rc == H9GPU_EUNKNOWN) rc = h9gpu_dawn_scanout_ctl(c, argc, argv, err, nerr);
    c->drain();
    return rc;
}

size_t h9gpu_conn_reply(h9gpu_conn* c, char* buf, size_t n) {
    size_t len = c->reply.size() < n ? c->reply.size() : n;
    memcpy(buf, c->reply.data(), len);
    c->reply.clear();
    return len;
}

int h9gpu_conn_tick(h9gpu_conn* c) {
    Scope s(c);
    uint64_t t0 = gProfile ? nowNs() : 0;
    timeline("tick", 0);
    bool busy = dawn::native::InstanceProcessEvents(c->instance);
    timeline("ticked", busy ? 1 : 0);
    if (gProfile) {
        c->prof.tick += nowNs() - t0;
        c->prof.ticks++;
        profileReport(c);
    }
    busy = h9gpu_dawn_scanout_tick(c) != 0 || busy;
    c->drain();
    return busy ? 1 : 0;
}

int h9gpu_conn_adapter(h9gpu_conn* c, char* buf, size_t n) {
    // The adapter the client would get: h9's pick on this connection's
    // instance. Asked for synchronously, like doInit.
    Scope s(c);
    if (buf == nullptr || n == 0) return 0;
    WGPURequestAdapterOptions o = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
    o.powerPreference = g.lowPower ? WGPUPowerPreference_LowPower : WGPUPowerPreference_HighPerformance;
    o.backendType = g.backend;
    struct R {
        WGPUAdapter a = nullptr;
        bool done = false;
    } r;
    WGPURequestAdapterCallbackInfo cb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
    cb.mode = WGPUCallbackMode_AllowProcessEvents;
    cb.callback = [](WGPURequestAdapterStatus st, WGPUAdapter a, WGPUStringView, void* u, void*) {
        R* r = static_cast<R*>(u);
        r->done = true;
        if (st == WGPURequestAdapterStatus_Success) r->a = a;
    };
    cb.userdata1 = &r;
    g.native.instanceRequestAdapter(c->instance, &o, cb);
    for (int i = 0; i < 1000 && !r.done; i++) g.native.instanceProcessEvents(c->instance);
    int len;
    if (r.a == nullptr) {
        len = snprintf(buf, n, "%s none", g.backendName.c_str());
    } else {
        WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
        g.native.adapterGetInfo(r.a, &info);
        const char* v = vendorName(info.vendorID);
        std::string vendor = v != nullptr ? v : sv(info.vendor);
        if (vendor.empty()) vendor = "unknown";
        if (c->cfg.adapter_full) {
            len = snprintf(buf, n, "%s %s %s %s", backendName(info.backendType), vendor.c_str(),
                           sv(info.device).c_str(), sv(info.description).c_str());
        } else {
            len = snprintf(buf, n, "%s %s", backendName(info.backendType), vendor.c_str());
        }
        g.native.adapterInfoFreeMembers(info);
        g.native.adapterRelease(r.a);
    }
    c->drain();
    if (len < 0) return 0;
    return size_t(len) >= n ? int(n - 1) : len;
}

const char* h9gpu_conn_lost(h9gpu_conn* c) {
    std::lock_guard<std::mutex> l(c->lostMu);
    return c->lost.empty() ? nullptr : c->lost.c_str();
}

void h9gpu_conn_free(h9gpu_conn* c) {
    if (c == nullptr) return;
    {
        std::lock_guard<std::mutex> l(c->out.mu);
        c->out.wake = nullptr;
    }
    {
        Scope s(c);
        // Shared textures end their access while their devices live.
        h9gpu_dawn_sharing_free(c);
        // Destroy the devices first, so their memory goes now even if
        // something inside Dawn still holds a reference.
        for (WGPUDevice d : std::vector<WGPUDevice>(c->devices.begin(), c->devices.end())) {
            g.native.deviceDestroy(d);
        }
        c->server.reset();
        dawn::native::InstanceProcessEvents(c->instance);
        g.native.instanceRelease(c->instance);
        c->instance = nullptr;
        // Whatever is still charged (objects Dawn released after the
        // server's references) goes back now.
        if (c->held != 0) c->charge(-c->held);
        c->charged.clear();
    }
    delete c;
}

}  // extern "C"

// Replaced by sharing.cpp's where it's built.
__attribute__((weak)) int h9gpu_dawn_sharing_ctl(h9gpu_conn*, int, const char* const*, char*, size_t) {
    return H9GPU_EUNKNOWN;
}
__attribute__((weak)) void h9gpu_dawn_sharing_features(WGPUAdapter, std::vector<WGPUFeatureName>&) {}
__attribute__((weak)) void h9gpu_dawn_sharing_released(h9gpu_conn*, void*) {}
__attribute__((weak)) void h9gpu_dawn_sharing_free(h9gpu_conn*) {}

// Replaced by scanout.cpp's, once gpu-screen's commands are built.
__attribute__((weak)) int h9gpu_dawn_scanout_ctl(h9gpu_conn*, int, const char* const*, char*, size_t) {
    return H9GPU_EUNKNOWN;
}
