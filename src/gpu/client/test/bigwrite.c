// Writes an 8 MiB texture with writeTexture, copies it to a buffer, and
// checks it: design/gpu-device.md's "a write over 1 MiB to wire is one
// frame". The client sends the texture's bytes inline, in one frame over
// 1 MiB, which h9 hands the device in pieces.
#include "gpu.h"

enum { W = 1024, H = 2048, ROW = W * 4, SIZE = ROW * H };

int main(void) {
	WGPUDevice dev = setup("bigwrite");
	WGPUQueue q = wgpuDeviceGetQueue(dev);

	WGPUTextureDescriptor td = WGPU_TEXTURE_DESCRIPTOR_INIT;
	td.usage = WGPUTextureUsage_CopyDst | WGPUTextureUsage_CopySrc;
	td.size.width = W;
	td.size.height = H;
	td.format = WGPUTextureFormat_RGBA8Uint;
	WGPUTexture tex = wgpuDeviceCreateTexture(dev, &td);

	unsigned char* px = malloc(SIZE);
	for (unsigned i = 0; i < SIZE; i++) px[i] = (unsigned char)(i * 2654435761u >> 24);
	WGPUTexelCopyTextureInfo t = WGPU_TEXEL_COPY_TEXTURE_INFO_INIT;
	t.texture = tex;
	WGPUTexelCopyBufferLayout l = WGPU_TEXEL_COPY_BUFFER_LAYOUT_INIT;
	l.bytesPerRow = ROW;
	l.rowsPerImage = H;
	WGPUExtent3D ext = {W, H, 1};
	wgpuQueueWriteTexture(q, &t, px, SIZE, &l, &ext);

	WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
	bd.usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead;
	bd.size = SIZE;
	WGPUBuffer buf = wgpuDeviceCreateBuffer(dev, &bd);
	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPUTexelCopyBufferInfo dst = WGPU_TEXEL_COPY_BUFFER_INFO_INIT;
	dst.buffer = buf;
	dst.layout = l;
	wgpuCommandEncoderCopyTextureToBuffer(enc, &t, &dst, &ext);
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(q, 1, &cmd);

	const unsigned char* r = mapRead(buf, SIZE);
	if (memcmp(r, px, SIZE) != 0) {
		for (unsigned i = 0; i < SIZE; i++)
			if (r[i] != px[i]) {
				fprintf(stderr, "bigwrite: byte %u is %d, want %d\n", i, r[i], px[i]);
				break;
			}
		return 1;
	}
	wgpuBufferUnmap(buf);
	printf("bigwrite: ok, %d bytes\n", SIZE);
	return 0;
}
