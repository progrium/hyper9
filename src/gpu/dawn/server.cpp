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

#include "../h9gpu.h"

#include <dawn/dawn_proc_table.h>
#include <dawn/native/DawnNative.h>
#include <dawn/wire/WireServer.h>
#include <webgpu/webgpu.h>

#include <cstdarg>
#include <cstdio>
#include <cstdlib>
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

struct Out final : dawn::wire::CommandSerializer {
    // Return frames, handed to cfg.out only from inside a conn call on
    // the kproc. Dawn can serialize a callback from another thread (an
    // AllowSpontaneous callback on a worker), so this is locked.
    std::mutex mu;
    std::vector<std::byte> cur;
    std::vector<std::vector<std::byte>> ready;

    Out() { cur.reserve(H9GPU_FRAME_MAX); }

    size_t GetMaximumAllocationSize() const override { return H9GPU_FRAME_MAX; }

    std::optional<std::span<volatile std::byte>> GetCommandSpace(size_t size) override {
        std::lock_guard<std::mutex> l(mu);
        if (size > H9GPU_FRAME_MAX) return std::nullopt;
        if (cur.size() + size > H9GPU_FRAME_MAX) flushLocked();
        size_t off = cur.size();
        cur.resize(off + size);
        return std::span<volatile std::byte>(cur.data() + off, size);
    }

    bool Flush() override {
        std::lock_guard<std::mutex> l(mu);
        flushLocked();
        return true;
    }

    void flushLocked() {
        if (cur.empty()) return;
        ready.emplace_back(cur.begin(), cur.end());
        cur.clear();
    }

    std::vector<std::vector<std::byte>> take() {
        std::lock_guard<std::mutex> l(mu);
        flushLocked();
        return std::move(ready);
    }
};

}  // namespace

struct h9gpu_conn {
    h9gpu_conn_config cfg{};
    WGPUInstance instance = nullptr;
    Out out;
    std::unique_ptr<dawn::wire::WireServer> server;
    bool injected = false;

    std::mutex lostMu;
    std::string lost;  // empty: not lost

    // Accounting: what each live buffer, texture, and query set was
    // charged, and the references the server holds on it.
    struct Charged {
        int64_t bytes;
        int refs;
    };
    std::unordered_map<void*, Charged> charged;
    int64_t held = 0;

    std::unordered_set<WGPUDevice> devices;

    void setLost(const std::string& why) {
        std::lock_guard<std::mutex> l(lostMu);
        if (lost.empty()) lost = why.empty() ? "device lost" : why;
    }

    bool charge(int64_t delta) {
        if (cfg.charge != nullptr && cfg.charge(cfg.ctx, delta) < 0) return false;
        held += delta;
        return true;
    }

    void track(void* obj, int64_t bytes) {
        if (obj == nullptr) {
            charge(-bytes);
            return;
        }
        charged[obj] = Charged{bytes, 1};
    }

    void addRef(void* obj) {
        auto it = charged.find(obj);
        if (it != charged.end()) it->second.refs++;
    }

    // A release: gives the charge back on the last reference.
    void release(void* obj) {
        auto it = charged.find(obj);
        if (it == charged.end()) return;
        if (--it->second.refs > 0) return;
        if (it->second.bytes > 0) charge(-it->second.bytes);
        charged.erase(it);
    }

    // A destroy: the memory is freed now, though the handle lives on.
    void destroy(void* obj) {
        auto it = charged.find(obj);
        if (it == charged.end() || it->second.bytes == 0) return;
        charge(-it->second.bytes);
        it->second.bytes = 0;
    }

    void drain() {
        for (auto& f : out.take()) {
            if (cfg.out != nullptr) cfg.out(cfg.ctx, reinterpret_cast<const uint8_t*>(f.data()), f.size());
        }
    }
};

namespace {

struct Scope {
    h9gpu_conn* prev;
    explicit Scope(h9gpu_conn* c) : prev(tlsConn) { tlsConn = c; }
    ~Scope() { tlsConn = prev; }
};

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

    // h9's toggles, and nothing the client chained.
    WGPUDawnTogglesDescriptor toggles = WGPU_DAWN_TOGGLES_DESCRIPTOR_INIT;
    toggles.enabledToggles = kDeviceEnabledToggles;
    toggles.enabledToggleCount = sizeof kDeviceEnabledToggles / sizeof kDeviceEnabledToggles[0];
    toggles.disabledToggles = kDeviceDisabledToggles;
    toggles.disabledToggleCount = sizeof kDeviceDisabledToggles / sizeof kDeviceDisabledToggles[0];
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

void initProcs() {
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
    d.useSpontaneousCallbacks = false;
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
    bool ok = c->server->HandleCommands(
        std::span<const volatile std::byte>(reinterpret_cast<const volatile std::byte*>(frame), len));
    c->drain();
    if (!ok) {
        seterr(err, nerr, "dawn wire: malformed commands");
        c->setLost("protocol error");
        return -1;
    }
    return 0;
}

int h9gpu_conn_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    (void)c;
    (void)argc;
    (void)argv;
    (void)err;
    (void)nerr;
    return H9GPU_EUNKNOWN;
}

int h9gpu_conn_tick(h9gpu_conn* c) {
    Scope s(c);
    bool busy = dawn::native::InstanceProcessEvents(c->instance);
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
        Scope s(c);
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
