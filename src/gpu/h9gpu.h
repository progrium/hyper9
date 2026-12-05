/*
 * The GPU device's backend (design/gpu-device.md): what #G
 * (src/kern/dev/gpu.zig) calls to run a connection's Dawn Wire frames.
 *
 * Two backends implement it: src/gpu/echo.c, which hands every frame
 * back unchanged and needs no Dawn, so the device's own cases run in
 * any build; and the Dawn server (-Dgpu=dawn), a WireServer per
 * connection over one Dawn instance per process.
 *
 * Threads. h9gpu_init, h9gpu_revision, and h9gpu_backend may be called
 * from any thread; #G calls h9gpu_init once, under a lock, before the
 * first connection. Every h9gpu_conn_* call for one connection is made
 * from that connection's kproc, one at a time, so a backend needs no
 * locking per connection. Different connections' kprocs run at once.
 *
 * Frames. A frame is what one Flush of Dawn's CommandSerializer holds:
 * whole commands. #G strips the 4-byte length prefix the guest writes
 * before handing a frame in, and adds one to each frame the backend
 * hands out. A frame is at most H9GPU_FRAME_MAX bytes.
 *
 * Errors. Calls that can fail return 0 or a negative number, and put a
 * reason in err (always NUL-terminated, cut to nerr).
 */
#ifndef H9GPU_H
#define H9GPU_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define H9GPU_FRAME_MAX (16u << 20)

/* Process-wide: one Dawn instance. */
typedef struct h9gpu_config {
	int low_power;	/* --gpu=low-power: the low-power adapter */
} h9gpu_config;

/* 0, or <0 with err: GpuUnavailable's reason, such as no Vulkan driver. */
int h9gpu_init(const h9gpu_config *cfg, char *err, size_t nerr);
/* The Dawn revision the backend was built from, which ctl's version
 * compares against; "echo" for the echo backend. */
const char *h9gpu_revision(void);
/* The backend's name: "echo", "metal", "vulkan", "d3d12", "null". */
const char *h9gpu_backend(void);

typedef struct h9gpu_conn h9gpu_conn;

/* One connection's settings and callbacks. The callbacks are called on
 * the connection's kproc, from inside h9gpu_conn_* calls, never later. */
typedef struct h9gpu_conn_config {
	int adapter_full;	/* the plan's adapter=full: GetInfo tells all */
	/* One whole return frame, without the length prefix; #G copies it. */
	void (*out)(void *ctx, const uint8_t *frame, size_t len);
	/* GPU memory accounting, per machine (--gpu-memory), kept by #G.
	 * A create charges delta > 0 before calling Dawn and fails as out of
	 * memory if this returns <0; a release or destroy passes delta < 0,
	 * which always succeeds. */
	int (*charge)(void *ctx, int64_t delta);
	/* A line for the connection's event file, without the newline, for
	 * later proposals (gpu-screen's scanout events). May be NULL. */
	void (*event)(void *ctx, const char *line);
	void *ctx;
	/* The same for every connection of one machine, and different for
	 * another's: gpu-sharing's tokens are good only within a machine. */
	const void *machine;
	/* Called from another thread when Dawn has finished work and its
	 * return frames are ready outside a conn call (a spontaneous
	 * callback, such as Metal's when a submit completes): #G's kproc
	 * should call h9gpu_conn_tick soon. May be NULL. */
	void (*wake)(void *ctx);
} h9gpu_conn_config;

/* A connection: a WireServer over the process's instance. NULL with err
 * on failure. */
h9gpu_conn *h9gpu_conn_new(const h9gpu_conn_config *cfg, char *err, size_t nerr);
/* ctl's `instance ID GEN`: the process's instance behind the handle the
 * client reserved with ReserveInstance. */
int h9gpu_conn_inject(h9gpu_conn *c, uint32_t id, uint32_t gen, char *err, size_t nerr);
/* One whole client frame (HandleCommands). <0 is a protocol error,
 * which ends the connection as lost with err as the reason. */
int h9gpu_conn_handle(h9gpu_conn *c, const uint8_t *frame, size_t len, char *err, size_t nerr);
/* A ctl command #G doesn't know itself, run in the connection's order:
 * after every frame written to wire before it (gpu-screen's ring, slot,
 * and present; gpu-sharing's export and import). Returns 0, <0 with err,
 * or H9GPU_EUNKNOWN for a command the backend doesn't know either. */
#define H9GPU_EUNKNOWN (-2)
int h9gpu_conn_ctl(h9gpu_conn *c, int argc, const char *const *argv, char *err, size_t nerr);
/* The reply of the ctl command that just succeeded, such as
 * gpu-sharing's export token, copied into buf (at most n bytes, not
 * NUL-terminated); 0 for none. #G returns it on the next read of ctl. */
size_t h9gpu_conn_reply(h9gpu_conn *c, char *buf, size_t n);
/* Processes the instance's events and flushes return frames. Returns 1
 * while work is outstanding (a MapAsync, OnSubmittedWorkDone, or a
 * pipeline compile), so #G calls it again on a timer, or 0 when idle. */
int h9gpu_conn_tick(h9gpu_conn *c);
/* Scanout (design/gpu-screen.md): claim 1 when the connection opens
 * N/scanout, which takes the window (or the headless screen) from devdraw;
 * claim 0 when it closes, or before h9gpu_conn_free, which gives it back.
 * A claim fails with "screen in use" when another connection holds it.
 * Once claimed, the backend emits "size W H SCALE" events, and takes
 * ring, slot, and present through h9gpu_conn_ctl, emitting "frame SEQ NS"
 * after each present reaches the screen and "lost" if the screen goes. */
int h9gpu_conn_scanout(h9gpu_conn *c, int claim, char *err, size_t nerr);
/* The adapter's line for N/status, as adapter_full allows: "BACKEND
 * VENDOR[ NAME DRIVER]". Returns its length. */
int h9gpu_conn_adapter(h9gpu_conn *c, char *buf, size_t n);
/* NULL, or why the connection's device was lost (device loss, a driver
 * reset). Once lost, #G stops handing it frames. */
const char *h9gpu_conn_lost(h9gpu_conn *c);
/* Releases the connection's device and every object on it; the memory
 * they held is given back through charge before it returns. */
void h9gpu_conn_free(h9gpu_conn *c);

#ifdef __cplusplus
}
#endif

#endif
