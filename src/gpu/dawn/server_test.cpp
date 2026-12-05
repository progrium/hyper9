// Host tests for the Dawn backend (src/gpu/dawn/server.cpp), with
// Dawn's own wire client in the same process standing in for the
// guest library: the client's frames go to h9gpu_conn_handle, and the
// backend's return frames to the client's HandleCommands, as #G and
// libwebgpu_h9 pass them. No guest and no #G are involved.
//
// Runs on any adapter Dawn finds; H9_GPU_BACKEND=null or vulkan picks
// one (lavapipe with VK_ICD_FILENAMES).

#include "../h9gpu.h"

#include <dawn/dawn_proc_table.h>
#include <dawn/wire/WireClient.h>
#include <webgpu/webgpu.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <string>
#include <vector>

namespace {

const DawnProcTable& P = dawn::wire::client::GetProcs();

int failures = 0;
#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "  %s:%d: CHECK(%s) failed\n", __FILE__, __LINE__, #cond); \
            failures++;                                                      \
            return;                                                          \
        }                                                                    \
    } while (0)

WGPUStringView S(const char* s) { return WGPUStringView{s, WGPU_STRLEN}; }
std::string str(WGPUStringView s) {
    if (s.data == nullptr) return {};
    return s.length == WGPU_STRLEN ? std::string(s.data) : std::string(s.data, s.length);
}

// The guest's side of one connection.
struct ClientSer final : dawn::wire::CommandSerializer {
    std::vector<std::byte> cur;
    std::deque<std::vector<std::byte>>* q;
    size_t GetMaximumAllocationSize() const override { return H9GPU_FRAME_MAX; }
    std::optional<std::span<volatile std::byte>> GetCommandSpace(size_t size) override {
        if (cur.size() + size > H9GPU_FRAME_MAX) Flush();
        size_t off = cur.size();
        cur.resize(off + size);
        return std::span<volatile std::byte>(cur.data() + off, size);
    }
    bool Flush() override {
        if (!cur.empty()) q->push_back(std::move(cur));
        cur = {};
        return true;
    }
};

struct Machine {
    int64_t cap = int64_t(1) << 40;
    int64_t used = 0;
};

struct Conn {
    Machine* m;
    std::deque<std::vector<std::byte>> toServer, toClient;
    ClientSer ser;
    std::unique_ptr<dawn::wire::WireClient> client;
    h9gpu_conn* conn = nullptr;
    WGPUInstance instance = nullptr;
    WGPUAdapter adapter = nullptr;
    WGPUDevice device = nullptr;
    WGPUQueue queue = nullptr;
    std::vector<std::string> errors;  // uncaptured errors
    std::string lostMessage;
    WGPUDeviceLostReason lostReason = WGPUDeviceLostReason(0);
    int lastHandle = 0;

    explicit Conn(Machine* mm, bool full = false) : m(mm) {
        ser.q = &toServer;
        dawn::wire::WireClientDescriptor cd;
        cd.serializer = &ser;
        client = std::make_unique<dawn::wire::WireClient>(cd);
        h9gpu_conn_config cfg{};
        cfg.adapter_full = full;
        cfg.ctx = this;
        cfg.out = [](void* ctx, const uint8_t* f, size_t n) {
            auto* c = static_cast<Conn*>(ctx);
            c->toClient.emplace_back(reinterpret_cast<const std::byte*>(f),
                                     reinterpret_cast<const std::byte*>(f) + n);
        };
        cfg.charge = [](void* ctx, int64_t d) -> int {
            Machine* m = static_cast<Conn*>(ctx)->m;
            if (d > 0 && m->used + d > m->cap) return -1;
            m->used += d;
            return 0;
        };
        char err[256];
        conn = h9gpu_conn_new(&cfg, err, sizeof err);
        if (conn == nullptr) {
            fprintf(stderr, "conn_new: %s\n", err);
            exit(1);
        }
        auto r = client->ReserveInstance();
        instance = r.instance;
        if (h9gpu_conn_inject(conn, r.handle.id, r.handle.generation, err, sizeof err) != 0) {
            fprintf(stderr, "inject: %s\n", err);
            exit(1);
        }
    }

    ~Conn() {
        if (queue) P.queueRelease(queue);
        if (device) P.deviceRelease(device);
        if (adapter) P.adapterRelease(adapter);
        if (instance) P.instanceRelease(instance);
        ser.Flush();
        pumpOnce();
        client->Disconnect();
        h9gpu_conn_free(conn);
    }

    // Moves every waiting frame each way once; true if anything moved.
    bool pumpOnce() {
        bool moved = false;
        ser.Flush();
        while (!toServer.empty()) {
            auto f = std::move(toServer.front());
            toServer.pop_front();
            char err[256];
            lastHandle = h9gpu_conn_handle(conn, reinterpret_cast<const uint8_t*>(f.data()), f.size(), err,
                                           sizeof err);
            moved = true;
        }
        h9gpu_conn_tick(conn);
        while (!toClient.empty()) {
            auto f = std::move(toClient.front());
            toClient.pop_front();
            client->HandleCommands(std::span<const volatile std::byte>(f.data(), f.size()));
            moved = true;
        }
        ser.Flush();
        return moved || !toServer.empty();
    }

    void pumpUntil(const std::function<bool()>& done, int limit = 200000) {
        for (int i = 0; i < limit && !done(); i++) pumpOnce();
    }

    bool requestAdapter() {
        struct R {
            bool done = false;
            WGPUAdapter a = nullptr;
        } r;
        WGPURequestAdapterCallbackInfo cb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
        cb.mode = WGPUCallbackMode_AllowSpontaneous;
        cb.callback = [](WGPURequestAdapterStatus s, WGPUAdapter a, WGPUStringView m, void* u, void*) {
            auto* r = static_cast<R*>(u);
            r->done = true;
            if (s == WGPURequestAdapterStatus_Success) r->a = a;
            else fprintf(stderr, "  requestAdapter: %s\n", str(m).c_str());
        };
        cb.userdata1 = &r;
        P.instanceRequestAdapter(instance, nullptr, cb);
        pumpUntil([&] { return r.done; });
        adapter = r.a;
        return adapter != nullptr;
    }

    // Returns the device, or null with the message in *why.
    WGPUDevice requestDevice(const WGPUFeatureName* feats = nullptr, size_t nfeat = 0, std::string* why = nullptr) {
        struct R {
            bool done = false;
            WGPUDevice d = nullptr;
            std::string msg;
        } r;
        WGPUDeviceDescriptor dd = WGPU_DEVICE_DESCRIPTOR_INIT;
        dd.requiredFeatures = feats;
        dd.requiredFeatureCount = nfeat;
        dd.uncapturedErrorCallbackInfo.callback = [](WGPUDevice const*, WGPUErrorType, WGPUStringView m, void* u,
                                                     void*) { static_cast<Conn*>(u)->errors.push_back(str(m)); };
        dd.uncapturedErrorCallbackInfo.userdata1 = this;
        dd.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous;
        dd.deviceLostCallbackInfo.callback = [](WGPUDevice const*, WGPUDeviceLostReason why, WGPUStringView m,
                                                void* u, void*) {
            auto* c = static_cast<Conn*>(u);
            c->lostReason = why;
            c->lostMessage = str(m);
        };
        dd.deviceLostCallbackInfo.userdata1 = this;
        WGPURequestDeviceCallbackInfo cb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
        cb.mode = WGPUCallbackMode_AllowSpontaneous;
        cb.callback = [](WGPURequestDeviceStatus s, WGPUDevice d, WGPUStringView m, void* u, void*) {
            auto* r = static_cast<R*>(u);
            r->done = true;
            if (s == WGPURequestDeviceStatus_Success) r->d = d;
            r->msg = str(m);
        };
        cb.userdata1 = &r;
        P.adapterRequestDevice(adapter, &dd, cb);
        pumpUntil([&] { return r.done; });
        if (why) *why = r.msg;
        return r.d;
    }

    bool open() {
        if (!requestAdapter()) return false;
        device = requestDevice();
        if (device == nullptr) return false;
        queue = P.deviceGetQueue(device);
        return true;
    }

    void pushScope(WGPUErrorFilter f) { P.devicePushErrorScope(device, f); }
    // The error scope's type and message.
    std::pair<WGPUErrorType, std::string> popScope() {
        struct R {
            bool done = false;
            WGPUErrorType t = WGPUErrorType_NoError;
            std::string m;
        } r;
        WGPUPopErrorScopeCallbackInfo cb = WGPU_POP_ERROR_SCOPE_CALLBACK_INFO_INIT;
        cb.mode = WGPUCallbackMode_AllowSpontaneous;
        cb.callback = [](WGPUPopErrorScopeStatus, WGPUErrorType t, WGPUStringView m, void* u, void*) {
            auto* r = static_cast<R*>(u);
            r->done = true;
            r->t = t;
            r->m = str(m);
        };
        cb.userdata1 = &r;
        P.devicePopErrorScope(device, cb);
        pumpUntil([&] { return r.done; });
        return {r.t, r.m};
    }

    // Maps a MapRead buffer and copies n bytes out.
    bool readBuffer(WGPUBuffer b, void* dst, size_t n) {
        struct R {
            bool done = false;
            bool ok = false;
        } r;
        WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
        cb.mode = WGPUCallbackMode_AllowSpontaneous;
        cb.callback = [](WGPUMapAsyncStatus s, WGPUStringView m, void* u, void*) {
            auto* r = static_cast<R*>(u);
            r->done = true;
            r->ok = s == WGPUMapAsyncStatus_Success;
            if (!r->ok) fprintf(stderr, "  mapAsync: %s\n", str(m).c_str());
        };
        cb.userdata1 = &r;
        P.bufferMapAsync(b, WGPUMapMode_Read, 0, n, cb);
        pumpUntil([&] { return r.done; });
        if (!r.ok) return false;
        const void* p = P.bufferGetConstMappedRange(b, 0, n);
        if (p == nullptr) return false;
        memcpy(dst, p, n);
        P.bufferUnmap(b);
        return true;
    }
};

Machine* gm;

// The presenter's side of scanout (gpu-screen), standing in for
// src/gpu/present.h: a headless screen of 32x8 that keeps the last frame.
struct Screen {
    void* owner = nullptr;
    int w = 32, h = 8;
    std::vector<uint8_t> px;  // BGRA, w*4 a row
    int frames = 0;
    int lastRects = -1;
} screen;

}  // namespace

extern "C" int h9_present_claim(void* owner, void (*resized)(void*, int, int, int), char* err, int nerr) {
    if (screen.owner != nullptr) {
        snprintf(err, size_t(nerr), "screen in use");
        return -1;
    }
    screen.owner = owner;
    resized(owner, screen.w, screen.h, 1);
    return 0;
}
extern "C" void h9_present_release(void* owner) {
    if (screen.owner == owner) screen.owner = nullptr;
}
extern "C" void* h9_present_native(void) { return nullptr; }
extern "C" void h9_present_frame(void* owner, unsigned char* bgra, int w, int h, long stride, const int*, int nrects) {
    if (owner != screen.owner) return;
    screen.px.resize(size_t(w) * h * 4);
    for (int y = 0; y < h; y++) memcpy(screen.px.data() + size_t(y) * w * 4, bgra + y * stride, size_t(w) * 4);
    screen.frames++;
    screen.lastRects = nrects;
}

namespace {

int ctl(Conn& c, std::vector<std::string> words, std::string* why = nullptr) {
    c.pumpOnce();
    std::vector<const char*> argv;
    for (auto& w : words) argv.push_back(w.c_str());
    char err[256] = "";
    int rc = h9gpu_conn_ctl(c.conn, int(argv.size()), argv.data(), err, sizeof err);
    if (why) *why = err;
    c.pumpOnce();
    return rc;
}

// gpu-screen's scanout: claim the screen, make a ring, render a color
// into a slot through the wire, present it, and the presenter gets it.
void testScanout() {
    Machine m;
    Conn c(&m), other(&m);
    std::vector<std::string> events;
    // Events go nowhere in Conn; claim and present must work regardless.
    char err[256];
    std::string why;
    CHECK(c.open());
    CHECK(ctl(c, {"ring", "2", "bgra8unorm", "1", "0"}, &why) < 0);  // not claimed
    CHECK(h9gpu_conn_scanout(c.conn, 1, err, sizeof err) == 0);
    CHECK(h9gpu_conn_scanout(other.conn, 1, err, sizeof err) < 0 && strcmp(err, "screen in use") == 0);

    WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
    td.size = {uint32_t(screen.w), uint32_t(screen.h), 1};
    td.format = WGPUTextureFormat_BGRA8Unorm;
    td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_TextureBinding |
               WGPUTextureUsage_CopyDst;
    auto r0 = c.client->ReserveTexture(c.device, &td);
    auto r1 = c.client->ReserveTexture(c.device, &td);
    auto dev = std::to_string(r0.deviceHandle.id), gen = std::to_string(r0.deviceHandle.generation);
    CHECK(ctl(c, {"ring", "2", "bgra8unorm", dev, gen}, &why) == 0);
    CHECK(m.used == int64_t(2) * screen.w * screen.h * 4);
    CHECK(ctl(c, {"present", "0"}, &why) < 0);  // no slot yet
    CHECK(ctl(c, {"slot", "0", std::to_string(r0.handle.id), std::to_string(r0.handle.generation)}, &why) == 0);
    CHECK(ctl(c, {"slot", "1", std::to_string(r1.handle.id), std::to_string(r1.handle.generation)}, &why) == 0);

    // Each slot cleared to its own color, and presented without waiting:
    // the present follows the rendering written before it.
    const double colors[2][3] = {{1, 0, 0}, {0, 0, 1}};
    for (int round = 0; round < 4; round++) {
        int i = round % 2;
        WGPUTextureView view = P.textureCreateView(i == 0 ? r0.texture : r1.texture, nullptr);
        WGPUCommandEncoder enc = P.deviceCreateCommandEncoder(c.device, nullptr);
        WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
        ca.view = view;
        ca.loadOp = WGPULoadOp_Clear;
        ca.storeOp = WGPUStoreOp_Store;
        ca.clearValue = {colors[i][0], colors[i][1], colors[i][2], 1.0};
        WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        WGPURenderPassEncoder pass = P.commandEncoderBeginRenderPass(enc, &rp);
        P.renderPassEncoderEnd(pass);
        P.renderPassEncoderRelease(pass);
        WGPUCommandBuffer cmd = P.commandEncoderFinish(enc, nullptr);
        P.queueSubmit(c.queue, 1, &cmd);
        P.commandBufferRelease(cmd);
        P.commandEncoderRelease(enc);
        P.textureViewRelease(view);
        int before = screen.frames;
        CHECK(ctl(c, {"present", std::to_string(i), "0", "0", "4", "4"}, &why) == 0);
        CHECK(screen.frames == before + 1 && screen.lastRects == 1);
        // BGRA: red is byte 2, blue byte 0.
        uint8_t b = screen.px[0], rr = screen.px[2];
        CHECK(i == 0 ? (rr == 255 && b == 0) : (rr == 0 && b == 255));
        CHECK(memcmp(screen.px.data(), screen.px.data() + screen.px.size() - 4, 4) == 0);
    }
    CHECK(c.errors.empty());

    // Letting go gives the screen to the other connection.
    CHECK(h9gpu_conn_scanout(c.conn, 0, err, sizeof err) == 0);
    CHECK(screen.owner == nullptr);
    CHECK(h9gpu_conn_scanout(other.conn, 1, err, sizeof err) == 0);
    CHECK(h9gpu_conn_scanout(other.conn, 0, err, sizeof err) == 0);
    P.textureRelease(r0.texture);
    P.textureRelease(r1.texture);
    c.pumpOnce();
}

void testRevision() {
    const char* r = h9gpu_revision();
    CHECK(strlen(r) == 40);
    for (const char* p = r; *p; p++) CHECK((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f'));
    printf("  revision %s backend %s\n", r, h9gpu_backend());
}

// The proposal's first done criterion, minus the guest: clear a
// texture, copy it to a buffer, map it, and read the color back.
void testClearAndReadBack() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    const uint32_t W = 64, H = 4;
    WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
    td.size = {W, H, 1};
    td.format = WGPUTextureFormat_RGBA8Unorm;
    td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc;
    WGPUTexture tex = P.deviceCreateTexture(c.device, &td);
    c.pumpOnce();
    CHECK(m.used == int64_t(W) * H * 4);
    WGPUTextureView view = P.textureCreateView(tex, nullptr);

    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = W * H * 4;
    bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
    WGPUBuffer buf = P.deviceCreateBuffer(c.device, &bd);

    WGPUCommandEncoder enc = P.deviceCreateCommandEncoder(c.device, nullptr);
    WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
    ca.view = view;
    ca.loadOp = WGPULoadOp_Clear;
    ca.storeOp = WGPUStoreOp_Store;
    ca.clearValue = {1.0, 0.5, 0.0, 1.0};
    WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
    rp.colorAttachmentCount = 1;
    rp.colorAttachments = &ca;
    WGPURenderPassEncoder pass = P.commandEncoderBeginRenderPass(enc, &rp);
    P.renderPassEncoderEnd(pass);
    P.renderPassEncoderRelease(pass);
    WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
    src.texture = tex;
    WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
    dst.buffer = buf;
    dst.layout.bytesPerRow = W * 4;
    dst.layout.rowsPerImage = H;
    WGPUExtent3D ext = {W, H, 1};
    P.commandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
    WGPUCommandBuffer cmd = P.commandEncoderFinish(enc, nullptr);
    P.queueSubmit(c.queue, 1, &cmd);
    P.commandBufferRelease(cmd);
    P.commandEncoderRelease(enc);

    std::vector<uint8_t> px(W * H * 4);
    CHECK(c.readBuffer(buf, px.data(), px.size()));
    CHECK(px[0] == 255 && (px[1] == 127 || px[1] == 128) && px[2] == 0 && px[3] == 255);
    CHECK(memcmp(px.data(), px.data() + px.size() - 4, 4) == 0);
    CHECK(c.errors.empty());

    P.textureViewRelease(view);
    P.textureRelease(tex);
    P.bufferRelease(buf);
    c.pumpOnce();
    CHECK(m.used == 0);
}

void testCompute() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    const char* wgsl = R"(
        @group(0) @binding(0) var<storage, read_write> data: array<u32>;
        @compute @workgroup_size(64) fn main(@builtin(global_invocation_id) id: vec3u) {
            data[id.x] = data[id.x] * 2u + 1u;
        })";
    WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
    src.code = S(wgsl);
    WGPUShaderModuleDescriptor smd = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
    smd.nextInChain = &src.chain;
    WGPUShaderModule sm = P.deviceCreateShaderModule(c.device, &smd);
    WGPUComputePipelineDescriptor cpd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
    cpd.compute.module = sm;
    cpd.compute.entryPoint = S("main");
    WGPUComputePipeline pipe = P.deviceCreateComputePipeline(c.device, &cpd);

    const uint32_t N = 256;
    std::vector<uint32_t> in(N);
    for (uint32_t i = 0; i < N; i++) in[i] = i;
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = N * 4;
    bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
    WGPUBuffer data = P.deviceCreateBuffer(c.device, &bd);
    P.queueWriteBuffer(c.queue, data, 0, in.data(), N * 4);
    bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
    WGPUBuffer rb = P.deviceCreateBuffer(c.device, &bd);

    WGPUBindGroupEntry e = WGPU_BIND_GROUP_ENTRY_INIT;
    e.binding = 0;
    e.buffer = data;
    e.size = N * 4;
    WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
    bgd.layout = P.computePipelineGetBindGroupLayout(pipe, 0);
    bgd.entryCount = 1;
    bgd.entries = &e;
    WGPUBindGroup bg = P.deviceCreateBindGroup(c.device, &bgd);

    WGPUCommandEncoder enc = P.deviceCreateCommandEncoder(c.device, nullptr);
    WGPUComputePassEncoder cp = P.commandEncoderBeginComputePass(enc, nullptr);
    P.computePassEncoderSetPipeline(cp, pipe);
    P.computePassEncoderSetBindGroup(cp, 0, bg, 0, nullptr);
    P.computePassEncoderDispatchWorkgroups(cp, N / 64, 1, 1);
    P.computePassEncoderEnd(cp);
    P.commandEncoderCopyBufferToBuffer(enc, data, 0, rb, 0, N * 4);
    WGPUCommandBuffer cmd = P.commandEncoderFinish(enc, nullptr);
    P.queueSubmit(c.queue, 1, &cmd);

    std::vector<uint32_t> out(N);
    CHECK(c.readBuffer(rb, out.data(), N * 4));
    for (uint32_t i = 0; i < N; i++) CHECK(out[i] == i * 2 + 1);
    CHECK(c.errors.empty());
    P.commandBufferRelease(cmd);
    P.computePassEncoderRelease(cp);
    P.commandEncoderRelease(enc);
    P.bindGroupRelease(bg);
    P.bindGroupLayoutRelease(bgd.layout);
    P.computePipelineRelease(pipe);
    P.shaderModuleRelease(sm);
    P.bufferRelease(data);
    P.bufferRelease(rb);
}

// A writeBuffer bigger than one frame: the client's chunking keeps
// every frame under H9GPU_FRAME_MAX, and the data arrives whole.
void testBigWrite() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    const size_t N = 24u << 20;
    std::vector<uint8_t> in(N);
    for (size_t i = 0; i < N; i++) in[i] = uint8_t(i * 2654435761u >> 24);
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = N;
    bd.usage = WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
    WGPUBuffer b = P.deviceCreateBuffer(c.device, &bd);
    bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
    WGPUBuffer rb = P.deviceCreateBuffer(c.device, &bd);
    P.queueWriteBuffer(c.queue, b, 0, in.data(), N);
    size_t biggest = 0;
    c.ser.Flush();
    for (auto& f : c.toServer) biggest = std::max(biggest, f.size());
    CHECK(biggest <= H9GPU_FRAME_MAX);
    WGPUCommandEncoder enc = P.deviceCreateCommandEncoder(c.device, nullptr);
    P.commandEncoderCopyBufferToBuffer(enc, b, 0, rb, 0, N);
    WGPUCommandBuffer cmd = P.commandEncoderFinish(enc, nullptr);
    P.queueSubmit(c.queue, 1, &cmd);
    std::vector<uint8_t> out(N);
    CHECK(c.readBuffer(rb, out.data(), N));
    CHECK(out == in);
    CHECK(c.errors.empty());
    P.commandBufferRelease(cmd);
    P.commandEncoderRelease(enc);
    P.bufferRelease(b);
    P.bufferRelease(rb);
}

void testSpirvRefused() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    static const uint32_t words[] = {0x07230203, 0x00010000, 0, 1, 0};
    WGPUShaderSourceSPIRV src = WGPU_SHADER_SOURCE_SPIRV_INIT;
    src.codeSize = 5;
    src.code = words;
    WGPUShaderModuleDescriptor smd = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
    smd.nextInChain = &src.chain;
    c.pushScope(WGPUErrorFilter_Validation);
    WGPUShaderModule sm = P.deviceCreateShaderModule(c.device, &smd);
    auto [t, msg] = c.popScope();
    printf("  spirv: %s\n", msg.substr(0, 120).c_str());
    CHECK(t == WGPUErrorType_Validation);
    P.shaderModuleRelease(sm);
}

void testFeatures() {
    Machine m;
    Conn c(&m);
    CHECK(c.requestAdapter());
    WGPUSupportedFeatures f = WGPU_SUPPORTED_FEATURES_INIT;
    P.adapterGetFeatures(c.adapter, &f);
    for (size_t i = 0; i < f.featureCount; i++) CHECK(uint32_t(f.features[i]) < 0x10000);
    P.supportedFeaturesFreeMembers(f);
    // A Dawn-only feature the native adapter has, asked for anyway.
    WGPUFeatureName internal = WGPUFeatureName_DawnInternalUsages;
    std::string why;
    WGPUDevice d = c.requestDevice(&internal, 1, &why);
    printf("  internal usages: %s\n", why.substr(0, 120).c_str());
    CHECK(d == nullptr);
    c.device = c.requestDevice();
    CHECK(c.device != nullptr);
}

void testAdapterInfo() {
    Machine m;
    {
        Conn c(&m);
        CHECK(c.open());
        WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
        P.adapterGetInfo(c.adapter, &info);
        CHECK(str(info.device).empty());
        CHECK(str(info.description).empty());
        P.adapterInfoFreeMembers(info);
        char line[256];
        h9gpu_conn_adapter(c.conn, line, sizeof line);
        printf("  generic: %s\n", line);
        CHECK(strchr(line, ' ') == strrchr(line, ' '));  // "BACKEND VENDOR"
    }
    {
        Conn c(&m, true);
        CHECK(c.open());
        WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
        P.adapterGetInfo(c.adapter, &info);
        CHECK(!str(info.device).empty() || !str(info.description).empty());
        P.adapterInfoFreeMembers(info);
        char line[256];
        h9gpu_conn_adapter(c.conn, line, sizeof line);
        printf("  full: %s\n", line);
    }
}

void testMemoryCap() {
    Machine m;
    m.cap = 1 << 20;
    Conn c(&m);
    CHECK(c.open());
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.usage = WGPUBufferUsage_CopyDst;
    bd.size = 2 << 20;
    c.pushScope(WGPUErrorFilter_OutOfMemory);
    WGPUBuffer big = P.deviceCreateBuffer(c.device, &bd);
    auto [t, msg] = c.popScope();
    CHECK(t == WGPUErrorType_OutOfMemory);
    CHECK(m.used == 0);
    // mappedAtCreation over the cap: the client gets null from
    // GetMappedRange, not a crash on either side.
    bd.mappedAtCreation = true;
    c.pushScope(WGPUErrorFilter_OutOfMemory);
    WGPUBuffer big2 = P.deviceCreateBuffer(c.device, &bd);
    auto r2 = c.popScope();
    CHECK(m.used == 0);
    (void)r2;
    bd.mappedAtCreation = false;
    // The connection keeps working, under the cap.
    bd.size = 512 << 10;
    c.pushScope(WGPUErrorFilter_OutOfMemory);
    WGPUBuffer ok = P.deviceCreateBuffer(c.device, &bd);
    auto [t2, m2] = c.popScope();
    CHECK(t2 == WGPUErrorType_NoError);
    CHECK(m.used == 512 << 10);
    // A destroy gives it back at once, and the release doesn't again.
    P.bufferDestroy(ok);
    c.pumpOnce();
    CHECK(m.used == 0);
    P.bufferRelease(ok);
    if (big) P.bufferRelease(big);
    if (big2) P.bufferRelease(big2);
    c.pumpOnce();
    CHECK(m.used == 0);
    // A texture over the cap.
    WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
    td.size = {1024, 1024, 1};
    td.format = WGPUTextureFormat_RGBA8Unorm;
    td.usage = WGPUTextureUsage_CopyDst;
    c.pushScope(WGPUErrorFilter_OutOfMemory);
    WGPUTexture tex = P.deviceCreateTexture(c.device, &td);
    auto [t3, m3] = c.popScope();
    CHECK(t3 == WGPUErrorType_OutOfMemory);
    CHECK(m.used == 0);
    P.textureRelease(tex);
}

// Freeing a connection gives back everything it still held.
void testFreeReturnsMemory() {
    Machine m;
    {
        Conn c(&m);
        CHECK(c.open());
        WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
        bd.usage = WGPUBufferUsage_CopyDst;
        bd.size = 4096;
        P.deviceCreateBuffer(c.device, &bd);  // leaked by the guest
        c.pumpOnce();
        CHECK(m.used == 4096);
    }
    CHECK(m.used == 0);
}

// One connection's device.Destroy() leaves another's running.
void testTwoConnections() {
    Machine m;
    Conn a(&m), b(&m);
    CHECK(a.open());
    CHECK(b.open());
    P.deviceDestroy(a.device);
    a.pumpUntil([&] { return a.lostReason != 0; }, 1000);
    CHECK(a.lostReason == WGPUDeviceLostReason_Destroyed);
    CHECK(h9gpu_conn_lost(a.conn) == nullptr);  // the guest's own doing
    CHECK(h9gpu_conn_lost(b.conn) == nullptr);
    const uint32_t v = 0xdeadbeef;
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = 4;
    bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_CopySrc;
    WGPUBuffer src = P.deviceCreateBuffer(b.device, &bd);
    bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
    WGPUBuffer rb = P.deviceCreateBuffer(b.device, &bd);
    P.queueWriteBuffer(b.queue, src, 0, &v, 4);
    WGPUCommandEncoder enc = P.deviceCreateCommandEncoder(b.device, nullptr);
    P.commandEncoderCopyBufferToBuffer(enc, src, 0, rb, 0, 4);
    WGPUCommandBuffer cmd = P.commandEncoderFinish(enc, nullptr);
    P.queueSubmit(b.queue, 1, &cmd);
    uint32_t got = 0;
    CHECK(b.readBuffer(rb, &got, 4));
    CHECK(got == v);
    CHECK(b.errors.empty());
    P.commandBufferRelease(cmd);
    P.commandEncoderRelease(enc);
    P.bufferRelease(src);
    P.bufferRelease(rb);
}

// A lost device (here forced, as a driver reset would) ends the
// connection as lost, with Dawn's reason, and the client hears of it.
void testDeviceLoss() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    P.deviceForceLoss(c.device, WGPUDeviceLostReason_Unknown, S("simulated GPU reset"));
    c.pumpUntil([&] { return c.lostReason != 0; }, 1000);
    CHECK(c.lostReason == WGPUDeviceLostReason_Unknown);
    const char* why = h9gpu_conn_lost(c.conn);
    CHECK(why != nullptr);
    printf("  lost: %s\n", why);
}

// Bytes that aren't Dawn Wire are a protocol error, not a crash.
void testGarbage() {
    Machine m;
    Conn c(&m);
    CHECK(c.open());
    std::vector<uint8_t> junk(64);
    for (size_t i = 0; i < junk.size(); i++) junk[i] = uint8_t(i * 37 + 11);
    char err[256];
    int rc = h9gpu_conn_handle(c.conn, junk.data(), junk.size(), err, sizeof err);
    CHECK(rc < 0);
    CHECK(h9gpu_conn_lost(c.conn) != nullptr);
    printf("  garbage: %s\n", err);
}

// Toggles the client chains onto its device request are dropped: with
// skip_validation asked for, a bad buffer is still a validation error.
void testClientTogglesDropped() {
    Machine m;
    Conn c(&m);
    CHECK(c.requestAdapter());
    static const char* const on[] = {"skip_validation", "disable_robustness"};
    WGPUDawnTogglesDescriptor t = WGPU_DAWN_TOGGLES_DESCRIPTOR_INIT;
    t.enabledToggles = on;
    t.enabledToggleCount = 2;
    struct R {
        bool done = false;
        WGPUDevice d = nullptr;
    } r;
    WGPUDeviceDescriptor dd = WGPU_DEVICE_DESCRIPTOR_INIT;
    dd.nextInChain = &t.chain;
    WGPURequestDeviceCallbackInfo cb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
    cb.mode = WGPUCallbackMode_AllowSpontaneous;
    cb.callback = [](WGPURequestDeviceStatus s, WGPUDevice d, WGPUStringView, void* u, void*) {
        auto* r = static_cast<R*>(u);
        r->done = true;
        if (s == WGPURequestDeviceStatus_Success) r->d = d;
    };
    cb.userdata1 = &r;
    P.adapterRequestDevice(c.adapter, &dd, cb);
    c.pumpUntil([&] { return r.done; });
    CHECK(r.d != nullptr);
    c.device = r.d;
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = 16;
    bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_MapWrite;  // invalid together
    c.pushScope(WGPUErrorFilter_Validation);
    WGPUBuffer b = P.deviceCreateBuffer(c.device, &bd);
    auto [ty, msg] = c.popScope();
    CHECK(ty == WGPUErrorType_Validation);
    P.bufferRelease(b);
}

void testUnknownCtl() {
    Machine m;
    Conn c(&m);
    const char* argv[] = {"nonsense", "1"};
    char err[64];
    CHECK(h9gpu_conn_ctl(c.conn, 2, argv, err, sizeof err) == H9GPU_EUNKNOWN);
}

}  // namespace

int main(int argc, char** argv) {
    h9gpu_config cfg{};
    char err[256];
    if (h9gpu_init(&cfg, err, sizeof err) != 0) {
        fprintf(stderr, "h9gpu_init: %s\n", err);
        return 2;
    }
    struct {
        const char* name;
        void (*fn)();
    } tests[] = {
        {"revision", testRevision},
        {"clear a texture and read it back", testClearAndReadBack},
        {"a compute shader", testCompute},
        {"a write bigger than a frame", testBigWrite},
        {"SPIR-V is refused", testSpirvRefused},
        {"features are WebGPU's", testFeatures},
        {"adapter info is generic unless full", testAdapterInfo},
        {"memory over the cap is out of memory", testMemoryCap},
        {"freeing a connection returns its memory", testFreeReturnsMemory},
        {"two connections don't share a device", testTwoConnections},
        {"device loss ends the connection", testDeviceLoss},
        {"garbage is a protocol error", testGarbage},
        {"client toggles are dropped", testClientTogglesDropped},
        {"unknown ctl", testUnknownCtl},
        {"scanout presents the ring in order", testScanout},
    };
    const char* only = argc > 1 ? argv[1] : nullptr;
    int ran = 0;
    for (auto& t : tests) {
        if (only && !strstr(t.name, only)) continue;
        int before = failures;
        printf("test %s\n", t.name);
        fflush(stdout);
        t.fn();
        printf("%s %s\n", failures == before ? "ok  " : "FAIL", t.name);
        ran++;
    }
    printf("%d tests, %d failed checks\n", ran, failures);
    return failures ? 1 : 0;
}
