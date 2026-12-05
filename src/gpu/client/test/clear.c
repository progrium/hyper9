// Clears a texture to a color, copies it to a buffer, maps the buffer, and
// checks every pixel: design/gpu-device.md's first done criterion for a
// Linux WebGPU program through /9/dev/gpu.
#include "gpu.h"

enum { W = 64, H = 64, ROW = W * 4 };  // ROW is a multiple of 256

int main(void) {
	WGPUDevice dev = setup("clear");
	WGPUQueue q = wgpuDeviceGetQueue(dev);

	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_RenderAttachment | WGPUTextureUsage_CopySrc;
	td.size.width = W;
	td.size.height = H;
	td.format = WGPUTextureFormat_RGBA8Unorm;
	WGPUTexture tex = wgpuDeviceCreateTexture(dev, &td);
	WGPUTextureView view = wgpuTextureCreateView(tex, NULL);

	WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
	bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
	bd.size = ROW * H;
	WGPUBuffer buf = wgpuDeviceCreateBuffer(dev, &bd);

	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPURenderPassColorAttachment ca = WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT;
	ca.view = view;
	ca.loadOp = WGPULoadOp_Clear;
	ca.storeOp = WGPUStoreOp_Store;
	ca.clearValue = (WGPUColor){0.25, 0.5, 0.75, 1.0};
	WGPURenderPassDescriptor rp = WGPU_RENDER_PASS_DESCRIPTOR_INIT;
	rp.colorAttachmentCount = 1;
	rp.colorAttachments = &ca;
	WGPURenderPassEncoder pass = wgpuCommandEncoderBeginRenderPass(enc, &rp);
	wgpuRenderPassEncoderEnd(pass);

	WGPUTexelCopyTextureInfo src = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
	src.texture = tex;
	WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
	dst.buffer = buf;
	dst.layout.bytesPerRow = ROW;
	dst.layout.rowsPerImage = H;
	WGPUExtent3D ext = {W, H, 1};
	wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(q, 1, &cmd);

	const unsigned char* p = mapRead(buf, ROW * H);
	// 0.25, 0.5, and 0.75 of 255, rounded to nearest; allow one either way.
	const int want[4] = {64, 128, 191, 255};
	for (int i = 0; i < W * H; i++)
		for (int c = 0; c < 4; c++)
			if (abs(p[i * 4 + c] - want[c]) > 1) {
				fprintf(stderr, "clear: pixel %d is %d,%d,%d,%d, want %d,%d,%d,%d\n", i,
					p[i * 4], p[i * 4 + 1], p[i * 4 + 2], p[i * 4 + 3], want[0], want[1], want[2], want[3]);
				return 1;
			}
	wgpuBufferUnmap(buf);
	printf("clear: ok, %dx%d read back as %d,%d,%d,%d\n", W, H, want[0], want[1], want[2], want[3]);
	return 0;
}
