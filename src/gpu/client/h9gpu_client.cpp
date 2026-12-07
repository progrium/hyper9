// libwebgpu_h9: a webgpu.h implementation for h9 guests (design/gpu-device.md).
//
// Every wgpu* call is Dawn Wire's client, from the same Dawn revision as
// h9's server. The commands it serializes are framed (a 4-byte
// little-endian length, then whole commands) and written to /dev/gpu/N/wire
// (or /9/dev/gpu/N/wire from Linux); a reader thread reads the server's
// frames back and hands each to the client's HandleCommands.
//
// The wire client isn't thread-safe, and the reader thread calls into it, so
// every entry point takes one process-wide recursive lock (the X-macro
// wrappers below, generated from DawnProcTable by gen_wrap.py). Commands are
// buffered until a call that can make the program wait (a submit, an Async
// call, ProcessEvents, WaitAny, and the like) returns, or a frame fills;
// H9_GPU_FLUSH=all sends after every call instead.
//
// wgpuCreateInstance opens clone, checks the Dawn revision with "version
// REV", reserves the instance and injects h9's behind it with "instance ID
// GEN", then opens wire. It looks for the device at $H9_GPU, /dev/gpu, then
// /9/dev/gpu. H9_GPU_FD=CTL,WIRE uses two inherited descriptors instead,
// which is how the host loopback test (loopback.cpp) runs the same binaries
// against Dawn's server without h9.

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "dawn/dawn_proc.h"
#include "dawn/dawn_proc_table.h"
#include "dawn/dawn_version.h"
#include "dawn/wire/WireClient.h"

namespace {

// H9GPU_FRAME_MAX in src/gpu/h9gpu.h: the largest frame the device takes.
constexpr size_t kFrameMax = 16u << 20;
constexpr size_t kHeader = 4;

bool gDebug = false;
bool gTraceCalls = false;
bool gRemoteDone = false;
bool gProfile = false;  // H9_GPU_PROFILE=1: where the guest's time goes, every few seconds
bool gTimeline = false;  // H9_GPU_PROFILE=timeline: also each frame, submit, and wait, with its time

uint64_t NowNs() {
    return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch())
                        .count());
}

// Under the lock. calls: time inside API calls (outermost), which
// includes flush, the time writing frames to wire; wait: time WaitAny
// spent waiting for the server.
struct Profile {
    uint64_t since = 0, calls = 0, ncalls = 0, flush = 0, frames = 0, bytes = 0, wait = 0, waits = 0;
    // From the end of a wait to the next submit: the program's own work
    // between a result and the GPU's next job, which leaves the GPU idle.
    uint64_t waited = 0, tosubmit = 0, tosubmits = 0;
} gProf;

// One timeline event: "h9tl c <monotonic ns> <what> <n>", which sorts
// with the server's "h9tl s" lines, on the same host clock.
void Timeline(const char* what, uint64_t n) {
    if (gTimeline) fprintf(stderr, "h9tl c %llu %s %llu\n", (unsigned long long)NowNs(), what, (unsigned long long)n);
}

void ProfileReport() {
    uint64_t now = NowNs();
    if (gProf.since == 0) {
        gProf.since = now;
        return;
    }
    uint64_t wall = now - gProf.since;
    if (wall < 3000000000ull) return;
    double sw = double(wall) / 1e9;
    fprintf(stderr,
            "libwebgpu_h9 profile: %.1f s: in calls %.1f ms/s (%llu calls; writing wire %.1f ms/s, %llu frames, "
            "%.0f KB/s); waiting %.1f ms/s (%llu waits); from a wait to the next submit %.1f ms/s (%llu)\n",
            sw, double(gProf.calls) / 1e6 / sw, (unsigned long long)gProf.ncalls, double(gProf.flush) / 1e6 / sw,
            (unsigned long long)gProf.frames, double(gProf.bytes) / 1024 / sw, double(gProf.wait) / 1e6 / sw,
            (unsigned long long)gProf.waits, double(gProf.tosubmit) / 1e6 / sw, (unsigned long long)gProf.tosubmits);
    gProf = {};
    gProf.since = now;
}  // H9_GPU_LOCAL_DONE=0: every work-done goes to the server  // H9_GPU_DEBUG=2: every call, by name

// The proc's name, from Wrap<&DawnProcTable::name, ...>'s signature.
void TraceCall(const char* pretty) {
    const char* p = strstr(pretty, "&DawnProcTable::");
    if (p == nullptr) return;
    p += 16;
    size_t n = strcspn(p, ",>] ");
    fprintf(stderr, "libwebgpu_h9: call %.*s\n", int(n), p);
}
bool gFlushAll = false;

#define DBG(...)                                        \
    do {                                                \
        if (gDebug) fprintf(stderr, "libwebgpu_h9: " __VA_ARGS__); \
    } while (0)

// The Dawn revision this library was built from, as 40 hex digits: what
// "version" sends, and what the server compares with its own.
std::string Revision() {
    static const char hex[] = "0123456789abcdef";
    std::string s;
    for (uint8_t b : dawn::kDawnVersion) {
        s += hex[b >> 4];
        s += hex[b & 15];
    }
    return s;
}

// Process-wide state, never destroyed: the reader threads may still be
// running when the program exits.
struct Global {
    std::recursive_mutex mu;        // held around every call into the client
    std::mutex evmu;                // guards handled, for WaitAny's waits
    std::condition_variable evcv;   // signalled after each HandleCommands
    uint64_t handled = 0;
    bool flushWanted = false;
    std::vector<struct Connection*> conns;
};
Global& G() {
    static Global* g = new Global;
    return *g;
}
thread_local int tDepth = 0;

void FlushAll();

// Api holds the lock for one entry point. When the outermost one returns,
// buffered commands go out if the call asked for it (or H9_GPU_FLUSH=all).
struct Api {
    bool flush;
    uint64_t t0 = 0;
    explicit Api(bool f) : flush(f) {
        G().mu.lock();
        if (tDepth++ == 0 && gProfile) t0 = NowNs();
    }
    ~Api() {
        if (flush) G().flushWanted = true;
        if (--tDepth == 0 && (G().flushWanted || gFlushAll)) {
            G().flushWanted = false;
            FlushAll();
        }
        if (tDepth == 0 && gProfile) {
            gProf.calls += NowNs() - t0;
            gProf.ncalls++;
            ProfileReport();
        }
        G().mu.unlock();
    }
};

bool WriteAll(int fd, const void* p, size_t n) {
    auto* b = static_cast<const char*>(p);
    while (n > 0) {
        ssize_t w = write(fd, b, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return false;
        b += w;
        n -= size_t(w);
    }
    return true;
}

std::string ReadSmall(const std::string& path) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return "";
    char buf[512];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return "";
    std::string s(buf, size_t(n));
    while (!s.empty() && (s.back() == '\n' || s.back() == ' ')) s.pop_back();
    return s;
}

// Serializer frames the client's commands. The buffer holds one frame's
// commands, and Flush writes its length and then it. The commands must be
// 8-byte aligned, so the length isn't kept in front of them. The buffer is
// reserved at the frame maximum so a span GetCommandSpace returned stays
// put while the frame grows.
class Serializer final : public dawn::wire::CommandSerializer {
  public:
    explicit Serializer(struct Connection* c) : mConn(c) {
        mBuf.reserve(kFrameMax);
    }
    size_t GetMaximumAllocationSize() const override { return kFrameMax; }
    std::optional<std::span<volatile std::byte>> GetCommandSpace(size_t size) override {
        if (size > kFrameMax) return std::nullopt;
        if (mBuf.size() + size > kFrameMax && !Flush()) {
            // Lost: keep taking commands, and drop them.
            mBuf.clear();
        }
        size_t at = mBuf.size();
        mBuf.resize(at + size);
        return std::span<volatile std::byte>(mBuf.data() + at, size);
    }
    bool Flush() override;
    
  private:
    struct Connection* mConn;
    std::vector<std::byte> mBuf;
};

struct Connection {
    int n = -1;
    int ctl = -1;
    int wire = -1;
    std::string dir;  // empty under H9_GPU_FD
    bool lost = false;
    WGPUInstance instance = nullptr;
    Serializer ser{this};
    dawn::wire::WireClient* client = nullptr;

    void Lose(const char* why) {
        // Called with the lock held.
        if (lost) return;
        lost = true;
        std::string status = dir.empty() ? "" : ReadSmall(dir + "/" + std::to_string(n) + "/status");
        fprintf(stderr, "libwebgpu_h9: gpu connection %d lost: %s%s%s\n", n, why,
                status.empty() ? "" : "; status: ", status.c_str());
        client->Disconnect();
    }

    void Reader();
};

bool Serializer::Flush() {
    size_t len = mBuf.size();
    if (len == 0) return true;
    if (mConn->lost) {
        mBuf.clear();
        return false;
    }
    if (mConn->wire < 0) return true;  // before wire is open: keep it for the first flush
    uint64_t t0 = gProfile ? NowNs() : 0;
    uint8_t h[kHeader] = {uint8_t(len), uint8_t(len >> 8), uint8_t(len >> 16), uint8_t(len >> 24)};
    // Small frames go in one write with their length, big ones in two.
    bool ok;
    if (len <= 64 << 10) {
        mBuf.insert(mBuf.begin(), reinterpret_cast<std::byte*>(h), reinterpret_cast<std::byte*>(h) + kHeader);
        ok = WriteAll(mConn->wire, mBuf.data(), mBuf.size());
    } else {
        ok = WriteAll(mConn->wire, h, kHeader) && WriteAll(mConn->wire, mBuf.data(), len);
    }
    DBG("conn %d: sent frame of %zu bytes\n", mConn->n, len);
    Timeline("sent", len);
    if (gProfile) {
        gProf.flush += NowNs() - t0;
        gProf.frames++;
        gProf.bytes += len;
    }
    mBuf.clear();
    if (!ok) mConn->Lose(strerror(errno));
    return ok;
}

void FlushAll() {
    for (Connection* c : G().conns) c->ser.Flush();
}

void Bump() {
    {
        std::lock_guard<std::mutex> l(G().evmu);
        G().handled++;
    }
    G().evcv.notify_all();
}

// Reads the server's frames and hands each, whole, to the client. Reads of
// wire are a byte stream: a frame can arrive in pieces, and a read can end
// inside one.
void Connection::Reader() {
    std::vector<std::byte> in;
    size_t off = 0;
    // One h9 memory chunk (64 KiB), aligned to it: a read into a buffer
    // within one chunk is h9's fast path, a slice of the chunk's own
    // memory, where a 1 MiB buffer across chunks takes the long way on
    // every read, small or not. A big frame takes several reads.
    constexpr size_t kChunk = 64u << 10;
    std::unique_ptr<std::byte, decltype(&free)> chunkMem(static_cast<std::byte*>(aligned_alloc(kChunk, kChunk)), &free);
    std::span<std::byte> chunk(chunkMem.get(), chunkMem ? kChunk : 0);
    std::vector<std::byte> aligned;
    const char* why = "end of file";
    for (;;) {
        ssize_t r = read(wire, chunk.data(), chunk.size());
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) why = strerror(errno);
        if (r <= 0) break;
        in.insert(in.end(), chunk.begin(), chunk.begin() + r);
        bool bad = false;
        for (;;) {
            size_t have = in.size() - off;
            if (have < kHeader) break;
            const auto* h = reinterpret_cast<const uint8_t*>(in.data() + off);
            size_t len = size_t(h[0]) | size_t(h[1]) << 8 | size_t(h[2]) << 16 | size_t(h[3]) << 24;
            if (len > kFrameMax) {
                why = "frame over the maximum";
                bad = true;
                break;
            }
            if (have < kHeader + len) break;
            DBG("conn %d: got frame of %zu bytes\n", n, len);
            Timeline("got", len);
            // The commands must be 8-byte aligned, which they're not after
            // a length at an odd place in the stream: copy them if so.
            const std::byte* p = in.data() + off + kHeader;
            if (reinterpret_cast<uintptr_t>(p) % 8 != 0) {
                aligned.assign(p, p + len);
                p = aligned.data();
            }
            bool ok;
            {
                Api g(true);
                if (len >= 65536) Timeline("handle", len);
                ok = client->HandleCommands(std::span<const volatile std::byte>(p, len));
                if (len >= 65536) Timeline("handled", len);
            }
            off += kHeader + len;
            Bump();
            if (!ok) {
                why = "server sent a command the client couldn't handle";
                bad = true;
                break;
            }
        }
        if (bad) break;
        if (off == in.size()) {
            in.clear();
            off = 0;
        } else if (off > (4u << 20)) {
            in.erase(in.begin(), in.begin() + off);
            off = 0;
        }
    }
    {
        Api g(true);
        Lose(why);
    }
    Bump();
}

DawnProcTable gClient;  // the wire client's own procs

WGPUInstance Connect(const WGPUInstanceDescriptor* desc) {
    auto* c = new Connection;
    auto fail = [&](const std::string& msg) -> WGPUInstance {
        fprintf(stderr, "libwebgpu_h9: %s\n", msg.c_str());
        if (c->ctl >= 0) close(c->ctl);
        if (c->wire >= 0) close(c->wire);
        // The client and its reservation are left behind: tearing them down
        // would release the instance we're returning null instead of.
        return nullptr;
    };

    if (const char* fds = getenv("H9_GPU_FD")) {
        if (sscanf(fds, "%d,%d", &c->ctl, &c->wire) != 2) return fail("H9_GPU_FD isn't CTL,WIRE");
    } else {
        std::vector<std::string> dirs;
        if (const char* e = getenv("H9_GPU")) dirs.push_back(e);
        dirs.push_back("/dev/gpu");
        dirs.push_back("/9/dev/gpu");
        std::string tried;
        for (auto& d : dirs) {
            c->ctl = open((d + "/clone").c_str(), O_RDWR | O_CLOEXEC);
            if (c->ctl >= 0) {
                c->dir = d;
                break;
            }
            tried += (tried.empty() ? "" : ", ") + d + "/clone: " + strerror(errno);
        }
        if (c->ctl < 0) return fail("no GPU device (is the machine run with --gpu?): " + tried);
    }

    char nb[32] = {0};
    ssize_t r;
    do r = read(c->ctl, nb, sizeof nb - 1);
    while (r < 0 && errno == EINTR);
    if (r <= 0 || sscanf(nb, "%d", &c->n) != 1) return fail("reading the connection number from clone failed");

    std::string rev = Revision();
    std::string cmd = "version " + rev;
    if (!WriteAll(c->ctl, cmd.data(), cmd.size())) {
        std::string status = c->dir.empty() ? "" : ReadSmall(c->dir + "/" + std::to_string(c->n) + "/status");
        return fail("the GPU device refused this library's Dawn revision " + rev + " (" + strerror(errno) +
                    (status.empty() ? "" : "); device status: " + status) +
                    (status.empty() ? ")" : ""));
    }

    dawn::wire::WireClientDescriptor wd;
    wd.serializer = &c->ser;
    c->client = new dawn::wire::WireClient(wd);
    dawn::wire::ReservedInstance ri = c->client->ReserveInstance(desc);
    if (ri.instance == nullptr) return fail("the wire client couldn't reserve an instance");

    cmd = "instance " + std::to_string(ri.handle.id) + " " + std::to_string(ri.handle.generation);
    if (!WriteAll(c->ctl, cmd.data(), cmd.size()))
        return fail(std::string("the GPU device refused \"") + cmd + "\": " + strerror(errno));

    if (c->wire < 0) {
        std::string p = c->dir + "/" + std::to_string(c->n) + "/wire";
        c->wire = open(p.c_str(), O_RDWR | O_CLOEXEC);
        if (c->wire < 0) return fail("opening " + p + ": " + strerror(errno));
    }
    DBG("conn %d: ready, dawn %s, instance %u/%u\n", c->n, rev.c_str(), ri.handle.id, ri.handle.generation);

    c->instance = ri.instance;
    G().conns.push_back(c);
    std::thread([c] { c->Reader(); }).detach();
    return ri.instance;
}

// The entry points. Wrap<&DawnProcTable::x>::Call<F> takes the lock and
// calls the client's x; F says whether to send what's buffered afterward.
template <auto Member, typename Fn>
struct Wrap;
template <auto Member, typename R, typename... A>
struct Wrap<Member, R (*)(A...)> {
    template <bool Flush>
    static R Call(A... a) {
        if (gTraceCalls) TraceCall(__PRETTY_FUNCTION__);
        Api g(Flush);
        return (gClient.*Member)(a...);
    }
};

// ImplicitDeviceSynchronization says a device can be used from several
// threads at once. Dawn Wire never passes it through (it's on the wire's
// list of native-only features), but this library takes one lock around
// every call, so it holds for every device made through it: report it on
// every adapter and device, and take it out of a device request before
// the wire sees it. Programs written for native Dawn ask for it (llama.cpp's
// ggml-webgpu won't use an adapter without it).
constexpr WGPUFeatureName kImplicitSync = WGPUFeatureName_ImplicitDeviceSynchronization;

// The feature arrays handed out with kImplicitSync added: ours to free,
// not the client's.
std::vector<const WGPUFeatureName*>& OwnFeatureArrays() {
    static auto* v = new std::vector<const WGPUFeatureName*>;
    return *v;
}

void AddImplicitSync(WGPUSupportedFeatures* f) {
    if (f == nullptr) return;
    for (size_t i = 0; i < f->featureCount; i++)
        if (f->features[i] == kImplicitSync) return;
    auto* a = static_cast<WGPUFeatureName*>(malloc((f->featureCount + 1) * sizeof(WGPUFeatureName)));
    if (a == nullptr) return;
    std::copy(f->features, f->features + f->featureCount, a);
    a[f->featureCount] = kImplicitSync;
    gClient.supportedFeaturesFreeMembers(*f);
    f->features = a;
    f->featureCount++;
    OwnFeatureArrays().push_back(a);
}

void AdapterGetFeatures(WGPUAdapter adapter, WGPUSupportedFeatures* features) {
    Api g(false);
    gClient.adapterGetFeatures(adapter, features);
    AddImplicitSync(features);
}

void DeviceGetFeatures(WGPUDevice device, WGPUSupportedFeatures* features) {
    Api g(false);
    gClient.deviceGetFeatures(device, features);
    AddImplicitSync(features);
}

void SupportedFeaturesFreeMembers(WGPUSupportedFeatures features) {
    Api g(false);
    auto& own = OwnFeatureArrays();
    auto it = std::find(own.begin(), own.end(), features.features);
    if (it == own.end()) return gClient.supportedFeaturesFreeMembers(features);
    own.erase(it);
    free(const_cast<WGPUFeatureName*>(features.features));
}

WGPUBool AdapterHasFeature(WGPUAdapter adapter, WGPUFeatureName f) {
    Api g(false);
    return f == kImplicitSync || gClient.adapterHasFeature(adapter, f);
}

WGPUBool DeviceHasFeature(WGPUDevice device, WGPUFeatureName f) {
    Api g(false);
    return f == kImplicitSync || gClient.deviceHasFeature(device, f);
}

// Dawn's toggles (WGPUDawnTogglesDescriptor) are native-only: the wire
// client refuses an instance descriptor that chains them, and h9's server
// drops whatever toggles a guest sends with an adapter or device request
// and applies its own. Programs written for native Dawn chain them anyway
// (llama.cpp's ggml-webgpu does, on all three), so they're taken out of
// the chain here. NoToggles unlinks them for the length of one call and
// puts them back after: the chain is the caller's.
class NoToggles {
  public:
    explicit NoToggles(WGPUChainedStruct** link) {
        while (*link != nullptr) {
            WGPUChainedStruct* s = *link;
            if (s->sType == WGPUSType_DawnTogglesDescriptor) {
                mUnlinked.push_back({link, s});
                *link = s->next;
            } else {
                link = &s->next;
            }
        }
    }
    ~NoToggles() {
        for (auto it = mUnlinked.rbegin(); it != mUnlinked.rend(); ++it) *it->link = it->s;
    }

  private:
    struct Unlinked {
        WGPUChainedStruct** link;
        WGPUChainedStruct* s;
    };
    std::vector<Unlinked> mUnlinked;
};

WGPUInstance CreateInstance(const WGPUInstanceDescriptor* desc) {
    Api g(true);
    if (desc == nullptr) return Connect(desc);
    WGPUInstanceDescriptor d = *desc;
    NoToggles nt(&d.nextInChain);
    return Connect(&d);
}

WGPUFuture InstanceRequestAdapter(WGPUInstance inst, const WGPURequestAdapterOptions* options,
                                  WGPURequestAdapterCallbackInfo info) {
    Api g(true);
    if (options == nullptr) return gClient.instanceRequestAdapter(inst, options, info);
    WGPURequestAdapterOptions o = *options;
    NoToggles nt(&o.nextInChain);
    return gClient.instanceRequestAdapter(inst, &o, info);
}

WGPUFuture AdapterRequestDevice(WGPUAdapter adapter, const WGPUDeviceDescriptor* desc,
                                WGPURequestDeviceCallbackInfo info) {
    Api g(true);
    if (desc == nullptr) return gClient.adapterRequestDevice(adapter, desc, info);
    WGPUDeviceDescriptor d = *desc;
    NoToggles nt(&d.nextInChain);
    std::vector<WGPUFeatureName> feats;
    for (size_t i = 0; i < d.requiredFeatureCount; i++)
        if (d.requiredFeatures[i] != kImplicitSync) feats.push_back(d.requiredFeatures[i]);
    d.requiredFeatures = feats.data();
    d.requiredFeatureCount = feats.size();
    return gClient.adapterRequestDevice(adapter, &d, info);
}

// Queue work done without a round trip. Programs wait for their queue's
// work far more often than they submit any: llama.cpp's scheduler waits
// after each input it writes, a dozen times a token, with nothing
// submitted since the last wait. Natively that's a check of a counter;
// over the wire each one is a round trip, two guest thread wakeups that
// cost far more than the GPU's work. So the library keeps, per queue, how
// many submits it has sent and how many a work-done callback from the
// server has covered. When every submit is covered, a new
// OnSubmittedWorkDone is done already: its future is the library's own
// (kLocalFuture set) and completes at once. Writes (WriteBuffer,
// WriteTexture) aren't submits: everything that could observe them, a
// later submit or map, is ordered after them on the server anyway.
constexpr uint64_t kLocalFuture = uint64_t(1) << 63;

struct QueueState {
    uint64_t submitted = 0;  // submits sent
    uint64_t done = 0;       // submits a work-done callback has covered
};
std::vector<std::pair<WGPUQueue, QueueState>>& Queues() {
    static auto* v = new std::vector<std::pair<WGPUQueue, QueueState>>;
    return *v;
}
QueueState& StateOf(WGPUQueue q) {
    for (auto& e : Queues())
        if (e.first == q) return e.second;
    Queues().push_back({q, {}});
    return Queues().back().second;
}

// A local future whose callback waits for WaitAny or ProcessEvents.
struct LocalDone {
    uint64_t id;
    WGPUQueueWorkDoneCallbackInfo info;
};
std::vector<LocalDone>& LocalPending() {
    static auto* v = new std::vector<LocalDone>;
    return *v;
}
uint64_t gNextLocal = 0;

void FireLocal(const WGPUQueueWorkDoneCallbackInfo& info) {
    if (info.callback != nullptr)
        info.callback(WGPUQueueWorkDoneStatus_Success, WGPUStringView{nullptr, 0}, info.userdata1, info.userdata2);
}

// Runs the pending local callbacks that `pick` accepts. Called with the
// lock held, as the client runs its own callbacks.
template <typename Pick>
void FireLocalPending(Pick pick) {
    auto& v = LocalPending();
    for (size_t i = 0; i < v.size();) {
        if (pick(v[i])) {
            LocalDone d = v[i];
            v.erase(v.begin() + i);
            FireLocal(d.info);
        } else {
            i++;
        }
    }
}

struct RemoteDone {
    WGPUQueue queue;
    uint64_t covers;
    WGPUQueueWorkDoneCallbackInfo orig;
};

void OnRemoteDone(WGPUQueueWorkDoneStatus status, WGPUStringView message, void* u1, void*) {
    std::unique_ptr<RemoteDone> r(static_cast<RemoteDone*>(u1));
    if (status == WGPUQueueWorkDoneStatus_Success) {
        QueueState& qs = StateOf(r->queue);
        qs.done = std::max(qs.done, r->covers);
    }
    if (r->orig.callback != nullptr) r->orig.callback(status, message, r->orig.userdata1, r->orig.userdata2);
}

void QueueSubmit(WGPUQueue queue, size_t count, const WGPUCommandBuffer* commands) {
    Api g(true);
    StateOf(queue).submitted++;
    if (gProfile && gProf.waited != 0) {
        gProf.tosubmit += NowNs() - gProf.waited;
        gProf.tosubmits++;
        gProf.waited = 0;
    }
    Timeline("submit", StateOf(queue).submitted);
    gClient.queueSubmit(queue, count, commands);
    if (gRemoteDone) return;
    // Track this submit's work done in the same frame, with no callback of
    // the program's own, so a later OnSubmittedWorkDone, such as
    // ggml's wait after reading a result back, finds it done already
    // rather than costing another round trip.
    WGPUQueueWorkDoneCallbackInfo w = WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT;
    w.mode = WGPUCallbackMode_AllowSpontaneous;
    w.callback = OnRemoteDone;
    w.userdata1 = new RemoteDone{queue, StateOf(queue).submitted, WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT};
    gClient.queueOnSubmittedWorkDone(queue, w);
}

WGPUFuture QueueOnSubmittedWorkDone(WGPUQueue queue, WGPUQueueWorkDoneCallbackInfo info) {
    Api g(true);
    QueueState& qs = StateOf(queue);
    if (qs.done == qs.submitted && !gRemoteDone) {
        uint64_t id = kLocalFuture | ++gNextLocal;
        if (info.mode == WGPUCallbackMode_AllowSpontaneous) {
            FireLocal(info);
        } else {
            LocalPending().push_back({id, info});
        }
        return WGPUFuture{id};
    }
    auto* r = new RemoteDone{queue, qs.submitted, info};
    WGPUQueueWorkDoneCallbackInfo w = info;
    w.callback = OnRemoteDone;
    w.userdata1 = r;
    w.userdata2 = nullptr;
    return gClient.queueOnSubmittedWorkDone(queue, w);
}

void InstanceProcessEvents(WGPUInstance inst) {
    Api g(true);
    gClient.instanceProcessEvents(inst);
    FireLocalPending([](const LocalDone& d) { return d.info.mode == WGPUCallbackMode_AllowProcessEvents; });
}

// WaitAny over futures some of which are local: those are complete, so
// it returns at once, after asking the client about the rest without
// waiting.
WGPUWaitStatus WaitAnyWithLocal(WGPUInstance inst, size_t count, WGPUFutureWaitInfo* futures) {
    Api g(true);
    std::vector<WGPUFutureWaitInfo> remote;
    for (size_t i = 0; i < count; i++) {
        if (futures[i].future.id & kLocalFuture) {
            futures[i].completed = true;
            uint64_t id = futures[i].future.id;
            FireLocalPending([id](const LocalDone& d) { return d.id == id; });
        } else {
            remote.push_back(futures[i]);
        }
    }
    if (!remote.empty()) {
        gClient.instanceWaitAny(inst, remote.size(), remote.data(), 0);
        size_t k = 0;
        for (size_t i = 0; i < count; i++)
            if (!(futures[i].future.id & kLocalFuture)) futures[i].completed = remote[k++].completed;
    }
    return WGPUWaitStatus_Success;
}

// WaitAny with a timeout waits here, with the lock released, for the reader
// thread to handle more of the server's commands, and asks the client again
// without a timeout each time. The client's own timed wait would hold the
// lock the reader needs.
WGPUWaitStatus WaitAnyRemote(WGPUInstance inst, size_t count, WGPUFutureWaitInfo* futures, uint64_t timeoutNS);

WGPUWaitStatus InstanceWaitAny(WGPUInstance inst, size_t count, WGPUFutureWaitInfo* futures, uint64_t timeoutNS) {
    for (size_t i = 0; i < count; i++)
        if (futures[i].future.id & kLocalFuture) return WaitAnyWithLocal(inst, count, futures);
    if (!gProfile) return WaitAnyRemote(inst, count, futures, timeoutNS);
    uint64_t t0 = NowNs();
    Timeline("wait", count);
    WGPUWaitStatus st = WaitAnyRemote(inst, count, futures, timeoutNS);
    Timeline("waited", count);
    std::lock_guard<std::recursive_mutex> l(G().mu);
    uint64_t now = NowNs();
    gProf.wait += now - t0;
    gProf.waits++;
    gProf.waited = now;
    return st;
}

WGPUWaitStatus WaitAnyRemote(WGPUInstance inst, size_t count, WGPUFutureWaitInfo* futures, uint64_t timeoutNS) {
    using Clock = std::chrono::steady_clock;
    auto start = Clock::now();
    for (;;) {
        uint64_t seen;
        {
            std::lock_guard<std::mutex> l(G().evmu);
            seen = G().handled;
        }
        WGPUWaitStatus st;
        {
            Api g(true);
            st = gClient.instanceWaitAny(inst, count, futures, 0);
        }
        if (st != WGPUWaitStatus_TimedOut || timeoutNS == 0) {
            if (gTraceCalls)
                fprintf(stderr, "libwebgpu_h9: waitAny %lld us\n",
                        (long long)std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - start).count());
            return st;
        }
        std::unique_lock<std::mutex> l(G().evmu);
        auto pred = [&] { return G().handled != seen; };
        if (timeoutNS == UINT64_MAX) {
            G().evcv.wait(l, pred);
        } else {
            auto deadline = start + std::chrono::nanoseconds(timeoutNS);
            if (!G().evcv.wait_until(l, deadline, pred)) return WGPUWaitStatus_TimedOut;
        }
    }
}

struct Named {
    std::string_view name;
    WGPUProc proc;
};
std::vector<Named>& Exports();

// wgpuGetProcAddress returns this library's exported entry points, which go
// through the wrappers, rather than the client's own.
WGPUProc GetProcAddress(WGPUStringView name) {
    std::string_view n(name.data ? name.data : "", name.data == nullptr ? 0 : name.length == WGPU_STRLEN ? strlen(name.data) : name.length);
    for (auto& e : Exports())
        if (e.name == n) return e.proc;
    return nullptr;
}

DawnProcTable MakeProcs() {
    gClient = dawn::wire::client::GetProcs();
    DawnProcTable p = gClient;
#define X(member, Name, flush) p.member = Wrap<&DawnProcTable::member, decltype(DawnProcTable::member)>::Call<flush>;
#include "wrap.inc"
#undef X
    p.createInstance = CreateInstance;
    p.instanceRequestAdapter = InstanceRequestAdapter;
    p.adapterRequestDevice = AdapterRequestDevice;
    p.adapterGetFeatures = AdapterGetFeatures;
    p.deviceGetFeatures = DeviceGetFeatures;
    p.supportedFeaturesFreeMembers = SupportedFeaturesFreeMembers;
    p.adapterHasFeature = AdapterHasFeature;
    p.deviceHasFeature = DeviceHasFeature;
    p.instanceWaitAny = InstanceWaitAny;
    p.instanceProcessEvents = InstanceProcessEvents;
    p.queueSubmit = QueueSubmit;
    p.queueOnSubmittedWorkDone = QueueOnSubmittedWorkDone;
    p.getProcAddress = GetProcAddress;
    return p;
}

__attribute__((constructor)) void Init() {
    const char* d = getenv("H9_GPU_DEBUG");
    gDebug = d && *d && strcmp(d, "0") != 0;
    gTraceCalls = d && strcmp(d, "2") == 0;
    const char* ld = getenv("H9_GPU_LOCAL_DONE");
    gRemoteDone = ld && strcmp(ld, "0") == 0;
    const char* pf = getenv("H9_GPU_PROFILE");
    gProfile = pf && *pf && strcmp(pf, "0") != 0;
    gTimeline = pf && strcmp(pf, "timeline") == 0;
    const char* f = getenv("H9_GPU_FLUSH");
    gFlushAll = f && strcmp(f, "all") == 0;
    static DawnProcTable procs = MakeProcs();
    dawnProcSetProcs(&procs);
}

}  // namespace

// The exported wgpu* functions (dawn_proc.cpp) call through the table
// above. These are for wgpuGetProcAddress.
#define X(member, Name, flush) extern "C" WGPU_EXPORT decltype(wgpu##Name) wgpu##Name;
#include "wrap.inc"
#undef X

namespace {
std::vector<Named>& Exports() {
    static auto* v = new std::vector<Named>{
#define X(member, Name, flush) {"wgpu" #Name, reinterpret_cast<WGPUProc>(&wgpu##Name)},
#include "wrap.inc"
#undef X
    };
    return *v;
}
}  // namespace

// ---- h9gpu_client.h ---------------------------------------------------

namespace {
// The connection instance was made on. Under the lock.
Connection* ConnOf(WGPUInstance instance) {
    for (Connection* c : G().conns)
        if (c->instance == instance) return c;
    return nullptr;
}
}  // namespace

#define H9_EXPORT extern "C" __attribute__((visibility("default")))

H9_EXPORT int h9gpuCtl(WGPUInstance instance, const char* cmd, char* reply, size_t n) {
    Api g(false);
    Connection* c = ConnOf(instance);
    if (c == nullptr || c->lost) {
        errno = c == nullptr ? EINVAL : EPIPE;
        return -1;
    }
    // Everything written before the command goes first: h9 runs ctl
    // commands in order with the wire's frames.
    if (!c->ser.Flush()) {
        errno = EPIPE;
        return -1;
    }
    if (!WriteAll(c->ctl, cmd, strlen(cmd))) {
        int e = errno;
        DBG("conn %d: \"%s\": %s\n", c->n, cmd, strerror(e));
        errno = e;
        return -1;
    }
    if (n > 0) {
        ssize_t r;
        do r = pread(c->ctl, reply, n - 1, 0);
        while (r < 0 && errno == EINTR);
        if (r < 0 && errno == ESPIPE) r = read(c->ctl, reply, n - 1);  // H9_GPU_FD's sockets
        if (r < 0) return -1;
        reply[r] = 0;
        while (r > 0 && (reply[r - 1] == '\n' || reply[r - 1] == ' ')) reply[--r] = 0;
    }
    return 0;
}

H9_EXPORT int h9gpuOpen(WGPUInstance instance, const char* name, int flags) {
    Api g(false);
    Connection* c = ConnOf(instance);
    if (c == nullptr || c->dir.empty()) {
        errno = c == nullptr ? EINVAL : ENOTSUP;
        return -1;
    }
    std::string p = c->dir + "/" + std::to_string(c->n) + "/" + name;
    return open(p.c_str(), flags | O_CLOEXEC);
}

H9_EXPORT WGPUTexture h9gpuReserveTexture(WGPUDevice device, const WGPUTextureDescriptor* desc, uint32_t handle[4]) {
    Api g(false);
    // The device's connection, through its adapter's instance.
    WGPUAdapter a = gClient.deviceGetAdapter(device);
    WGPUInstance inst = a != nullptr ? gClient.adapterGetInstance(a) : nullptr;
    Connection* c = ConnOf(inst);
    if (inst != nullptr) gClient.instanceRelease(inst);
    if (a != nullptr) gClient.adapterRelease(a);
    if (c == nullptr || desc == nullptr) return nullptr;
    dawn::wire::ReservedTexture r = c->client->ReserveTexture(device, desc);
    handle[0] = r.handle.id;
    handle[1] = r.handle.generation;
    handle[2] = r.deviceHandle.id;
    handle[3] = r.deviceHandle.generation;
    return r.texture;
}

// For programs that want to know what they're talking to.
H9_EXPORT const char* h9gpuClientRevision() {
    static std::string r = Revision();
    return r.c_str();
}
