// The GPU device's server on the web host (design/gpu-web.md): Dawn's
// wire server, built with Emscripten against emdawnwebgpu, so a guest's
// Dawn Wire commands replay onto the browser's WebGPU (navigator.gpu).
//
// It runs in a machine's host Worker (src/web/gpu.js), not in h9.wasm:
// the kernel's #G hands it frames through the web backend
// (src/gpu/web/backend.c), and it hands return frames back. Each
// connection is a WireServer over an instance of its own, as on native
// hosts (src/gpu/dawn/server.cpp).
//
// Nothing here blocks. The browser's asynchronous calls (MapAsync,
// OnSubmittedWorkDone, pipeline compiles, popErrorScope, the adapter and
// device requests) end in the Worker's event loop, where emdawnwebgpu
// runs their callbacks spontaneously; the server serializes the reply,
// and Out hands it to JavaScript on a microtask. A count of the calls
// still outstanding tells #G whether to keep ticking the connection.
//
// The browser is the sandbox the guest's commands meet: it validates
// WebGPU, offers only WebGPU's features, and caps limits and memory, so
// this server doesn't repeat what server.cpp does for a native Dawn
// (toggles, the feature allowlist). It does keep the guest to RequestDevice,
// with no surfaces, and calls emdawnwebgpu doesn't implement (Dawn's own
// extensions) fail as an error rather than reaching JavaScript.

#include <dawn/dawn_proc_table.h>
#include <dawn/wire/WireServer.h>
#include <webgpu/webgpu.h>

#include <emscripten/emscripten.h>

#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#ifndef H9GPU_REV
#error "H9GPU_REV must be the Dawn revision, 40 hex digits"
#endif

// The largest frame either way, as src/gpu/h9gpu.h's H9GPU_FRAME_MAX.
static constexpr size_t kFrameMax = 16u << 20;

// JavaScript's side (src/web/gpu.js): a connection's return bytes, one
// whole frame at a time, copied out at once.
EM_JS(void, h9w_js_out, (int conn, const void* p, size_t n), {
    Module.h9gpuOut(conn, HEAPU8.slice(p, p + n));
});
// Asks JavaScript to drain the connection on a microtask, after the
// callback that just serialized something returns.
EM_JS(void, h9w_js_kick, (int conn), {
    Module.h9gpuKick(conn);
});
EM_JS(void, h9w_js_log, (const char* s), {
    Module.h9gpuLog(UTF8ToString(s));
});

namespace {

struct Conn;

// Return commands, in frames of whole commands.
struct Out final : dawn::wire::CommandSerializer {
    int id = 0;
    bool kicked = false;
    std::vector<std::byte> cur;

    size_t GetMaximumAllocationSize() const override { return kFrameMax; }

    std::optional<std::span<volatile std::byte>> GetCommandSpace(size_t size) override {
        if (size > kFrameMax) return std::nullopt;
        if (cur.size() + size > kFrameMax) Flush();
        size_t off = cur.size();
        cur.resize(off + size);
        if (!kicked) {
            kicked = true;
            h9w_js_kick(id);
        }
        return std::span<volatile std::byte>(cur.data() + off, size);
    }

    bool Flush() override {
        if (!cur.empty()) h9w_js_out(id, cur.data(), cur.size());
        cur.clear();
        return true;
    }
};

struct Conn {
    int id = 0;
    WGPUInstance instance = nullptr;
    Out out;
    std::unique_ptr<dawn::wire::WireServer> server;
    bool injected = false;
    int pending = 0;  // asynchronous calls not yet called back
    std::string lost;
};

// The connection whose call is running: every call into the server is
// made from one of the exports below, on the Worker's one thread, or
// from a callback, which finds its connection in its trampoline.
Conn* cur = nullptr;

struct Scope {
    Conn* prev;
    explicit Scope(Conn* c) : prev(cur) { cur = c; }
    ~Scope() { cur = prev; }
};

DawnProcTable native{};
DawnProcTable wrapped{};

// ---- calls emdawnwebgpu doesn't have ---------------------------------

const char* const kProcNames[] = {
#define PROC(m, T, fn) #m,
#define MISSING(m, T, fn) #m,
#include "procs.inc"
#undef PROC
#undef MISSING
};

enum ProcIndex {
#define PROC(m, T, fn) kProc_##m,
#define MISSING(m, T, fn) kProc_##m,
#include "procs.inc"
#undef PROC
#undef MISSING
};

void missing(int i) {
    // The wire server frees the members of every out-struct it chained,
    // filled or not: freeing what emdawnwebgpu never filled is nothing.
    std::string name = kProcNames[i];
    if (name.size() > 11 && name.compare(name.size() - 11, 11, "FreeMembers") == 0) return;
    // Dawn's log of a device's messages, which the wire server asks every
    // device for: the browser's console has them.
    if (name == "deviceSetLoggingCallback") return;
    char b[160];
    snprintf(b, sizeof b, "h9gpu: %s isn't available on the web", kProcNames[i]);
    h9w_js_log(b);
    if (cur != nullptr && cur->lost.empty()) cur->lost = std::string(kProcNames[i]) + " isn't available on the web";
}

template <int I, typename F>
struct Missing;
template <int I, typename R, typename... A>
struct Missing<I, R (*)(A...)> {
    static R call(A...) {
        missing(I);
        if constexpr (!std::is_void_v<R>) return R{};
    }
};

// ---- the outstanding count -------------------------------------------

// A callback info with a trampoline in place of the guest's callback: it
// counts the call as outstanding until the browser calls back.
template <typename F>
struct Tramp;
template <typename... A>
struct Tramp<void (*)(A...)> {
    using Fn = void (*)(A...);
    struct Box {
        Conn* conn;
        Fn cb;
        void* u1;
        void* u2;
    };
    static void call(A... a) {
        auto args = std::forward_as_tuple(a...);
        constexpr size_t N = sizeof...(A);
        std::unique_ptr<Box> b(static_cast<Box*>(std::get<N - 2>(args)));
        if (b->conn != nullptr) b->conn->pending--;
        std::get<N - 2>(args) = b->u1;
        std::get<N - 1>(args) = b->u2;
        Scope s(b->conn);
        if (b->cb != nullptr) std::apply(b->cb, args);
    }
    template <typename Info>
    static Info wrap(Info info) {
        auto* b = new Box{cur, info.callback, info.userdata1, info.userdata2};
        if (cur != nullptr) cur->pending++;
        info.callback = &call;
        info.userdata1 = b;
        info.userdata2 = nullptr;
        return info;
    }
};

#define TRACKED(member, InfoT)                                                        \
    template <typename... A>                                                          \
    WGPUFuture w_##member(A... a) {                                                   \
        auto args = std::forward_as_tuple(a...);                                      \
        constexpr size_t N = sizeof...(A);                                            \
        InfoT& info = std::get<N - 1>(args);                                          \
        info = Tramp<decltype(info.callback)>::wrap(info);                            \
        return std::apply(native.member, args);                                       \
    }

TRACKED(instanceRequestAdapter, WGPURequestAdapterCallbackInfo)
TRACKED(adapterRequestDevice, WGPURequestDeviceCallbackInfo)
TRACKED(bufferMapAsync, WGPUBufferMapCallbackInfo)
TRACKED(queueOnSubmittedWorkDone, WGPUQueueWorkDoneCallbackInfo)
TRACKED(deviceCreateComputePipelineAsync, WGPUCreateComputePipelineAsyncCallbackInfo)
TRACKED(deviceCreateRenderPipelineAsync, WGPUCreateRenderPipelineAsyncCallbackInfo)
TRACKED(devicePopErrorScope, WGPUPopErrorScopeCallbackInfo)
TRACKED(shaderModuleGetCompilationInfo, WGPUCompilationInfoCallbackInfo)

template <typename R, typename... A>
auto deduce(R (*)(A...)) -> R (*)(A...);

// ---- the guest's restrictions ------------------------------------------

WGPUDevice wAdapterCreateDevice(WGPUAdapter, const WGPUDeviceDescriptor*) {
    return nullptr;  // only RequestDevice
}

WGPUSurface wInstanceCreateSurface(WGPUInstance, const WGPUSurfaceDescriptor*) {
    return nullptr;  // a guest has no canvas to give
}

// A device's loss (not the guest's own Destroy) loses the connection, as
// on native hosts.
struct LostBox {
    Conn* conn;
    WGPUDeviceLostCallbackInfo orig;
};

void onDeviceLost(WGPUDevice const* device, WGPUDeviceLostReason reason, WGPUStringView message, void* u1,
                  void*) {
    std::unique_ptr<LostBox> b(static_cast<LostBox*>(u1));
    if (b->conn != nullptr && reason != WGPUDeviceLostReason_Destroyed &&
        reason != WGPUDeviceLostReason_CallbackCancelled && b->conn->lost.empty()) {
        std::string m = message.data == nullptr ? std::string()
                        : message.length == WGPU_STRLEN ? std::string(message.data)
                                                        : std::string(message.data, message.length);
        b->conn->lost = m.empty() ? "device lost" : m;
    }
    if (b->orig.callback != nullptr) b->orig.callback(device, reason, message, b->orig.userdata1, b->orig.userdata2);
}

WGPUFuture wRequestDevice(WGPUAdapter adapter, const WGPUDeviceDescriptor* descriptor,
                          WGPURequestDeviceCallbackInfo info) {
    WGPUDeviceDescriptor d = WGPU_DEVICE_DESCRIPTOR_INIT;
    if (descriptor != nullptr) d = *descriptor;
    // Nothing the client chained (Dawn's toggles): the browser takes none.
    d.nextInChain = nullptr;
    auto* lb = new LostBox{cur, d.deviceLostCallbackInfo};
    d.deviceLostCallbackInfo.callback = onDeviceLost;
    d.deviceLostCallbackInfo.userdata1 = lb;
    d.deviceLostCallbackInfo.userdata2 = nullptr;
    if (d.deviceLostCallbackInfo.mode == 0) d.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    return w_adapterRequestDevice(adapter, &d, info);
}

WGPUFuture wRequestAdapter(WGPUInstance instance, const WGPURequestAdapterOptions* options,
                           WGPURequestAdapterCallbackInfo info) {
    WGPURequestAdapterOptions o = WGPU_REQUEST_ADAPTER_OPTIONS_INIT;
    if (options != nullptr) {
        o.powerPreference = options->powerPreference;
        o.forceFallbackAdapter = options->forceFallbackAdapter;
        o.featureLevel = options->featureLevel;
    }
    return w_instanceRequestAdapter(instance, &o, info);
}

// ---- chained structs emdawnwebgpu doesn't fill --------------------------

// The wire server chains Dawn's own out-structs to GetInfo and GetLimits
// (the adapter's power preference, Dawn's texel copy alignment), which
// emdawnwebgpu's JavaScript doesn't know and fails on. These calls see
// only the chained structs it fills; the rest keep what they were
// initialized to, but for the texel copy alignment, which is WebGPU's
// bytesPerRow alignment on the web.
template <typename S>
void keepOnly(S* s, std::initializer_list<WGPUSType> keep, std::vector<WGPUChainedStruct*>& dropped) {
    WGPUChainedStruct** link = reinterpret_cast<WGPUChainedStruct**>(&s->nextInChain);
    while (*link != nullptr) {
        WGPUChainedStruct* c = *link;
        bool k = false;
        for (WGPUSType t : keep) k = k || c->sType == t;
        if (k) {
            link = &c->next;
        } else {
            dropped.push_back(c);
            *link = c->next;
        }
    }
}

// Puts the dropped structs back at the chain's end, in order, so the
// caller's chain is as it gave it.
template <typename S>
void relink(S* s, std::vector<WGPUChainedStruct*>& dropped) {
    WGPUChainedStruct** link = reinterpret_cast<WGPUChainedStruct**>(&s->nextInChain);
    while (*link != nullptr) link = &(*link)->next;
    for (WGPUChainedStruct* c : dropped) {
        c->next = nullptr;
        *link = c;
        link = &c->next;
        if (c->sType == WGPUSType_DawnTexelCopyBufferRowAlignmentLimits) {
            reinterpret_cast<WGPUDawnTexelCopyBufferRowAlignmentLimits*>(c)->minTexelCopyBufferRowAlignment = 256;
        }
    }
}

WGPUStatus wAdapterGetInfo(WGPUAdapter a, WGPUAdapterInfo* info) {
    std::vector<WGPUChainedStruct*> d;
    keepOnly(info, {WGPUSType_AdapterPropertiesSubgroupMatrixConfigs}, d);
    WGPUStatus st = native.adapterGetInfo(a, info);
    relink(info, d);
    return st;
}

WGPUStatus wDeviceGetAdapterInfo(WGPUDevice dev, WGPUAdapterInfo* info) {
    std::vector<WGPUChainedStruct*> d;
    keepOnly(info, {WGPUSType_AdapterPropertiesSubgroupMatrixConfigs}, d);
    WGPUStatus st = native.deviceGetAdapterInfo(dev, info);
    relink(info, d);
    return st;
}

WGPUStatus wAdapterGetLimits(WGPUAdapter a, WGPULimits* limits) {
    std::vector<WGPUChainedStruct*> d;
    keepOnly(limits, {WGPUSType_CompatibilityModeLimits}, d);
    WGPUStatus st = native.adapterGetLimits(a, limits);
    relink(limits, d);
    return st;
}

WGPUStatus wDeviceGetLimits(WGPUDevice dev, WGPULimits* limits) {
    std::vector<WGPUChainedStruct*> d;
    keepOnly(limits, {WGPUSType_CompatibilityModeLimits}, d);
    WGPUStatus st = native.deviceGetLimits(dev, limits);
    relink(limits, d);
    return st;
}

void initProcs() {
#define PROC(m, T, fn) native.m = reinterpret_cast<T>(&fn);
#define MISSING(m, T, fn) native.m = &Missing<kProc_##m, T>::call;
#include "procs.inc"
#undef PROC
#undef MISSING
    wrapped = native;
    wrapped.instanceRequestAdapter = wRequestAdapter;
    wrapped.adapterRequestDevice = wRequestDevice;
    wrapped.adapterCreateDevice = wAdapterCreateDevice;
    wrapped.instanceCreateSurface = wInstanceCreateSurface;
    wrapped.adapterGetInfo = wAdapterGetInfo;
    wrapped.deviceGetAdapterInfo = wDeviceGetAdapterInfo;
    wrapped.adapterGetLimits = wAdapterGetLimits;
    wrapped.deviceGetLimits = wDeviceGetLimits;
    wrapped.bufferMapAsync = w_bufferMapAsync<WGPUBuffer, WGPUMapMode, size_t, size_t, WGPUBufferMapCallbackInfo>;
    wrapped.queueOnSubmittedWorkDone = w_queueOnSubmittedWorkDone<WGPUQueue, WGPUQueueWorkDoneCallbackInfo>;
    wrapped.deviceCreateComputePipelineAsync =
        w_deviceCreateComputePipelineAsync<WGPUDevice, const WGPUComputePipelineDescriptor*,
                                           WGPUCreateComputePipelineAsyncCallbackInfo>;
    wrapped.deviceCreateRenderPipelineAsync =
        w_deviceCreateRenderPipelineAsync<WGPUDevice, const WGPURenderPipelineDescriptor*,
                                          WGPUCreateRenderPipelineAsyncCallbackInfo>;
    wrapped.devicePopErrorScope = w_devicePopErrorScope<WGPUDevice, WGPUPopErrorScopeCallbackInfo>;
    wrapped.shaderModuleGetCompilationInfo =
        w_shaderModuleGetCompilationInfo<WGPUShaderModule, WGPUCompilationInfoCallbackInfo>;
}

int nextId = 1;

}  // namespace

// Declarations of what procs.inc names, from emdawnwebgpu (its C++ or
// its JavaScript library). Dawn's webgpu.h declares them all already.

extern "C" {

EMSCRIPTEN_KEEPALIVE const char* h9w_revision(void) { return H9GPU_REV; }

// A connection, with its JavaScript id.
EMSCRIPTEN_KEEPALIVE Conn* h9w_new(int id) {
    static bool inited = false;
    if (!inited) {
        initProcs();
        inited = true;
    }
    auto c = std::make_unique<Conn>();
    c->id = id;
    c->out.id = id;
    WGPUInstanceDescriptor d = WGPU_INSTANCE_DESCRIPTOR_INIT;
    c->instance = native.createInstance(&d);
    if (c->instance == nullptr) return nullptr;
    dawn::wire::WireServerDescriptor sd;
    sd.procs = &wrapped;
    sd.serializer = &c->out;
    // The browser calls back from its event loop; nothing else would
    // process events.
    sd.useSpontaneousCallbacks = true;
    c->server = std::make_unique<dawn::wire::WireServer>(sd);
    return c.release();
}

EMSCRIPTEN_KEEPALIVE int h9w_inject(Conn* c, uint32_t id, uint32_t gen) {
    Scope s(c);
    if (c->injected) return -1;
    if (!c->server->InjectInstance(c->instance, dawn::wire::Handle{id, gen})) return -2;
    c->injected = true;
    return 0;
}

// One whole client frame: 0, or <0 for malformed commands.
EMSCRIPTEN_KEEPALIVE int h9w_handle(Conn* c, const uint8_t* p, size_t n) {
    Scope s(c);
    if (!c->injected) return -1;
    bool ok = c->server->HandleCommands(
        std::span<const volatile std::byte>(reinterpret_cast<const volatile std::byte*>(p), n));
    if (!ok && c->lost.empty()) c->lost = "protocol error";
    return ok ? 0 : -2;
}

// Hands JavaScript what's been serialized, as whole frames.
EMSCRIPTEN_KEEPALIVE void h9w_drain(Conn* c) {
    Scope s(c);
    native.instanceProcessEvents(c->instance);
    c->out.kicked = false;
    c->out.Flush();
}

EMSCRIPTEN_KEEPALIVE int h9w_pending(Conn* c) { return c->pending; }

EMSCRIPTEN_KEEPALIVE const char* h9w_lost(Conn* c) { return c->lost.empty() ? nullptr : c->lost.c_str(); }

EMSCRIPTEN_KEEPALIVE void h9w_free(Conn* c) {
    if (c == nullptr) return;
    {
        Scope s(c);
        c->server.reset();
        native.instanceRelease(c->instance);
    }
    delete c;
}

}  // extern "C"
