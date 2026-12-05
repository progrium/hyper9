/*
 * The GPU device from Linux (design/gpu-device.md): #G at /9/dev/gpu,
 * driven by hand against the echo backend (src/gpu/echo.c), which hands
 * every frame back. gpu CASE runs one case and prints "ok CASE".
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char *dir = "/9/dev/gpu";

static void
fail(const char *what)
{
	printf("FAIL %s: %s\n", what, strerror(errno));
	exit(1);
}

static void
check(int ok, const char *what)
{
	if (!ok) {
		printf("FAIL %s\n", what);
		exit(1);
	}
}

static int
ctl(int fd, const char *msg)
{
	return write(fd, msg, strlen(msg)) == (ssize_t)strlen(msg) ? 0 : -1;
}

static void
readall(int fd, void *buf, size_t n)
{
	size_t got = 0;
	while (got < n) {
		ssize_t r = read(fd, (char *)buf + got, n - got);
		if (r <= 0)
			fail("read");
		got += r;
	}
}

static void
writeall(int fd, const void *buf, size_t n)
{
	size_t done = 0;
	while (done < n) {
		ssize_t r = write(fd, (const char *)buf + done, n - done);
		if (r <= 0)
			fail("write");
		done += r;
	}
}

static void
frame(int fd, const void *p, uint32_t n)
{
	uint8_t h[4] = {n, n >> 8, n >> 16, n >> 24};
	writeall(fd, h, 4);
	writeall(fd, p, n);
}

/* A frame read back, NUL-terminated, in a buffer it allocates. */
static char *
readframe(int fd, uint32_t *np)
{
	uint8_t h[4];
	readall(fd, h, 4);
	uint32_t n = h[0] | h[1] << 8 | h[2] << 16 | (uint32_t)h[3] << 24;
	char *p = malloc(n + 1);
	readall(fd, p, n);
	p[n] = 0;
	if (np)
		*np = n;
	return p;
}

static void
expectframe(int fd, const char *want)
{
	char *got = readframe(fd, NULL);
	if (strcmp(got, want) != 0) {
		printf("FAIL frame: got '%.64s', want '%s'\n", got, want);
		exit(1);
	}
	free(got);
}

static void
readstatus(int n, char *buf, size_t len)
{
	char path[64];
	snprintf(path, sizeof path, "%s/%d/status", dir, n);
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		fail("open status");
	ssize_t r = read(fd, buf, len - 1);
	if (r < 0)
		fail("read status");
	buf[r] = 0;
	close(fd);
}

/* A ready connection: its ctl, and its wire in *wire. */
static int
conn(int *np, int *wire)
{
	char buf[32], path[64];
	int fd = open("/9/dev/gpu/clone", O_RDWR);
	if (fd < 0)
		fail("open clone");
	ssize_t r = read(fd, buf, sizeof buf - 1);
	if (r <= 0)
		fail("read ctl");
	buf[r] = 0;
	*np = atoi(buf);
	if (ctl(fd, "version echo") < 0)
		fail("version");
	if (ctl(fd, "instance 1 1") < 0)
		fail("instance");
	snprintf(path, sizeof path, "%s/%d/wire", dir, *np);
	*wire = open(path, O_RDWR);
	if (*wire < 0)
		fail("open wire");
	return fd;
}

static volatile sig_atomic_t alarmed;

static void
onalarm(int sig)
{
	(void)sig;
	alarmed = 1;
}

int
main(int argc, char **argv)
{
	const char *c = argc > 1 ? argv[1] : "basic";
	char st[512], path[64];
	int n, w;

	if (strcmp(c, "masked") == 0) {
		check(open("/9/dev/gpu/clone", O_RDWR) < 0, "no #G without --gpu");
	} else if (strcmp(c, "basic") == 0) {
		char buf[32];
		int fd = open("/9/dev/gpu/clone", O_RDWR);
		if (fd < 0)
			fail("open clone");
		ssize_t r = read(fd, buf, sizeof buf - 1);
		check(r > 0, "ctl gives N");
		buf[r] = 0;
		n = atoi(buf);
		readstatus(n, st, sizeof st);
		check(strstr(st, "state new\n") != NULL, "a connection starts new");
		check(strstr(st, "backend echo\n") != NULL, "status names the backend");
		snprintf(path, sizeof path, "%s/%d/wire", dir, n);
		w = open(path, O_RDWR);
		check(w >= 0, "wire opens");
		check(write(w, "x", 1) < 0, "no writes before ready");
		check(ctl(fd, "instance 1 1") < 0, "instance needs version first");
		check(ctl(fd, "version 0123abcd") < 0, "another revision is refused");
		check(ctl(fd, "version echo") == 0, "version");
		check(ctl(fd, "instance 0 0") < 0, "the backend refuses a bad handle");
		check(ctl(fd, "instance 1 1") == 0, "instance");
		readstatus(n, st, sizeof st);
		check(strstr(st, "state ready\n") != NULL, "ready after instance");
		check(strstr(st, "adapter echo h9\n") != NULL, "the generic adapter");
		/* A frame written in pieces comes back whole. */
		uint8_t h[4] = {5, 0, 0, 0};
		writeall(w, h, 2);
		writeall(w, h + 2, 2);
		writeall(w, "hel", 3);
		writeall(w, "lo", 2);
		expectframe(w, "hello");
		frame(w, "a", 1);
		frame(w, "bc", 2);
		expectframe(w, "a");
		expectframe(w, "bc");
		close(w);
		close(fd);
		snprintf(path, sizeof path, "%s/%d/status", dir, n);
		check(open(path, O_RDONLY) < 0, "gone at the last close");
	} else if (strcmp(c, "big") == 0) {
		/* 8 MiB in one write, which h9 hands the device in pieces. */
		uint32_t len = 8 << 20, got;
		uint8_t *p = malloc(len + 4);
		p[0] = len, p[1] = len >> 8, p[2] = len >> 16, p[3] = len >> 24;
		for (uint32_t i = 0; i < len; i++)
			p[4 + i] = i * 7 + (i >> 13);
		int fd = conn(&n, &w);
		writeall(w, p, len + 4);
		char *q = readframe(w, &got);
		check(got == len && memcmp(q, p + 4, len) == 0, "an 8 MiB frame comes back whole");
		/* A length over the maximum loses the connection. */
		uint8_t h[4] = {0, 0, 0, 2};
		check(write(w, h, 4) < 0, "a 32 MiB frame is refused");
		readstatus(n, st, sizeof st);
		check(strstr(st, "state lost frame too large") != NULL, "lost: frame too large");
		close(w);
		close(fd);
	} else if (strcmp(c, "order") == 0) {
		int fd = conn(&n, &w);
		for (int i = 0; i < 50; i++) {
			char a[32], b[32];
			snprintf(a, sizeof a, "frame %d", i);
			snprintf(b, sizeof b, "echo ctl %d", i);
			frame(w, a, strlen(a));
			check(ctl(fd, b) == 0, "ctl echo");
		}
		for (int i = 0; i < 50; i++) {
			char a[32];
			snprintf(a, sizeof a, "frame %d", i);
			expectframe(w, a);
			snprintf(a, sizeof a, "ctl %d", i);
			expectframe(w, a);
		}
		check(ctl(fd, "bogus") < 0, "the backend refuses what it doesn't know");
		close(w);
		close(fd);
	} else if (strcmp(c, "memory") == 0) {
		/* Run with --gpu-memory 1m. */
		int n2, w2;
		int fd = conn(&n, &w);
		int fd2 = conn(&n2, &w2);
		check(ctl(fd, "alloc 600000") == 0, "under the cap");
		check(ctl(fd2, "alloc 600000") < 0, "over the cap, across connections");
		readstatus(n2, st, sizeof st);
		check(strstr(st, "memory 600000 1048576\n") != NULL, "status counts the machine's");
		check(ctl(fd2, "alloc 400000") == 0, "the rest");
		frame(w2, "still", 5);
		expectframe(w2, "still");
		close(w);
		close(fd);
		/* Its kproc frees it after the close returns. */
		for (int i = 0; i < 200; i++) {
			readstatus(n2, st, sizeof st);
			if (strstr(st, "memory 400000 1048576\n") != NULL)
				break;
			usleep(10000);
		}
		check(strstr(st, "memory 400000 1048576\n") != NULL, "a closed connection's memory comes back");
		close(w2);
		close(fd2);
	} else if (strcmp(c, "lost") == 0) {
		int n2, w2;
		int fd = conn(&n, &w);
		int fd2 = conn(&n2, &w2);
		frame(w, "h9gpu-echo lose device reset", 28);
		char b[8];
		check(read(w, b, sizeof b) == 0, "a lost connection reads 0");
		readstatus(n, st, sizeof st);
		check(strstr(st, "state lost device reset\n") != NULL, "status says why");
		check(write(w, "x", 1) < 0, "and writes fail");
		frame(w2, "other", 5);
		expectframe(w2, "other");
		frame(w2, "h9gpu-echo bad", 14);
		check(read(w2, b, sizeof b) == 0, "a protocol error loses it");
		readstatus(n2, st, sizeof st);
		check(strstr(st, "state lost malformed command\n") != NULL, "with the backend's reason");
		close(w);
		close(fd);
		close(w2);
		close(fd2);
		int n3, w3;
		int fd3 = conn(&n3, &w3);
		frame(w3, "new", 3);
		expectframe(w3, "new");
		close(w3);
		close(fd3);
	} else if (strcmp(c, "tick") == 0) {
		int fd = conn(&n, &w);
		frame(w, "h9gpu-echo tick 5", 17);
		expectframe(w, "h9gpu-echo ticked");
		close(w);
		close(fd);
	} else if (strcmp(c, "note") == 0) {
		/* Nobody reads, so the output queue fills, then the input
		 * queue, and the writer sleeps until the alarm. */
		struct sigaction sa;
		memset(&sa, 0, sizeof sa);
		sa.sa_handler = onalarm;
		sigaction(SIGALRM, &sa, NULL);
		int fd = conn(&n, &w);
		uint32_t fl = 64 * 1024, nf = 256;
		uint8_t *p = calloc(nf, fl + 4);
		for (uint32_t i = 0; i < nf; i++) {
			uint8_t *f = p + i * (fl + 4);
			f[0] = fl, f[1] = fl >> 8, f[2] = fl >> 16, f[3] = fl >> 24;
		}
		alarm(2);
		size_t total = (size_t)nf * (fl + 4), done = 0;
		while (done < total) {
			ssize_t r = write(w, p + done, total - done);
			if (r < 0) {
				check(errno == EINTR, "interrupted");
				break;
			}
			done += r;
			if (alarmed)
				break;
		}
		check(done < total, "the writer was stopped short");
		close(w);
		close(fd);
	} else if (strcmp(c, "noscreen") == 0) {
		/* Run without --gfx. */
		int fd = conn(&n, &w);
		snprintf(path, sizeof path, "%s/%d/scanout", dir, n);
		check(open(path, O_RDONLY) < 0, "no scanout without a screen");
		close(w);
		close(fd);
	} else if (strcmp(c, "scanout") == 0) {
		/* Run with --gfx=headless, on the echo backend. */
		int n2, w2;
		char ev[256];
		int fd = conn(&n, &w);
		check(ctl(fd, "ring 2 bgra8unorm 1 0") < 0, "no ring before the claim");
		snprintf(path, sizeof path, "%s/%d/scanout", dir, n);
		int so = open(path, O_RDONLY);
		if (so < 0)
			fail("claim scanout");
		check(open(path, O_RDONLY) < 0, "one open of scanout at a time");
		ssize_t r = read(so, ev, sizeof ev - 1);
		check(r > 0, "an event");
		ev[r] = 0;
		check(strncmp(ev, "size ", 5) == 0, "size first");
		int fd2 = conn(&n2, &w2);
		snprintf(path, sizeof path, "%s/%d/scanout", dir, n2);
		check(open(path, O_RDONLY) < 0, "a second claim fails: screen in use");
		check(ctl(fd, "ring 5 bgra8unorm 1 0") < 0, "a ring of 2 to 4");
		check(ctl(fd, "ring 2 bgra8unorm 1 0") == 0, "ring");
		check(ctl(fd, "present 0") < 0, "no present of a slot not injected");
		check(ctl(fd, "slot 0 3 0") == 0, "slot 0");
		check(ctl(fd, "slot 1 4 0") == 0, "slot 1");
		frame(w, "draw", 4);
		check(ctl(fd, "present 0 0 0 10 10") == 0, "present with damage");
		check(ctl(fd, "present 1") == 0, "present");
		/* The frame written before the present has been taken. */
		expectframe(w, "draw");
		size_t got = 0;
		while (got < 2 * strlen("frame 1 16666667\n") && strstr(ev, "frame 2 ") == NULL) {
			r = read(so, ev + got, sizeof ev - 1 - got);
			check(r > 0, "frame events");
			got += r;
			ev[got] = 0;
		}
		check(strstr(ev, "frame 1 ") != NULL && strstr(ev, "frame 2 ") != NULL, "a frame event per present");
		/* Closing scanout lets the screen go to the other connection. */
		close(so);
		int so2 = -1;
		for (int i = 0; i < 200 && so2 < 0; i++) {
			so2 = open(path, O_RDONLY);
			if (so2 < 0)
				usleep(10000);
		}
		check(so2 >= 0, "the screen goes back when scanout closes");
		close(so2);
		close(w2);
		close(fd2);
		close(w);
		close(fd);
	} else {
		printf("unknown case %s\n", c);
		return 2;
	}
	printf("ok %s\n", c);
	return 0;
}
