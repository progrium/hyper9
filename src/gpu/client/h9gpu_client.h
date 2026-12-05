/*
 * libwebgpu_h9's own calls, beside webgpu.h's (design/gpu-device.md): the
 * device's ctl commands that later proposals add (gpu-screen's ring, slot,
 * and present; gpu-sharing's export, import, begin, and end), its other
 * files, and the wire handles those commands name.
 */
#ifndef H9GPU_CLIENT_H
#define H9GPU_CLIENT_H

#include <stddef.h>
#include <stdint.h>

#include <webgpu/webgpu.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Sends the commands buffered so far, then writes cmd to the instance's
 * N/ctl, which h9 runs after them. With n > 0, reads the command's reply
 * (such as export's token) into reply, NUL-terminated. Returns 0, or -1
 * with errno; H9_GPU_DEBUG=1 prints the device's error. */
int h9gpuCtl(WGPUInstance instance, const char *cmd, char *reply, size_t n);

/* Opens the instance's N/name, such as "scanout" or "status". Returns a
 * descriptor, or -1 with errno. */
int h9gpuOpen(WGPUInstance instance, const char *name, int flags);

/* Reserves a texture on device for h9 to inject (slot, export, import),
 * and fills handle with its id and generation and its device's. */
WGPUTexture h9gpuReserveTexture(WGPUDevice device, const WGPUTextureDescriptor *desc, uint32_t handle[4]);

/* The 40-hex-digit Dawn revision the library was built from. */
const char *h9gpuClientRevision(void);

#ifdef __cplusplus
}
#endif

#endif
