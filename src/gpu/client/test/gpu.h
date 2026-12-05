// Shared setup for libwebgpu_h9's test programs (design/gpu-device.md): an
// instance with timed waits, the adapter, and a device whose errors fail
// the program. Each program prints "NAME: ok" and exits 0, or says what
// went wrong and exits 1.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <webgpu/webgpu.h>

static const char* prog;

static void die(const char* what, WGPUStringView msg) {
	fprintf(stderr, "%s: %s: %.*s\n", prog, what, msg.data ? (int)(msg.length == WGPU_STRLEN ? strlen(msg.data) : msg.length) : 0, msg.data ? msg.data : "");
	exit(1);
}

static inline WGPUStringView sv(const char* s) {
	WGPUStringView v = {s, WGPU_STRLEN};
	return v;
}

static WGPUInstance instance;

// wait blocks until f completes, for at most 10 seconds.
static void wait(WGPUFuture f, const char* what) {
	WGPUFutureWaitInfo w = {f, 0};
	WGPUWaitStatus st = wgpuInstanceWaitAny(instance, 1, &w, 10ull * 1000 * 1000 * 1000);
	if (st != WGPUWaitStatus_Success || !w.completed) {
		fprintf(stderr, "%s: waiting for %s: status %d\n", prog, what, (int)st);
		exit(1);
	}
}

static void onAdapter(WGPURequestAdapterStatus st, WGPUAdapter a, WGPUStringView msg, void* u1, void* u2) {
	(void)u2;
	if (st != WGPURequestAdapterStatus_Success) die("requesting an adapter", msg);
	*(WGPUAdapter*)u1 = a;
}

static void onDevice(WGPURequestDeviceStatus st, WGPUDevice d, WGPUStringView msg, void* u1, void* u2) {
	(void)u2;
	if (st != WGPURequestDeviceStatus_Success) die("requesting a device", msg);
	*(WGPUDevice*)u1 = d;
}

static void onError(WGPUDevice const* d, WGPUErrorType t, WGPUStringView msg, void* u1, void* u2) {
	(void)d, (void)t, (void)u1, (void)u2;
	die("device error", msg);
}

static void onLost(WGPUDevice const* d, WGPUDeviceLostReason r, WGPUStringView msg, void* u1, void* u2) {
	(void)d, (void)u1, (void)u2;
	if (r != WGPUDeviceLostReason_Destroyed && r != WGPUDeviceLostReason_CallbackCancelled) die("device lost", msg);
}

static WGPUDevice setup(const char* name) {
	prog = name;
	WGPUInstanceFeatureName feat = WGPUInstanceFeatureName_TimedWaitAny;
	WGPUInstanceDescriptor idesc = WGPU_INSTANCE_DESCRIPTOR_INIT;
	idesc.requiredFeatureCount = 1;
	idesc.requiredFeatures = &feat;
	instance = wgpuCreateInstance(&idesc);
	if (!instance) {
		fprintf(stderr, "%s: wgpuCreateInstance failed\n", prog);
		exit(1);
	}

	WGPUAdapter adapter = NULL;
	WGPURequestAdapterCallbackInfo acb = WGPU_REQUEST_ADAPTER_CALLBACK_INFO_INIT;
	acb.mode = WGPUCallbackMode_WaitAnyOnly;
	acb.callback = onAdapter;
	acb.userdata1 = &adapter;
	wait(wgpuInstanceRequestAdapter(instance, NULL, acb), "the adapter");

	WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
	if (wgpuAdapterGetInfo(adapter, &info) == WGPUStatus_Success) {
		fprintf(stderr, "%s: adapter: backend %d, %.*s\n", prog, (int)info.backendType, (int)info.description.length, info.description.data ? info.description.data : "");
		wgpuAdapterInfoFreeMembers(info);
	}

	WGPUDevice device = NULL;
	WGPUDeviceDescriptor ddesc = WGPU_DEVICE_DESCRIPTOR_INIT;
	ddesc.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous;
	ddesc.deviceLostCallbackInfo.callback = onLost;
	ddesc.uncapturedErrorCallbackInfo.callback = onError;
	WGPURequestDeviceCallbackInfo dcb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
	dcb.mode = WGPUCallbackMode_WaitAnyOnly;
	dcb.callback = onDevice;
	dcb.userdata1 = &device;
	wait(wgpuAdapterRequestDevice(adapter, &ddesc, dcb), "the device");
	return device;
}

static void onMap(WGPUMapAsyncStatus st, WGPUStringView msg, void* u1, void* u2) {
	(void)u1, (void)u2;
	if (st != WGPUMapAsyncStatus_Success) die("mapping a buffer", msg);
}

// mapRead maps buf for reading and returns its contents.
static const void* mapRead(WGPUBuffer buf, size_t size) {
	WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
	cb.mode = WGPUCallbackMode_WaitAnyOnly;
	cb.callback = onMap;
	wait(wgpuBufferMapAsync(buf, WGPUMapMode_Read, 0, size, cb), "the mapped buffer");
	const void* p = wgpuBufferGetConstMappedRange(buf, 0, size);
	if (!p) {
		fprintf(stderr, "%s: GetConstMappedRange returned null\n", prog);
		exit(1);
	}
	return p;
}
