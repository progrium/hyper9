// Runs a compute shader over a storage buffer and reads the result back:
// design/gpu-device.md's "a Linux WebGPU program runs a compute shader and
// reads the result".
#include "gpu.h"

enum { N = 4096 };

static const char* shader =
	"@group(0) @binding(0) var<storage, read_write> data: array<u32>;\n"
	"@compute @workgroup_size(64)\n"
	"fn main(@builtin(global_invocation_id) id: vec3u) {\n"
	"  let i = id.x;\n"
	"  data[i] = data[i] * data[i] + 7u;\n"
	"}\n";

int main(void) {
	WGPUDevice dev = setup("compute");
	WGPUQueue q = wgpuDeviceGetQueue(dev);

	WGPUShaderSourceWGSL wgsl = WGPU_SHADER_SOURCE_WGSL_INIT;
	wgsl.code = sv(shader);
	WGPUShaderModuleDescriptor sd = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
	sd.nextInChain = &wgsl.chain;
	WGPUShaderModule mod = wgpuDeviceCreateShaderModule(dev, &sd);

	WGPUComputePipelineDescriptor pd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
	pd.compute.module = mod;
	pd.compute.entryPoint = sv("main");
	WGPUComputePipeline pipe = wgpuDeviceCreateComputePipeline(dev, &pd);

	WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
	bd.usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc | WGPUBufferUsage_CopyDst;
	bd.size = N * 4;
	WGPUBuffer data = wgpuDeviceCreateBuffer(dev, &bd);
	bd.usage = WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst;
	WGPUBuffer out = wgpuDeviceCreateBuffer(dev, &bd);

	static unsigned in[N];
	for (unsigned i = 0; i < N; i++) in[i] = i;
	wgpuQueueWriteBuffer(q, data, 0, in, sizeof in);

	WGPUBindGroupEntry be = WGPU_BIND_GROUP_ENTRY_INIT;
	be.binding = 0;
	be.buffer = data;
	be.size = N * 4;
	WGPUBindGroupDescriptor bgd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
	bgd.layout = wgpuComputePipelineGetBindGroupLayout(pipe, 0);
	bgd.entryCount = 1;
	bgd.entries = &be;
	WGPUBindGroup bg = wgpuDeviceCreateBindGroup(dev, &bgd);

	WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(dev, NULL);
	WGPUComputePassEncoder pass = wgpuCommandEncoderBeginComputePass(enc, NULL);
	wgpuComputePassEncoderSetPipeline(pass, pipe);
	wgpuComputePassEncoderSetBindGroup(pass, 0, bg, 0, NULL);
	wgpuComputePassEncoderDispatchWorkgroups(pass, N / 64, 1, 1);
	wgpuComputePassEncoderEnd(pass);
	wgpuCommandEncoderCopyBufferToBuffer(enc, data, 0, out, 0, N * 4);
	WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
	wgpuQueueSubmit(q, 1, &cmd);

	const unsigned* r = mapRead(out, N * 4);
	for (unsigned i = 0; i < N; i++)
		if (r[i] != i * i + 7u) {
			fprintf(stderr, "compute: data[%u] is %u, want %u\n", i, r[i], i * i + 7u);
			return 1;
		}
	wgpuBufferUnmap(out);
	printf("compute: ok, %d values\n", N);
	return 0;
}
