/*
 * The GPU device's backend on the web host (design/gpu-web.md):
 * src/gpu/h9gpu.h over the browser's WebGPU. The server is Dawn's wire
 * server built with Emscripten (src/gpu/web/server.cpp), which runs in
 * the machine's host Worker, where navigator.gpu is; this file hands it
 * the kernel's frames through h9-web.js's gpu imports, and takes its
 * return frames from the executor's copy of what the host Worker sent.
 *
 * Nothing here waits. A frame is sent as a request that doesn't wait;
 * return frames arrive with the host Worker's notes, and #G's kproc
 * takes them on its ticks, which it keeps running while gpu_state says
 * the connection is busy: frames sent and not yet handled, frames
 * waiting, or browser calls (a MapAsync, an OnSubmittedWorkDone) not yet
 * called back.
 *
 * Accounting (--gpu-memory) isn't done here: the browser caps a page's
 * GPU memory itself. gpu-screen's scanout and gpu-sharing's commands
 * aren't built on the web yet, so they answer as unknown.
 */
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include "../h9gpu.h"

#define IMPORT(n) __attribute__((import_module("h9"), import_name(#n)))

/* h9-web.js's gpuImports. */
IMPORT(gpu_info) int js_gpu_info(char *p, int n);	/* an op */
IMPORT(gpu_open) int js_gpu_open(void);
IMPORT(gpu_inject) void js_gpu_inject(int id, unsigned idv, unsigned gen);
IMPORT(gpu_send) void js_gpu_send(int id, const unsigned char *p, int n);
IMPORT(gpu_take) int js_gpu_take(int id, unsigned char *p, int n);
IMPORT(gpu_state) int js_gpu_state(int id, char *why, int n);
IMPORT(gpu_close) void js_gpu_close(int id);

int h9_task_await(int);	/* src/kern/sched/web.zig */

enum {
	Busy = 1,	/* gpu_state: work outstanding */
	Lost = 2,	/* the connection is lost, with its reason */
};

struct h9gpu_conn {
	h9gpu_conn_config cfg;
	int id;
	unsigned char *buf;
	int nbuf;
	char lost[128];
};

/* gpu_info's words: the revision, the backend, and the adapter's vendor. */
static char rev[64] = "none";
static char backend[32] = "webgpu";
static char vendor[64] = "unknown";
static char why[128];
static int have;

static void
seterr(char *err, size_t nerr, const char *s)
{
	if(nerr > 0)
		snprintf(err, nerr, "%s", s);
}

int
h9gpu_init(const h9gpu_config *cfg, char *err, size_t nerr)
{
	char info[256];
	int n;

	(void)cfg;
	if(!have){
		n = h9_task_await(js_gpu_info(info, sizeof info - 1));
		if(n < 0){
			snprintf(why, sizeof why, "%s", n == -2 ? "this page has no GPU server (gpu/h9gpu-server.mjs)" : "this browser has no WebGPU adapter");
			seterr(err, nerr, why);
			return -1;
		}
		info[n] = 0;
		if(sscanf(info, "%63s %31s %63s", rev, backend, vendor) < 2){
			seterr(err, nerr, "gpu: bad info from the page");
			return -1;
		}
		have = 1;
	}
	return 0;
}

const char *
h9gpu_revision(void)
{
	return rev;
}

const char *
h9gpu_backend(void)
{
	return backend;
}

h9gpu_conn *
h9gpu_conn_new(const h9gpu_conn_config *cfg, char *err, size_t nerr)
{
	h9gpu_conn *c;

	if(!have){
		seterr(err, nerr, why[0] ? why : "gpu: not initialized");
		return NULL;
	}
	c = calloc(1, sizeof *c);
	if(c == NULL){
		seterr(err, nerr, "out of memory");
		return NULL;
	}
	c->cfg = *cfg;
	c->id = js_gpu_open();
	return c;
}

int
h9gpu_conn_inject(h9gpu_conn *c, uint32_t id, uint32_t gen, char *err, size_t nerr)
{
	(void)err;
	(void)nerr;
	js_gpu_inject(c->id, id, gen);
	return 0;
}

int
h9gpu_conn_handle(h9gpu_conn *c, const uint8_t *frame, size_t len, char *err, size_t nerr)
{
	if(c->lost[0]){
		seterr(err, nerr, c->lost);
		return -1;
	}
	js_gpu_send(c->id, frame, (int)len);
	return 0;
}

int
h9gpu_conn_ctl(h9gpu_conn *c, int argc, const char *const *argv, char *err, size_t nerr)
{
	(void)c;
	(void)argc;
	(void)argv;
	(void)err;
	(void)nerr;
	return H9GPU_EUNKNOWN;
}

size_t
h9gpu_conn_reply(h9gpu_conn *c, char *buf, size_t n)
{
	(void)c;
	(void)buf;
	(void)n;
	return 0;
}

int
h9gpu_conn_tick(h9gpu_conn *c)
{
	int n, st;

	for(;;){
		n = js_gpu_take(c->id, c->buf, c->nbuf);
		if(n == 0)
			break;
		if(n < 0){
			/* -n is the next frame's length: grow and take it. */
			free(c->buf);
			c->nbuf = -n < 64*1024 ? 64*1024 : -n;
			c->buf = malloc(c->nbuf);
			if(c->buf == NULL){
				c->nbuf = 0;
				snprintf(c->lost, sizeof c->lost, "out of memory for a frame");
				return 0;
			}
			continue;
		}
		if(c->cfg.out != NULL)
			c->cfg.out(c->cfg.ctx, c->buf, n);
	}
	st = js_gpu_state(c->id, c->lost[0] ? NULL : c->lost, c->lost[0] ? 0 : sizeof c->lost - 1);
	return (st & Busy) && !(st & Lost);
}

int
h9gpu_conn_scanout(h9gpu_conn *c, int claim, char *err, size_t nerr)
{
	(void)c;
	if(claim)
		seterr(err, nerr, "scanout isn't built on the web host");
	return claim ? -1 : 0;
}

int
h9gpu_conn_adapter(h9gpu_conn *c, char *buf, size_t n)
{
	int len;

	(void)c;
	if(buf == NULL || n == 0)
		return 0;
	len = snprintf(buf, n, "%s %s", backend, vendor);
	if(len < 0)
		return 0;
	return (size_t)len >= n ? (int)n - 1 : len;
}

const char *
h9gpu_conn_lost(h9gpu_conn *c)
{
	return c->lost[0] ? c->lost : NULL;
}

void
h9gpu_conn_free(h9gpu_conn *c)
{
	if(c == NULL)
		return;
	js_gpu_close(c->id);
	free(c->buf);
	free(c);
}
