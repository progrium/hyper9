// Round trips: WriteBuffer(4 bytes), a submit of an empty command buffer,
// then OnSubmittedWorkDone and WaitAny, N times: a GPU round trip, as
// llama.cpp's wait for a token's graph is. `rt N write` leaves out the
// submit, which h9's guest library then answers without a round trip.
// `rt N read` instead copies 600 KB (llama.cpp's logits for a token) to a
// mappable buffer, submits, maps it, and reads it, N times.
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <webgpu/webgpu.h>
static WGPUAdapter ad; static WGPUDevice dev; static int done;
static void acb(WGPURequestAdapterStatus s, WGPUAdapter a, WGPUStringView m, void* u1, void* u2) { ad = a; }
static void dcb(WGPURequestDeviceStatus s, WGPUDevice d, WGPUStringView m, void* u1, void* u2) { dev = d; }
static int mapped;
static void mcb(WGPUMapAsyncStatus s, WGPUStringView m, void* u1, void* u2) { mapped = s == WGPUMapAsyncStatus_Success; }
static void wcb(WGPUQueueWorkDoneStatus s, WGPUStringView m, void* u1, void* u2) { done++; }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
int main(int argc, char** argv) {
    int n = argc > 1 ? atoi(argv[1]) : 200;
    int submit = !(argc > 2 && argv[2][0] == 'w');
    int readback = argc > 2 && argv[2][0] == 'r';
    WGPUInstanceFeatureName f = WGPUInstanceFeatureName_TimedWaitAny;
    WGPUInstanceDescriptor d = WGPU_INSTANCE_DESCRIPTOR_INIT;
    d.requiredFeatureCount = 1; d.requiredFeatures = &f;
    WGPUInstance i = wgpuCreateInstance(&d);
    WGPURequestAdapterCallbackInfo ci = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
    ci.mode = WGPUCallbackMode_WaitAnyOnly; ci.callback = acb;
    WGPUFutureWaitInfo w = {wgpuInstanceRequestAdapter(i, NULL, ci), 0};
    wgpuInstanceWaitAny(i, 1, &w, UINT64_MAX);
    WGPURequestDeviceCallbackInfo di = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
    di.mode = WGPUCallbackMode_WaitAnyOnly; di.callback = dcb;
    w.future = wgpuAdapterRequestDevice(ad, NULL, di);
    wgpuInstanceWaitAny(i, 1, &w, UINT64_MAX);
    WGPUQueue q = wgpuDeviceGetQueue(dev);
    WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
    bd.size = 256; bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst;
    WGPUBuffer b = wgpuDeviceCreateBuffer(dev, &bd);
    if (readback) {
        const size_t sz = 607744;
        WGPUBufferDescriptor sd = WGPU_BUFFER_DESCRIPTOR_INIT;
        sd.size = sz; sd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
        WGPUBuffer src = wgpuDeviceCreateBuffer(dev, &sd);
        WGPUBufferDescriptor rd = WGPU_BUFFER_DESCRIPTOR_INIT;
        rd.size = sz; rd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
        WGPUBuffer rb = wgpuDeviceCreateBuffer(dev, &rd);
        unsigned sum = 0;
        for (int pass = 0; pass < 2; pass++) {
            double t0 = now();
            for (int k = 0; k < n; k++) {
                WGPUCommandEncoder e = wgpuDeviceCreateCommandEncoder(dev, NULL);
                wgpuCommandEncoderCopyBufferToBuffer(e, src, 0, rb, 0, sz);
                WGPUCommandBuffer cb = wgpuCommandEncoderFinish(e, NULL);
                wgpuQueueSubmit(q, 1, &cb);
                wgpuCommandBufferRelease(cb);
                wgpuCommandEncoderRelease(e);
                WGPUBufferMapCallbackInfo mi = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
                mi.mode = WGPUCallbackMode_AllowSpontaneous; mi.callback = mcb;
                w.future = wgpuBufferMapAsync(rb, WGPUMapMode_Read, 0, sz, mi); w.completed = 0;
                wgpuInstanceWaitAny(i, 1, &w, 1000000000ull);
                const unsigned char* p = wgpuBufferGetConstMappedRange(rb, 0, sz);
                if (p) for (size_t j = 0; j < sz; j += 4096) sum += p[j];
                wgpuBufferUnmap(rb);
            }
            double t = now() - t0;
            if (pass) printf("%d 600 KB readbacks: %.1f us each (%u)\n", n, t / n * 1e6, sum);
        }
        return 0;
    }
    for (int pass = 0; pass < 2; pass++) {
        double t0 = now();
        for (int k = 0; k < n; k++) {
            wgpuQueueWriteBuffer(q, b, 0, &k, 4);
            if (submit) {
                WGPUCommandEncoder e = wgpuDeviceCreateCommandEncoder(dev, NULL);
                WGPUCommandBuffer cb = wgpuCommandEncoderFinish(e, NULL);
                wgpuQueueSubmit(q, 1, &cb);
                wgpuCommandBufferRelease(cb);
                wgpuCommandEncoderRelease(e);
            }
            WGPUQueueWorkDoneCallbackInfo qi = WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT;
            qi.mode = WGPUCallbackMode_AllowSpontaneous; qi.callback = wcb;
            w.future = wgpuQueueOnSubmittedWorkDone(q, qi); w.completed = 0;
            wgpuInstanceWaitAny(i, 1, &w, 1000000000ull);
        }
        double t = now() - t0;
        if (pass) printf("%d %s round trips: %.1f us each\n", n, submit ? "submit and work-done" : "write and work-done", t / n * 1e6);
    }
    return 0;
}
