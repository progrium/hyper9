// Two connections share a texture (design/gpu-sharing.md): A exports it
// and renders a color, B imports it, can't begin while A has access, then
// reads A's color back after A ends. Then the texture goes back to A and
// round again, and the machine's GPU memory returns to where it started
// once both have released it. Prints "share: ok".
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

#include "gpu.h"
#include "h9gpu_client.h"

enum { W = 64, H = 64, ROW = W * 4 };

static long long memused(WGPUInstance inst) {
	char buf[1024];
	int fd = h9gpuOpen(inst, "status", O_RDONLY);
	if (fd < 0) return -1;
	ssize_t n = read(fd, buf, sizeof buf - 1);
	close(fd);
	if (n <= 0) return -1;
	buf[n] = 0;
	char* m = strstr(buf, "memory ");
	return m ? atoll(m + 7) : -1;
}

static void onDone(WGPUQueueWorkDoneStatus st, WGPUStringView msg, void* u1, void* u2) {
	(void)u1, (void)u2;
	if (st != WGPUQueueWorkDoneStatus_Success) die("waiting for the queue", msg);
}

static void sync(WGPUInstance inst, WGPUDevice dev) {
	WGPUQueueWorkDoneCallbackInfo cb = WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT;
	cb.mode = WGPUCallbackMode_WaitAnyOnly;
	cb.callback = onDone;
	instance = inst;
	wait(wgpuQueueOnSubmittedWorkDone(wgpuDeviceGetQueue(dev), cb), "the queue");
}

static void ctl(WGPUInstance inst, const char* cmd, char* reply, size_t n) {
	if (h9gpuCtl(inst, cmd, reply, n) < 0) {
		fprintf(stderr, "share: \"%s\": %s\n", cmd, strerror(errno));
		exit(1);
	}
}

static void clear(WGPUDevice dev, WGPUTexture tex, double r, double g, double b) {
	WGPUTextureView view = wgpuTextureCreateView(tex, NULL);
	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
	ca.view = view;
	ca.loadOp = WGPULoadOp_Clear;
	ca.storeOp = WGPUStoreOp_Store;
	ca.clearValue = (WGPUColor){r, g, b, 1.0};
	WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
	rp.colorAttachmentCount = 1;
	rp.colorAttachments = &ca;
	wgpuRenderPassEncoderEnd(wgpuCommandEncoderBeginRenderPass(enc, &rp));
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(wgpuDeviceGetQueue(dev), 1, &cmd);
	wgpuTextureViewRelease(view);
}

static void expect(WGPUInstance inst, WGPUDevice dev, WGPUTexture tex, const int want[4], const char* what) {
	WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
	bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
	bd.size = ROW * H;
	WGPUBuffer buf = wgpuDeviceCreateBuffer(dev, &bd);
	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
	src.texture = tex;
	WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
	dst.buffer = buf;
	dst.layout.bytesPerRow = ROW;
	dst.layout.rowsPerImage = H;
	WGPUExtent3D ext = {W, H, 1};
	wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(wgpuDeviceGetQueue(dev), 1, &cmd);
	instance = inst;
	const unsigned char* p = mapRead(buf, ROW * H);
	for (int i = 0; i < W * H; i++)
		for (int c = 0; c < 4; c++)
			if (abs(p[i * 4 + c] - want[c]) > 1) {
				fprintf(stderr, "share: %s: pixel %d is %d,%d,%d,%d, want %d,%d,%d,%d\n", what, i,
					p[i * 4], p[i * 4 + 1], p[i * 4 + 2], p[i * 4 + 3], want[0], want[1], want[2], want[3]);
				exit(1);
			}
	wgpuBufferUnmap(buf);
	wgpuBufferRelease(buf);
}

int main(void) {
	WGPUDevice da = setup("share");
	WGPUInstance ia = instance;
	WGPUDevice db = setup("share");
	WGPUInstance ib = instance;
	long long before = memused(ia);

	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst |
		WGPUTextureUsage_TextureBinding;
	td.size.width = W;
	td.size.height = H;
	td.format = WGPUTextureFormat_RGBA8Unorm;
	uint32_t ha[4], hb[4];
	char cmd[256], token[128];

	WGPUTexture ta = h9gpuReserveTexture(da, &td, ha);
	snprintf(cmd, sizeof cmd, "export %u %u %u %u %d %d rgba8unorm", ha[0], ha[1], ha[2], ha[3], W, H);
	ctl(ia, cmd, token, sizeof token);
	if (strlen(token) != 64) {
		fprintf(stderr, "share: export's token is \"%s\"\n", token);
		return 1;
	}
	WGPUTexture tb = h9gpuReserveTexture(db, &td, hb);
	snprintf(cmd, sizeof cmd, "import %s %u %u %u %u", token, hb[0], hb[1], hb[2], hb[3]);
	ctl(ib, cmd, NULL, 0);

	char beginA[64], endA[64], beginB[64], endB[64];
	snprintf(beginA, sizeof beginA, "begin %u %u", ha[0], ha[1]);
	snprintf(endA, sizeof endA, "end %u %u", ha[0], ha[1]);
	snprintf(beginB, sizeof beginB, "begin %u %u", hb[0], hb[1]);
	snprintf(endB, sizeof endB, "end %u %u", hb[0], hb[1]);

	// A has access from the export: B can't begin yet.
	if (h9gpuCtl(ib, beginB, NULL, 0) == 0) {
		fprintf(stderr, "share: B began while A had access\n");
		return 1;
	}

	clear(da, ta, 0.25, 0.5, 0.75);
	ctl(ia, endA, NULL, 0);
	ctl(ib, beginB, NULL, 0);
	const int c1[4] = {64, 128, 191, 255};
	expect(ib, db, tb, c1, "B reading A's first color");
	ctl(ib, endB, NULL, 0);

	ctl(ia, beginA, NULL, 0);
	clear(da, ta, 1.0, 0.0, 0.5);
	ctl(ia, endA, NULL, 0);
	ctl(ib, beginB, NULL, 0);
	const int c2[4] = {255, 0, 128, 255};
	expect(ib, db, tb, c2, "B reading A's second color");
	ctl(ib, endB, NULL, 0);

	long long during = memused(ia);
	wgpuTextureRelease(ta);
	wgpuTextureRelease(tb);
	// A round trip on each connection, so h9 has run the releases.
	sync(ia, da);
	sync(ib, db);
	long long after = memused(ia);
	if (before >= 0 && (during < before + W * H * 4 || after != before)) {
		fprintf(stderr, "share: GPU memory %lld before, %lld shared, %lld after\n", before, during, after);
		return 1;
	}
	printf("share: ok, %dx%d handed over twice, memory %lld -> %lld -> %lld\n", W, H, before, during, after);
	return 0;
}
