// The Dawn backend's per-connection state (src/gpu/dawn/server.cpp),
// shared with the other files of the backend: gpu-screen's scanout
// (scanout.cpp) reaches the connection's WireServer, instance, and
// devices through it. Everything here is touched only from the
// connection's kproc, inside an h9gpu_conn_* call, except Out and lost,
// which are locked.
#ifndef H9GPU_DAWN_CONN_H
#define H9GPU_DAWN_CONN_H

#include "../h9gpu.h"

#include <dawn/dawn_proc_table.h>
#include <dawn/wire/WireServer.h>
#include <webgpu/webgpu.h>

#include <cstddef>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// The connection's return frames, handed to cfg.out only from inside a
// conn call on the kproc. Dawn can serialize a callback from another
// thread (an AllowSpontaneous callback on a worker), so it's locked.
// H9_GPU_PROFILE=timeline's events (server.cpp).
void h9gpu_timeline(const char* what, uint64_t n);

struct Out;
// The Out of the conn call this thread is in, if any (Scope sets it).
inline thread_local const Out* tlsOut = nullptr;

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
        if (size >= 65536) h9gpu_timeline("space", size);
        cur.resize(off + size);
        if (size >= 65536) h9gpu_timeline("spaced", size);
        return std::span<volatile std::byte>(cur.data() + off, size);
    }

    // Wakes #G's kproc when frames become ready on another thread, as
    // the wire server's spontaneous callbacks flush them. Cleared before
    // the connection goes.
    void (*wake)(void*) = nullptr;
    void* wakectx = nullptr;

    bool Flush() override {
        void (*w)(void*) = nullptr;
        void* ctx = nullptr;
        {
            std::lock_guard<std::mutex> l(mu);
            flushLocked();
            if (!ready.empty() && tlsOut != this) {
                w = wake;
                ctx = wakectx;
                h9gpu_timeline("wake", ready.size());
            }
        }
        // Outside the lock, so the kproc never waits on a wake in progress.
        // #G's wake only touches its Conv, which outlives the connection.
        if (w != nullptr) w(ctx);
        return true;
    }

    void flushLocked() {
        if (cur.empty()) return;
        if (cur.size() >= 65536) h9gpu_timeline("flush", cur.size());
        ready.emplace_back(cur.begin(), cur.end());
        if (cur.size() >= 65536) h9gpu_timeline("flushed", cur.size());
        cur.clear();
    }

    std::vector<std::vector<std::byte>> take() {
        std::lock_guard<std::mutex> l(mu);
        flushLocked();
        return std::move(ready);
    }
};


struct h9gpu_conn {
    h9gpu_conn_config cfg{};
    WGPUInstance instance = nullptr;
    Out out;
    // Before server, which uses it until it's gone.
    std::unique_ptr<dawn::wire::server::MemoryTransferService> transfer;
    std::unique_ptr<dawn::wire::WireServer> server;
    bool injected = false;

    std::mutex lostMu;
    std::string lost;  // empty: not lost

    // Accounting (charge, track, release, destroy): scanout's own
    // textures go through it too, so --gpu-memory covers them.
    // Accounting: what each live buffer, texture, and query set was
    // charged, and the references the server holds on it.
    struct Charged {
        int64_t bytes;
        int refs;
    };
    std::unordered_map<void*, Charged> charged;
    int64_t held = 0;

    std::unordered_set<WGPUDevice> devices;

    // H9_GPU_PROFILE: where the kproc's time goes, reported every few
    // seconds (server.cpp, profileReport).
    struct Profile {
        uint64_t since = 0;  // ns, the window's start
        uint64_t frames = 0, bytes = 0;
        uint64_t handle = 0;  // ns in HandleCommands, all of it
        uint64_t submit = 0, finish = 0, bindgroup = 0, write = 0;  // ns, parts of handle
        uint64_t submits = 0, bindgroups = 0, writes = 0;
        uint64_t tick = 0, ticks = 0;  // ns in InstanceProcessEvents
        uint64_t gpu = 0, gpudone = 0;  // ns from submit to its work done, and how many
        uint64_t busy = 0, lastdone = 0;  // ns the queue was busy, and when it last finished
        uint64_t outstanding = 0;         // submits not yet done
        uint64_t idle = 0, longidle = 0, longidles = 0;  // ns the queue sat empty before a submit
    } prof;

    // The last ctl command's reply (h9gpu_conn_reply), such as an export's
    // token.
    std::string reply;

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
    void release(void* obj);

    // A destroy: the memory is freed now, though the handle lives on.
    void destroy(void* obj) {
        auto it = charged.find(obj);
        if (it == charged.end() || it->second.bytes == 0) return;
        charge(-it->second.bytes);
        it->second.bytes = 0;
    }

    void drain() {
        for (auto& f : out.take()) {
            h9gpu_timeline("reply", f.size());
            if (cfg.out != nullptr) cfg.out(cfg.ctx, reinterpret_cast<const uint8_t*>(f.data()), f.size());
        }
    }
};


// Dawn's own proc table, unwrapped: for h9's own calls (scanout's
// surfaces and textures), which the guest's restrictions don't apply to.
const DawnProcTable& h9gpu_dawn_native_procs();

// gpu-sharing (sharing.cpp): its ctl commands (export, import, begin,
// end), the features it adds to every device, the hook for a shared
// texture's last release, and a connection's cleanup before its devices
// go. server.cpp has weak defaults for builds without it.
int h9gpu_dawn_sharing_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr);
void h9gpu_dawn_sharing_features(WGPUAdapter a, std::vector<WGPUFeatureName>& out);
void h9gpu_dawn_sharing_released(h9gpu_conn* c, void* obj);
void h9gpu_dawn_sharing_free(h9gpu_conn* c);

// A release: gives the charge back on the last reference.
inline void h9gpu_conn::release(void* obj) {
    auto it = charged.find(obj);
    if (it == charged.end()) return;
    if (--it->second.refs > 0) return;
    if (it->second.bytes > 0) charge(-it->second.bytes);
    charged.erase(it);
    h9gpu_dawn_sharing_released(this, obj);
}

// gpu-screen's ctl commands (ring, slot, present), in scanout.cpp.
// Returns 0, <0 with err, or H9GPU_EUNKNOWN for a command it doesn't
// know. Until scanout.cpp exists, server.cpp's weak default answers
// H9GPU_EUNKNOWN.
int h9gpu_dawn_scanout_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr);
// On each tick: passes on the screen's size when it changed. Returns 1
// while scanout is claimed, so #G keeps ticking for resizes.
int h9gpu_dawn_scanout_tick(h9gpu_conn* c);

#endif
