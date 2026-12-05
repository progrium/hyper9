/*
 * The GPU device's echo backend (design/gpu-device.md): src/gpu/h9gpu.h
 * with no Dawn. Each frame a client writes comes back unchanged, so #G's
 * framing, queues, kproc, and ordering can be tested in any build. A few
 * frames and ctl commands, all starting "h9gpu-echo", stand in for what
 * Dawn would do, for the device's cases:
 *
 *	frame "h9gpu-echo lose REASON"	the device is lost with REASON
 *	frame "h9gpu-echo bad"		a protocol error
 *	frame "h9gpu-echo tick N"	keeps work outstanding for N ticks,
 *					then returns "h9gpu-echo ticked"
 *	ctl "echo WORDS..."		returns a frame of WORDS, in order
 *	ctl "event WORDS..."		an event line of WORDS
 *	ctl "alloc N", "free N"		charges or gives back N bytes
 *
 * and scanout (design/gpu-screen.md) as a screen of 1024x768 that shows
 * nothing: one connection at a time holds it, ring, slot, and present
 * are checked as Dawn's would be, and each present is a "frame" event.
 *
 * Built with H9GPU_NONE (-Dgpu=none), h9gpu_init fails: the device is
 * compiled in, but --gpu is refused before a guest can reach it.
 */
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdatomic.h>
#include "h9gpu.h"

struct h9gpu_conn {
	h9gpu_conn_config cfg;
	char lost[128];
	int islost;
	int ticks;
	long long held;
	/* scanout */
	int claimed;
	int ring;	/* textures in the ring, 0 for none */
	unsigned slots;	/* which have been injected */
	unsigned long long seq;
};

/* The connection holding the screen, as the presenter's claim would. */
static _Atomic(h9gpu_conn *) scanner;

static void
seterr(char *err, size_t nerr, const char *s)
{
	if (nerr == 0)
		return;
	snprintf(err, nerr, "%s", s);
}

int
h9gpu_init(const h9gpu_config *cfg, char *err, size_t nerr)
{
	(void)cfg;
#ifdef H9GPU_NONE
	seterr(err, nerr, "the GPU device isn't built into this h9");
	return -1;
#else
	(void)err;
	(void)nerr;
	return 0;
#endif
}

const char *
h9gpu_revision(void)
{
	return "echo";
}

const char *
h9gpu_backend(void)
{
	return "echo";
}

h9gpu_conn *
h9gpu_conn_new(const h9gpu_conn_config *cfg, char *err, size_t nerr)
{
	h9gpu_conn *c = calloc(1, sizeof *c);
	if (c == NULL) {
		seterr(err, nerr, "no memory");
		return NULL;
	}
	c->cfg = *cfg;
	return c;
}

int
h9gpu_conn_inject(h9gpu_conn *c, uint32_t id, uint32_t gen, char *err, size_t nerr)
{
	(void)c;
	if (id == 0) {
		seterr(err, nerr, "instance: no such handle");
		return -1;
	}
	(void)gen;
	return 0;
}

static int
isprefix(const uint8_t *f, size_t len, const char *p)
{
	size_t n = strlen(p);
	return len >= n && memcmp(f, p, n) == 0;
}

int
h9gpu_conn_handle(h9gpu_conn *c, const uint8_t *f, size_t len, char *err, size_t nerr)
{
	if (isprefix(f, len, "h9gpu-echo lose ")) {
		size_t n = len - 16;
		if (n >= sizeof c->lost)
			n = sizeof c->lost - 1;
		memcpy(c->lost, f + 16, n);
		c->lost[n] = 0;
		c->islost = 1;
		return 0;
	}
	if (isprefix(f, len, "h9gpu-echo bad")) {
		seterr(err, nerr, "malformed command");
		return -1;
	}
	if (isprefix(f, len, "h9gpu-echo tick ")) {
		char b[16];
		size_t n = len - 16 < sizeof b - 1 ? len - 16 : sizeof b - 1;
		memcpy(b, f + 16, n);
		b[n] = 0;
		c->ticks = atoi(b);
		return 0;
	}
	c->cfg.out(c->cfg.ctx, f, len);
	return 0;
}

int
h9gpu_conn_ctl(h9gpu_conn *c, int argc, const char *const *argv, char *err, size_t nerr)
{
	char buf[512];
	size_t n = 0;
	int i;

	if (argc >= 1 && (strcmp(argv[0], "echo") == 0 || strcmp(argv[0], "event") == 0)) {
		buf[0] = 0;
		for (i = 1; i < argc; i++)
			n += snprintf(buf + n, n < sizeof buf ? sizeof buf - n : 0, "%s%s", i > 1 ? " " : "", argv[i]);
		if (n >= sizeof buf)
			n = sizeof buf - 1;
		if (argv[0][1] == 'c')
			c->cfg.out(c->cfg.ctx, (const uint8_t *)buf, n);
		else if (c->cfg.event != NULL)
			c->cfg.event(c->cfg.ctx, buf);
		return 0;
	}
	if (argc == 2 && strcmp(argv[0], "alloc") == 0) {
		long long v = atoll(argv[1]);
		if (c->cfg.charge(c->cfg.ctx, v) < 0) {
			seterr(err, nerr, "out of memory");
			return -1;
		}
		c->held += v;
		return 0;
	}
	if (argc == 2 && strcmp(argv[0], "free") == 0) {
		long long v = atoll(argv[1]);
		if (v > c->held)
			v = c->held;
		c->cfg.charge(c->cfg.ctx, -v);
		c->held -= v;
		return 0;
	}
	if (argc >= 1 && (strcmp(argv[0], "ring") == 0 || strcmp(argv[0], "slot") == 0 || strcmp(argv[0], "present") == 0)) {
		if (!c->claimed) {
			seterr(err, nerr, "scanout isn't claimed");
			return -1;
		}
		if (argv[0][0] == 'r') {
			int k = argc == 5 ? atoi(argv[1]) : 0;
			if (k < 2 || k > 4 || (strcmp(argv[2], "bgra8unorm") != 0 && strcmp(argv[2], "rgba8unorm") != 0)) {
				seterr(err, nerr, "ring takes K, 2 to 4, bgra8unorm or rgba8unorm, and DEVICE GEN");
				return -1;
			}
			c->ring = k;
			c->slots = 0;
			return 0;
		}
		if (argv[0][0] == 's') {
			int i = argc == 4 ? atoi(argv[1]) : -1;
			if (i < 0 || i >= c->ring || atoi(argv[2]) == 0) {
				seterr(err, nerr, "slot takes I, in the ring, and ID GEN");
				return -1;
			}
			c->slots |= 1u << i;
			return 0;
		}
		{
			int i = argc >= 2 ? atoi(argv[1]) : -1;
			if (i < 0 || i >= c->ring || !(c->slots & (1u << i)) || (argc - 2) % 4 != 0) {
				seterr(err, nerr, "present takes a slot of the ring, and rectangles of 4");
				return -1;
			}
			c->seq++;
			snprintf(buf, sizeof buf, "frame %llu %llu", c->seq, c->seq * 16666667ull);
			if (c->cfg.event != NULL)
				c->cfg.event(c->cfg.ctx, buf);
			return 0;
		}
	}
	return H9GPU_EUNKNOWN;
}

int
h9gpu_conn_scanout(h9gpu_conn *c, int claim, char *err, size_t nerr)
{
	if (!claim) {
		h9gpu_conn *me = c;
		if (c->claimed)
			atomic_compare_exchange_strong(&scanner, &me, NULL);
		c->claimed = 0;
		c->ring = 0;
		c->slots = 0;
		return 0;
	}
	h9gpu_conn *none = NULL;
	if (!atomic_compare_exchange_strong(&scanner, &none, c)) {
		seterr(err, nerr, "screen in use");
		return -1;
	}
	c->claimed = 1;
	if (c->cfg.event != NULL)
		c->cfg.event(c->cfg.ctx, "size 1024 768 1");
	return 0;
}

size_t
h9gpu_conn_reply(h9gpu_conn *c, char *buf, size_t n)
{
	(void)c, (void)buf, (void)n;
	return 0;
}

int
h9gpu_conn_tick(h9gpu_conn *c)
{
	if (c->ticks <= 0)
		return 0;
	if (--c->ticks == 0) {
		static const char m[] = "h9gpu-echo ticked";
		c->cfg.out(c->cfg.ctx, (const uint8_t *)m, sizeof m - 1);
		return 0;
	}
	return 1;
}

int
h9gpu_conn_adapter(h9gpu_conn *c, char *buf, size_t n)
{
	int r = snprintf(buf, n, "echo %s", c->cfg.adapter_full ? "h9 echo backend" : "h9");
	return r < 0 ? 0 : (size_t)r >= n ? (int)n - 1 : r;
}

const char *
h9gpu_conn_lost(h9gpu_conn *c)
{
	return c->islost ? c->lost : NULL;
}

void
h9gpu_conn_free(h9gpu_conn *c)
{
	if (c->held > 0)
		c->cfg.charge(c->cfg.ctx, -c->held);
	h9gpu_conn_scanout(c, 0, NULL, 0);
	free(c);
}
