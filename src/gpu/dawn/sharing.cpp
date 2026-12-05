// gpu-sharing on the Dawn backend (design/gpu-sharing.md): textures one
// connection exports and another imports, in host-shareable memory h9
// allocates, handed over with the host's fences, which h9 keeps.
//
// ctl commands, run on the connection's kproc in its ordered stream:
//
//   export ID GEN DEVICE DEVGEN W H FORMAT   reply: the token
//   import TOKEN ID GEN DEVICE DEVGEN
//   begin ID GEN
//   trybegin ID GEN    begin, failing "in use" at once instead of waiting
//   end ID GEN
//
// ID GEN is the texture handle the client reserved with ReserveTexture,
// and DEVICE DEVGEN its device's handle, which Dawn Wire injects against.
//
// On Linux the memory is a Vulkan opaque FD, allocated on a VkDevice h9
// makes for the moment on the exporter's physical device, and each
// connection imports it with SharedTextureMemoryOpaqueFD. A handover is
// EndAccess on one device, whose fence (a VkSemaphore opaque FD, or a sync
// FD) is exported, then imported on the next device for its BeginAccess.
// Dawn's Vulkan backend can't end access without an external semaphore, so
// a driver without VK_KHR_external_semaphore_fd (lavapipe) can't share;
// export says so. SwiftShader can.
//
// On macOS the memory is an IOSurface h9 makes, and each connection
// imports it with SharedTextureMemoryIOSurface. A handover's fence is the
// ending device's MTLSharedEvent and the value it signals, which the next
// device's BeginAccess waits for on the GPU.
//
// State shared between connections (the tokens, and who holds access) is
// under one lock; different connections' kprocs run at once.
#include "conn.h"

#include <dawn/native/DawnNative.h>

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <map>
#include <mutex>
#include <string>
#include <unordered_map>

#if defined(__linux__)
#include <dawn/native/VulkanBackend.h>
#include <sys/random.h>
#define H9_SHARE_VULKAN 1
#elif defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurfaceRef.h>
#define H9_SHARE_METAL 1
#endif

namespace {

void seterr(char* err, size_t nerr, const char* fmt, ...) {
    if (err == nullptr || nerr == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, nerr, fmt, ap);
    va_end(ap);
}

const DawnProcTable& P() { return h9gpu_dawn_native_procs(); }

bool parseU32(const char* s, uint32_t* v) {
    char* end;
    errno = 0;
    unsigned long x = strtoul(s, &end, 10);
    if (errno != 0 || *s == 0 || *end != 0 || x > 0xFFFFFFFFul) return false;
    *v = uint32_t(x);
    return true;
}

struct Shared;

// One connection's texture over a Shared: what export or import made.
struct Entry {
    Shared* s = nullptr;
    h9gpu_conn* c = nullptr;
    WGPUDevice dev = nullptr;
    WGPUSharedTextureMemory stm = nullptr;
    WGPUTexture tex = nullptr;  // the wire holds the only reference
    bool access = false;
};

struct Shared {
    std::string token;
    const void* machine = nullptr;
    uint32_t w = 0, h = 0;
    WGPUTextureFormat format = WGPUTextureFormat_Undefined;
    int refs = 0;              // entries
    std::vector<Entry*> entries;
    Entry* holder = nullptr;   // the entry with access
    // The memory is charged once, to the exporter, and moves to another
    // connection that has it if the exporter closes first.
    h9gpu_conn* payer = nullptr;
    int64_t bytes = 0;

    // The handover from the last end: its fence, exported, the value it
    // signals, and the image's layouts (Vulkan), for the next begin.
    int fenceFd = -1;
    WGPUSharedFenceType fenceType = WGPUSharedFenceType(0);
    uint64_t fenceValue = 0;
    bool initialized = false;
    int32_t oldLayout = 0, newLayout = 0;
#if H9_SHARE_METAL
    CFTypeRef event = nullptr;  // the id<MTLSharedEvent>, retained
    IOSurfaceRef surface = nullptr;
#endif

#if H9_SHARE_VULKAN
    int memFd = -1;
    uint32_t memType = 0;
    uint64_t size = 0;
    VkExternalMemoryImageCreateInfo ext{};
    VkImageCreateInfo ici{};
#endif
};

std::recursive_mutex gmu;
// Signaled when a texture's access ends or its entry goes, for a begin
// waiting on another connection's end (gpu-dmabuf).
std::condition_variable_any gcv;
std::unordered_map<std::string, Shared*> gTokens;
// Each connection's entries, by texture handle (id << 32 | generation).
std::unordered_map<h9gpu_conn*, std::map<uint64_t, Entry*>> gConns;
// Each connection's entries, by texture, for the release hook.
std::unordered_map<void*, Entry*> gByTex;

uint64_t key(uint32_t id, uint32_t gen) { return uint64_t(id) << 32 | gen; }

std::string newToken() {
    uint8_t b[32];
    size_t got = 0;
#if defined(__linux__)
    while (got < sizeof b) {
        ssize_t r = getrandom(b + got, sizeof b - got, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) abort();  // no randomness: never hand out a guessable token
        got += size_t(r);
    }
#else
    arc4random_buf(b, sizeof b);
#endif
    static const char hex[] = "0123456789abcdef";
    std::string s;
    for (uint8_t x : b) {
        s += hex[x >> 4];
        s += hex[x & 15];
    }
    return s;
}

// ---- host-shareable memory --------------------------------------------

#if H9_SHARE_VULKAN

VkFormat vkFormat(WGPUTextureFormat f) {
    switch (f) {
        case WGPUTextureFormat_RGBA8Unorm: return VK_FORMAT_R8G8B8A8_UNORM;
        case WGPUTextureFormat_BGRA8Unorm: return VK_FORMAT_B8G8R8A8_UNORM;
        default: return VK_FORMAT_UNDEFINED;
    }
}

// Allocates s's memory as an exportable VkImage's on dev's physical
// device, and keeps the opaque FD. The VkDevice, image, and memory are
// gone when it returns: the FD keeps the memory, and each connection
// imports it on its own device.
bool allocate(WGPUDevice dev, Shared* s, char* err, size_t nerr) {
    VkInstance inst = dawn::native::vulkan::GetInstance(dev);
    auto ip = [&](const char* n) { return dawn::native::vulkan::GetInstanceProcAddr(dev, n); };
#define IFN(name) auto name = reinterpret_cast<PFN_##name>(ip(#name))
    IFN(vkEnumeratePhysicalDevices);
    IFN(vkGetPhysicalDeviceProperties);
    IFN(vkGetPhysicalDeviceMemoryProperties);
    IFN(vkGetPhysicalDeviceQueueFamilyProperties);
    IFN(vkCreateDevice);
    IFN(vkGetDeviceProcAddr);
#undef IFN
    if (vkEnumeratePhysicalDevices == nullptr || vkCreateDevice == nullptr || vkGetDeviceProcAddr == nullptr) {
        seterr(err, nerr, "no Vulkan entry points");
        return false;
    }

    // The physical device Dawn picked: the one with the adapter's IDs.
    WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
    P().deviceGetAdapterInfo(dev, &info);
    uint32_t vendor = info.vendorID, device = info.deviceID;
    P().adapterInfoFreeMembers(info);
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(inst, &n, nullptr);
    std::vector<VkPhysicalDevice> pds(n);
    vkEnumeratePhysicalDevices(inst, &n, pds.data());
    VkPhysicalDevice pd = VK_NULL_HANDLE;
    for (VkPhysicalDevice p : pds) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(p, &props);
        if (props.vendorID == vendor && props.deviceID == device) {
            pd = p;
            break;
        }
    }
    if (pd == VK_NULL_HANDLE) {
        seterr(err, nerr, "the adapter's Vulkan device wasn't found");
        return false;
    }

    uint32_t nq = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, nullptr);
    float prio = 1;
    VkDeviceQueueCreateInfo q{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
    q.queueFamilyIndex = 0;
    q.queueCount = 1;
    q.pQueuePriorities = &prio;
    const char* exts[] = {"VK_KHR_external_memory", "VK_KHR_external_memory_fd", "VK_KHR_dedicated_allocation",
                          "VK_KHR_get_memory_requirements2"};
    VkDeviceCreateInfo dci{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
    dci.queueCreateInfoCount = nq > 0 ? 1 : 0;
    dci.pQueueCreateInfos = &q;
    dci.enabledExtensionCount = 4;
    dci.ppEnabledExtensionNames = exts;
    VkDevice vd;
    if (VkResult r = vkCreateDevice(pd, &dci, nullptr, &vd); r != VK_SUCCESS) {
        seterr(err, nerr, "can't share textures on this GPU: vkCreateDevice with external memory failed (%d)", int(r));
        return false;
    }
    auto dp = [&](const char* nm) { return vkGetDeviceProcAddr(vd, nm); };
#define DFN(name) auto name = reinterpret_cast<PFN_##name>(dp(#name))
    DFN(vkDestroyDevice);
    DFN(vkCreateImage);
    DFN(vkDestroyImage);
    DFN(vkGetImageMemoryRequirements);
    DFN(vkAllocateMemory);
    DFN(vkFreeMemory);
    DFN(vkBindImageMemory);
    DFN(vkGetMemoryFdKHR);
#undef DFN

    s->ext = VkExternalMemoryImageCreateInfo{VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO};
    s->ext.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;
    s->ici = VkImageCreateInfo{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    s->ici.pNext = &s->ext;
    // Mutable, as Dawn wants for the format's sRGB views.
    s->ici.flags = VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT;
    s->ici.imageType = VK_IMAGE_TYPE_2D;
    s->ici.format = vkFormat(s->format);
    s->ici.extent = {s->w, s->h, 1};
    s->ici.mipLevels = 1;
    s->ici.arrayLayers = 1;
    s->ici.samples = VK_SAMPLE_COUNT_1_BIT;
    s->ici.tiling = VK_IMAGE_TILING_OPTIMAL;
    s->ici.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                   VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    s->ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    s->ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    bool ok = false;
    VkImage img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    do {
        if (VkResult r = vkCreateImage(vd, &s->ici, nullptr, &img); r != VK_SUCCESS) {
            seterr(err, nerr, "vkCreateImage failed (%d)", int(r));
            break;
        }
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(vd, img, &req);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        uint32_t type = UINT32_MAX;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)) {
                type = i;
                break;
            }
        }
        if (type == UINT32_MAX) {
            seterr(err, nerr, "no device-local memory type for a shared texture");
            break;
        }
        VkMemoryDedicatedAllocateInfo ded{VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO};
        ded.image = img;
        VkExportMemoryAllocateInfo exp{VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO};
        exp.pNext = &ded;
        exp.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;
        VkMemoryAllocateInfo mai{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
        mai.pNext = &exp;
        mai.allocationSize = req.size;
        mai.memoryTypeIndex = type;
        if (VkResult r = vkAllocateMemory(vd, &mai, nullptr, &mem); r != VK_SUCCESS) {
            seterr(err, nerr, "can't allocate shareable memory (%d)", int(r));
            break;
        }
        vkBindImageMemory(vd, img, mem, 0);
        VkMemoryGetFdInfoKHR gfi{VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR};
        gfi.memory = mem;
        gfi.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;
        int fd = -1;
        if (vkGetMemoryFdKHR == nullptr || vkGetMemoryFdKHR(vd, &gfi, &fd) != VK_SUCCESS || fd < 0) {
            seterr(err, nerr, "can't export the shareable memory");
            break;
        }
        s->memFd = fd;
        s->memType = type;
        s->size = req.size;
        ok = true;
    } while (false);
    if (img != VK_NULL_HANDLE) vkDestroyImage(vd, img, nullptr);
    if (mem != VK_NULL_HANDLE) vkFreeMemory(vd, mem, nullptr);
    vkDestroyDevice(vd, nullptr);
    return ok;
}

WGPUSharedTextureMemory importMemory(WGPUDevice dev, Shared* s) {
    WGPUSharedTextureMemoryOpaqueFDDescriptor fd = WGPU_SHARED_TEXTURE_MEMORY_OPAQUE_FD_DESCRIPTOR_INIT;
    fd.vkImageCreateInfo = &s->ici;
    fd.memoryFD = s->memFd;  // Dawn duplicates it
    fd.memoryTypeIndex = s->memType;
    fd.allocationSize = s->size;
    fd.dedicatedAllocation = true;
    WGPUSharedTextureMemoryDescriptor d = WGPU_SHARED_TEXTURE_MEMORY_DESCRIPTOR_INIT;
    d.nextInChain = &fd.chain;
    return P().deviceImportSharedTextureMemory(dev, &d);
}

void freeMemory(Shared* s) {
    if (s->memFd >= 0) close(s->memFd);
    s->memFd = -1;
}

#elif H9_SHARE_METAL

// Makes s's memory, an IOSurface of s's size and format. Each connection
// imports the same surface; Dawn retains it for its own.
bool allocate(WGPUDevice, Shared* s, char* err, size_t nerr) {
    // kCVPixelFormatType_32RGBA and _32BGRA, the formats Dawn maps to
    // rgba8unorm and bgra8unorm.
    int32_t w = int32_t(s->w), h = int32_t(s->h), bpe = 4;
    int32_t fourcc = s->format == WGPUTextureFormat_RGBA8Unorm ? 0x52474241 : 0x42475241;  // 'RGBA', 'BGRA'
    CFNumberRef vals[] = {CFNumberCreate(nullptr, kCFNumberSInt32Type, &w), CFNumberCreate(nullptr, kCFNumberSInt32Type, &h),
                          CFNumberCreate(nullptr, kCFNumberSInt32Type, &bpe),
                          CFNumberCreate(nullptr, kCFNumberSInt32Type, &fourcc)};
    const void* keys[] = {kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfacePixelFormat};
    CFDictionaryRef d = CFDictionaryCreate(nullptr, keys, reinterpret_cast<const void**>(vals), 4,
                                           &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    for (CFNumberRef v : vals) CFRelease(v);
    s->surface = IOSurfaceCreate(d);
    CFRelease(d);
    if (s->surface == nullptr) {
        seterr(err, nerr, "can't make an IOSurface for a shared texture");
        return false;
    }
    return true;
}

WGPUSharedTextureMemory importMemory(WGPUDevice dev, Shared* s) {
    WGPUSharedTextureMemoryIOSurfaceDescriptor io = WGPU_SHARED_TEXTURE_MEMORY_IO_SURFACE_DESCRIPTOR_INIT;
    io.ioSurface = static_cast<void*>(s->surface);
    io.allowStorageBinding = false;
    WGPUSharedTextureMemoryDescriptor d = WGPU_SHARED_TEXTURE_MEMORY_DESCRIPTOR_INIT;
    d.nextInChain = &io.chain;
    return P().deviceImportSharedTextureMemory(dev, &d);
}

void freeMemory(Shared* s) {
    if (s->surface != nullptr) CFRelease(s->surface);
    s->surface = nullptr;
}

#else

bool allocate(WGPUDevice, Shared*, char* err, size_t nerr) {
    seterr(err, nerr, "sharing textures isn't built for this host yet");
    return false;
}
WGPUSharedTextureMemory importMemory(WGPUDevice, Shared*) { return nullptr; }
void freeMemory(Shared*) {}

#endif

// ---- access ---------------------------------------------------------------

// Begins e's access, waiting on the GPU for the last end's fence.
bool begin(Entry* e, char* err, size_t nerr) {
    Shared* s = e->s;
    WGPUSharedFence fence = nullptr;
#if H9_SHARE_METAL
    if (s->event != nullptr) {
        WGPUSharedFenceDescriptor fd = WGPU_SHARED_FENCE_DESCRIPTOR_INIT;
        WGPUSharedFenceMTLSharedEventDescriptor ev = WGPU_SHARED_FENCE_MTL_SHARED_EVENT_DESCRIPTOR_INIT;
        ev.sharedEvent = const_cast<void*>(s->event);
        fd.nextInChain = &ev.chain;
        fence = P().deviceImportSharedFence(e->dev, &fd);  // retains it
    }
#endif
    if (s->fenceFd >= 0) {
        WGPUSharedFenceDescriptor fd = WGPU_SHARED_FENCE_DESCRIPTOR_INIT;
        WGPUSharedFenceSyncFDDescriptor sync = WGPU_SHARED_FENCE_SYNC_FD_DESCRIPTOR_INIT;
        WGPUSharedFenceVkSemaphoreOpaqueFDDescriptor sem = WGPU_SHARED_FENCE_VK_SEMAPHORE_OPAQUE_FD_DESCRIPTOR_INIT;
        if (s->fenceType == WGPUSharedFenceType_SyncFD) {
            sync.handle = s->fenceFd;
            fd.nextInChain = &sync.chain;
        } else {
            sem.handle = s->fenceFd;
            fd.nextInChain = &sem.chain;
        }
        fence = P().deviceImportSharedFence(e->dev, &fd);  // duplicates it
        // A binary semaphore's signal is consumed by its one wait.
        close(s->fenceFd);
        s->fenceFd = -1;
    }
    WGPUSharedTextureMemoryBeginAccessDescriptor d = WGPU_SHARED_TEXTURE_MEMORY_BEGIN_ACCESS_DESCRIPTOR_INIT;
#if H9_SHARE_VULKAN
    // Metal's BeginAccess takes no chained state.
    WGPUSharedTextureMemoryVkImageLayoutBeginState layout = WGPU_SHARED_TEXTURE_MEMORY_VK_IMAGE_LAYOUT_BEGIN_STATE_INIT;
    layout.oldLayout = s->oldLayout;
    layout.newLayout = s->newLayout;
    d.nextInChain = &layout.chain;
#endif
    d.initialized = s->initialized;
    uint64_t value = s->fenceValue;
    if (fence != nullptr) {
        d.fenceCount = 1;
        d.fences = &fence;
        d.signaledValueCount = 1;
        d.signaledValues = &value;
    }
    WGPUStatus st = P().sharedTextureMemoryBeginAccess(e->stm, e->tex, &d);
    if (fence != nullptr) P().sharedFenceRelease(fence);
    if (st != WGPUStatus_Success) {
        seterr(err, nerr, "BeginAccess failed");
        return false;
    }
    e->access = true;
    s->holder = e;
    return true;
}

// Ends e's access after the work submitted before it, and keeps the fence
// for the next begin.
bool end(Entry* e, char* err, size_t nerr) {
    Shared* s = e->s;
    WGPUSharedTextureMemoryEndAccessState st = WGPU_SHARED_TEXTURE_MEMORY_END_ACCESS_STATE_INIT;
#if H9_SHARE_VULKAN
    WGPUSharedTextureMemoryVkImageLayoutEndState layout = WGPU_SHARED_TEXTURE_MEMORY_VK_IMAGE_LAYOUT_END_STATE_INIT;
    st.nextInChain = &layout.chain;
#endif
    WGPUStatus rc = P().sharedTextureMemoryEndAccess(e->stm, e->tex, &st);
    e->access = false;
    if (s->holder == e) s->holder = nullptr;
    gcv.notify_all();
    if (rc != WGPUStatus_Success) {
        seterr(err, nerr, "EndAccess failed (does the driver export semaphores?)");
        return false;
    }
    s->initialized = st.initialized;
#if H9_SHARE_VULKAN
    s->oldLayout = layout.oldLayout;
    s->newLayout = layout.newLayout;
#endif
    if (s->fenceFd >= 0) close(s->fenceFd);
    s->fenceFd = -1;
#if H9_SHARE_METAL
    // The event is the device's timeline; the value is where this end is.
    s->fenceValue = st.fenceCount > 0 && st.signaledValues != nullptr ? st.signaledValues[0] : 0;
#else
    s->fenceValue = 1;  // a binary semaphore
#endif
#if H9_SHARE_METAL
    if (s->event != nullptr) CFRelease(s->event);
    s->event = nullptr;
    if (st.fenceCount > 0) {
        WGPUSharedFenceExportInfo info = WGPU_SHARED_FENCE_EXPORT_INFO_INIT;
        WGPUSharedFenceMTLSharedEventExportInfo ev = WGPU_SHARED_FENCE_MTL_SHARED_EVENT_EXPORT_INFO_INIT;
        info.nextInChain = &ev.chain;
        P().sharedFenceExportInfo(st.fences[0], &info);
        s->fenceType = info.type;
        // The fence owns its event: kept past the fence for the next begin.
        if (ev.sharedEvent != nullptr) s->event = CFRetain(ev.sharedEvent);
    }
#else
    if (st.fenceCount > 0) {
        WGPUSharedFenceExportInfo info = WGPU_SHARED_FENCE_EXPORT_INFO_INIT;
        P().sharedFenceExportInfo(st.fences[0], &info);
        WGPUSharedFenceSyncFDExportInfo sync = WGPU_SHARED_FENCE_SYNC_FD_EXPORT_INFO_INIT;
        WGPUSharedFenceVkSemaphoreOpaqueFDExportInfo sem = WGPU_SHARED_FENCE_VK_SEMAPHORE_OPAQUE_FD_EXPORT_INFO_INIT;
        s->fenceType = info.type;
        info.nextInChain = info.type == WGPUSharedFenceType_SyncFD ? &sync.chain : &sem.chain;
        P().sharedFenceExportInfo(st.fences[0], &info);
        int h = info.type == WGPUSharedFenceType_SyncFD ? sync.handle : sem.handle;
        if (h >= 0) s->fenceFd = fcntl(h, F_DUPFD_CLOEXEC, 0);  // the fence owns h
    }
#endif
    P().sharedTextureMemoryEndAccessStateFreeMembers(st);
    return true;
}

// Drops e: ends its access if it has it, so another connection can begin,
// and frees the memory with the last entry. Under gmu.
void drop(Entry* e) {
    char err[128];
    if (e->access) end(e, err, sizeof err);
    Shared* s = e->s;
    if (e->stm != nullptr) P().sharedTextureMemoryRelease(e->stm);
    gByTex.erase(e->tex);
    std::erase(s->entries, e);
    if (s->holder == e) s->holder = nullptr;
    gcv.notify_all();
    if (--s->refs == 0) {
        if (s->payer != nullptr) s->payer->charge(-s->bytes);
        gTokens.erase(s->token);
        if (s->fenceFd >= 0) close(s->fenceFd);
#if H9_SHARE_METAL
        if (s->event != nullptr) CFRelease(s->event);
#endif
        freeMemory(s);
        delete s;
    }
    delete e;
}

// Makes an entry for s on c: the texture from the shared memory, injected
// behind the client's reserved handle. Under gmu.
Entry* attach(h9gpu_conn* c, Shared* s, uint32_t id, uint32_t gen, uint32_t did, uint32_t dgen, char* err,
              size_t nerr) {
    auto& mine = gConns[c];
    if (mine.count(key(id, gen))) {
        seterr(err, nerr, "texture %u %u is already shared", id, gen);
        return nullptr;
    }
    WGPUDevice dev = c->server->GetDevice(did, dgen);
    if (dev == nullptr) {
        seterr(err, nerr, "no device %u %u", did, dgen);
        return nullptr;
    }
    WGPUSharedTextureMemory stm = importMemory(dev, s);
    if (stm == nullptr) {
        seterr(err, nerr, "importing the shared memory failed");
        return nullptr;
    }
    // With its sRGB twin as a view format, as Vulkan programs view a
    // dmabuf's image either way (gpu-dmabuf). The usages are the memory's.
    WGPUSharedTextureMemoryProperties props = WGPU_SHARED_TEXTURE_MEMORY_PROPERTIES_INIT;
    P().sharedTextureMemoryGetProperties(stm, &props);
    WGPUTextureFormat srgb = s->format == WGPUTextureFormat_BGRA8Unorm ? WGPUTextureFormat_BGRA8UnormSrgb
                                                                       : WGPUTextureFormat_RGBA8UnormSrgb;
    WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
    td.usage = props.usage;
    td.size = props.size;
    td.format = props.format;
    td.viewFormatCount = 1;
    td.viewFormats = &srgb;
    WGPUTexture tex = P().sharedTextureMemoryCreateTexture(stm, &td);
    if (tex == nullptr) {
        P().sharedTextureMemoryRelease(stm);
        seterr(err, nerr, "making a texture from the shared memory failed");
        return nullptr;
    }
    // Tracked, so the hook below hears of the wire's last release; the
    // exporter's is charged (export, below), an importer's isn't.
    c->track(tex, 0);
    dawn::wire::Handle h{id, gen}, dh{did, dgen};
    if (!c->server->InjectTexture(tex, h, dh)) {
        c->release(tex);
        P().textureRelease(tex);
        P().sharedTextureMemoryRelease(stm);
        seterr(err, nerr, "the handle %u %u isn't a reserved texture", id, gen);
        return nullptr;
    }
    auto* e = new Entry{s, c, dev, stm, tex, false};
    s->refs++;
    s->entries.push_back(e);
    mine[key(id, gen)] = e;
    gByTex[tex] = e;
    // The wire's reference is the texture's only one now.
    c->release(tex);
    P().textureRelease(tex);
    return e;
}

Entry* find(h9gpu_conn* c, const char* id, const char* gen, char* err, size_t nerr) {
    uint32_t i, g;
    if (!parseU32(id, &i) || !parseU32(gen, &g)) {
        seterr(err, nerr, "bad texture handle");
        return nullptr;
    }
    auto& mine = gConns[c];
    auto it = mine.find(key(i, g));
    if (it == mine.end()) {
        seterr(err, nerr, "texture %u %u isn't shared", i, g);
        return nullptr;
    }
    return it->second;
}

int doExport(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    uint32_t id, gen, did, dgen, w, h;
    if (argc != 8 || !parseU32(argv[1], &id) || !parseU32(argv[2], &gen) || !parseU32(argv[3], &did) ||
        !parseU32(argv[4], &dgen) || !parseU32(argv[5], &w) || !parseU32(argv[6], &h)) {
        seterr(err, nerr, "usage: export ID GEN DEVICE DEVGEN W H FORMAT");
        return -1;
    }
    WGPUTextureFormat f;
    if (strcmp(argv[7], "rgba8unorm") == 0)
        f = WGPUTextureFormat_RGBA8Unorm;
    else if (strcmp(argv[7], "bgra8unorm") == 0)
        f = WGPUTextureFormat_BGRA8Unorm;
    else {
        seterr(err, nerr, "format %s can't be shared (rgba8unorm or bgra8unorm)", argv[7]);
        return -1;
    }
    if (w == 0 || h == 0 || w > 16384 || h > 16384) {
        seterr(err, nerr, "bad size %ux%u", w, h);
        return -1;
    }
    WGPUDevice dev = c->server->GetDevice(did, dgen);
    if (dev == nullptr) {
        seterr(err, nerr, "no device %u %u", did, dgen);
        return -1;
    }
#if H9_SHARE_METAL
    if (!P().deviceHasFeature(dev, WGPUFeatureName_SharedTextureMemoryIOSurface) ||
        !P().deviceHasFeature(dev, WGPUFeatureName_SharedFenceMTLSharedEvent)) {
        seterr(err, nerr, "this GPU can't share textures (it needs IOSurface textures and MTLSharedEvent)");
        return -1;
    }
#else
    if (!P().deviceHasFeature(dev, WGPUFeatureName_SharedTextureMemoryOpaqueFD) ||
        !(P().deviceHasFeature(dev, WGPUFeatureName_SharedFenceVkSemaphoreOpaqueFD) ||
          P().deviceHasFeature(dev, WGPUFeatureName_SharedFenceSyncFD))) {
        seterr(err, nerr, "this GPU can't share textures (it needs external memory and semaphore FDs)");
        return -1;
    }
#endif
    int64_t bytes = int64_t(w) * h * 4;
    if (!c->charge(bytes)) {
        seterr(err, nerr, "the shared texture is over --gpu-memory");
        return -1;
    }
    auto* s = new Shared;
    s->machine = c->cfg.machine;
    s->w = w;
    s->h = h;
    s->format = f;
    if (!allocate(dev, s, err, nerr)) {
        c->charge(-bytes);
        delete s;
        return -1;
    }
    Entry* e = attach(c, s, id, gen, did, dgen, err, nerr);
    if (e == nullptr) {
        c->charge(-bytes);
        freeMemory(s);
        delete s;
        return -1;
    }
    s->payer = c;
    s->bytes = bytes;
    do s->token = newToken();
    while (gTokens.count(s->token));
    gTokens[s->token] = s;
    // Made in use by the exporter.
    if (!begin(e, err, nerr)) return -1;
    c->reply = s->token;
    return 0;
}

int doImport(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    uint32_t id, gen, did, dgen;
    if (argc != 6 || !parseU32(argv[2], &id) || !parseU32(argv[3], &gen) || !parseU32(argv[4], &did) ||
        !parseU32(argv[5], &dgen)) {
        seterr(err, nerr, "usage: import TOKEN ID GEN DEVICE DEVGEN");
        return -1;
    }
    auto it = gTokens.find(argv[1]);
    // Another machine's token is as good as a wrong one.
    if (it == gTokens.end() || it->second->machine != c->cfg.machine) {
        seterr(err, nerr, "no such token");
        return -1;
    }
    return attach(c, it->second, id, gen, did, dgen, err, nerr) != nullptr ? 0 : -1;
}

}  // namespace

int h9gpu_dawn_sharing_ctl(h9gpu_conn* c, int argc, const char* const* argv, char* err, size_t nerr) {
    if (argc < 1) return H9GPU_EUNKNOWN;
    const char* cmd = argv[0];
    bool ours = strcmp(cmd, "export") == 0 || strcmp(cmd, "import") == 0 || strcmp(cmd, "begin") == 0 ||
                strcmp(cmd, "trybegin") == 0 || strcmp(cmd, "end") == 0;
    if (!ours) return H9GPU_EUNKNOWN;
    std::unique_lock<std::recursive_mutex> l(gmu);
    if (strcmp(cmd, "export") == 0) return doExport(c, argc, argv, err, nerr);
    if (strcmp(cmd, "import") == 0) return doImport(c, argc, argv, err, nerr);
    if (argc != 3) {
        seterr(err, nerr, "usage: %s ID GEN", cmd);
        return -1;
    }
    Entry* e = find(c, argv[1], argv[2], err, nerr);
    if (e == nullptr) return -1;
    if (strcmp(cmd, "end") == 0) {
        if (!e->access) {
            seterr(err, nerr, "texture has no access to end");
            return -1;
        }
        return end(e, err, nerr) ? 0 : -1;
    }
    if (e->access) return 0;
    if (strcmp(cmd, "trybegin") == 0 && e->s->holder != nullptr) {
        seterr(err, nerr, "in use");
        return -1;
    }
    // Another connection has it: wait for its end, which comes on its own
    // kproc. A program handing a buffer on (a dmabuf, gpu-dmabuf) writes
    // its end and passes the buffer at once, so the next user's begin can
    // reach h9 first. This waits on the CPU, on this connection's kproc
    // only, and gives up after a while, as a program that never ends its
    // access would otherwise hang the other.
    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (e->s->holder != nullptr) {
        if (gcv.wait_until(l, deadline) == std::cv_status::timeout && e->s->holder != nullptr) {
            seterr(err, nerr, "in use");
            return -1;
        }
        e = find(c, argv[1], argv[2], err, nerr);  // it may have gone meanwhile
        if (e == nullptr) return -1;
        if (e->access) return 0;
    }
    return begin(e, err, nerr) ? 0 : -1;
}

void h9gpu_dawn_sharing_features(WGPUAdapter a, std::vector<WGPUFeatureName>& out) {
#if H9_SHARE_METAL
    const WGPUFeatureName mem[] = {WGPUFeatureName_SharedTextureMemoryIOSurface};
    const WGPUFeatureName fences[] = {WGPUFeatureName_SharedFenceMTLSharedEvent};
#else
    const WGPUFeatureName mem[] = {WGPUFeatureName_SharedTextureMemoryOpaqueFD};
    const WGPUFeatureName fences[] = {WGPUFeatureName_SharedFenceVkSemaphoreOpaqueFD, WGPUFeatureName_SharedFenceSyncFD};
#endif
    for (WGPUFeatureName f : mem)
        if (P().adapterHasFeature(a, f)) out.push_back(f);
    for (WGPUFeatureName f : fences)
        if (P().adapterHasFeature(a, f)) out.push_back(f);
}

void h9gpu_dawn_sharing_released(h9gpu_conn* c, void* obj) {
    std::lock_guard<std::recursive_mutex> l(gmu);
    auto it = gByTex.find(obj);
    if (it == gByTex.end() || it->second->c != c) return;
    Entry* e = it->second;
    auto& mine = gConns[c];
    for (auto m = mine.begin(); m != mine.end(); ++m)
        if (m->second == e) {
            mine.erase(m);
            break;
        }
    drop(e);
}

void h9gpu_dawn_sharing_free(h9gpu_conn* c) {
    std::lock_guard<std::recursive_mutex> l(gmu);
    auto it = gConns.find(c);
    if (it == gConns.end()) return;
    for (auto& [k, e] : it->second) drop(e);
    gConns.erase(it);
    // Memory c paid for that other connections still have: theirs now.
    // The machine's total doesn't change, so the charge can't fail.
    for (auto& [t, sh] : gTokens) {
        if (sh->payer != c || sh->entries.empty()) continue;
        h9gpu_conn* to = sh->entries.front()->c;
        c->charge(-sh->bytes);
        to->charge(sh->bytes);
        sh->payer = to;
    }
}
