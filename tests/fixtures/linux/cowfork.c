/* Copy-on-write fork and demand-loaded file pages (design/epoch-0/cow-fork.md):
 * each case named on the command line prints "ok NAME" or
 * "FAIL NAME: why", and the exit status is 1 if any failed.
 *
 *   big       a fork of a process with 600 MB of written heap (run under
 *             --memory 1g, where copying it at fork couldn't)
 *   isolate   after fork, a read() into a buffer, a write from another
 *             thread, and a futex word change stay in their process
 *   oom       a child's writes that need more memory than there is: it
 *             gets SIGKILL, as from Linux's OOM killer, and the parent
 *             goes on (run under a small --memory)
 *   dontneed  MADV_DONTNEED after fork zeroes the range in one process
 *   filemap   a private mapping of a 200 MB file costs only the chunks
 *             touched, as VmRSS shows, in the parent and after fork
 *   txtbsy    a running program's file can't be opened for writing or
 *             truncated (ETXTBSY), and can once the program has exited
 *   sigbus    a private mapping's pages past the end of its file (one
 *             truncated under it) are SIGBUS to touch, and EFAULT to a
 *             syscall, while the last page with file bytes reads them
 *   holes     64 MB written, then unmapped but for one page in each MiB,
 *             doesn't keep the rest allocated: another 64 MB fits beside
 *             it (run under --memory 96m)
 *   privwrite a write to a private file mapping whose pages the page
 *             cache shares stays in that mapping: another mapping of
 *             the file, a child's after fork, and the file read the old
 *             bytes, and the child reads the written ones in its copy
 *   maps      /proc/self/maps shows each file mapping, the segments of
 *             this program included, as one line, not in pieces
 *   racewrite threads writing their own words of shared pages while
 *             another thread forks keep every write: none comes back
 *             older, as when a thread's fault copied a chunk while
 *             another still wrote the old pages through a stale TLB
 *   readback  threads writing their own pages of shared chunks while
 *             another thread forks read each write straight back: none
 *             reads an older value, as when another thread's fault
 *             copied the chunk and this one's vCPU still loaded from the
 *             old pages, through a TLB entry not yet shot down
 *   bigio     a write and a read of 3 MB through buffers that a fork
 *             left in separate copies, which h9 copies through a host
 *             buffer, to a file and a pipe: each moves every byte (#384)
 *   hold      (for txtbsy) says "r" on stdout and waits for stdin's end
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/futex.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failed;

#define CHECK(name, cond) do { if (!(cond)) { printf("FAIL %s: %s (errno %d %s)\n", name, #cond, errno, strerror(errno)); fflush(stdout); failed = 1; return; } } while (0)
/* In a child: report and exit with status 1. */
#define CCHECK(name, cond) do { if (!(cond)) { printf("FAIL %s (child): %s (errno %d %s)\n", name, #cond, errno, strerror(errno)); fflush(stdout); _exit(1); } } while (0)

enum { MB = 1 << 20 };

static void msleep(long ms) {
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000 };
	nanosleep(&ts, NULL);
}

/* VmRSS from /proc/self/status, in kB, or -1. */
static long vmrss(void) {
	char buf[4096];
	int fd = open("/proc/self/status", O_RDONLY);
	if (fd < 0)
		return -1;
	ssize_t n = read(fd, buf, sizeof buf - 1);
	close(fd);
	if (n <= 0)
		return -1;
	buf[n] = 0;
	char *p = strstr(buf, "VmRSS:");
	return p ? strtol(p + 6, NULL, 10) : -1;
}

static int child_status(pid_t c) {
	int st;
	if (waitpid(c, &st, 0) != c)
		return -1;
	return st;
}

/* 600 MB written, then fork: each side writes a few pages and sees only
 * its own writes. */
static void big(void) {
	const size_t n = 600 * (size_t)MB;
	unsigned char *h = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("big", h != MAP_FAILED);
	for (size_t off = 0; off < n; off += 4096)
		h[off] = (unsigned char)(off / MB) | 1, h[off + 4095] = 0x5a;
	pid_t c = fork();
	CHECK("big", c >= 0);
	if (c == 0) {
		for (size_t off = 0; off < n; off += MB)
			CCHECK("big", h[off] == ((unsigned char)(off / MB) | 1) && h[off + 4095] == 0x5a);
		for (size_t i = 0; i < 16; i++)
			h[i * 37 * MB] = 0xc0;
		for (size_t i = 0; i < 16; i++)
			CCHECK("big", h[i * 37 * MB] == 0xc0 && h[i * 37 * MB + 4095] == 0x5a);
		_exit(0);
	}
	for (size_t i = 0; i < 16; i++)
		h[i * 37 * MB + 4096] = 0xd0;
	int st = child_status(c);
	CHECK("big", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	for (size_t off = 0; off < n; off += 4096) {
		unsigned char want = (unsigned char)(off / MB) | 1;
		if (off % (37 * MB) == 4096 && off / (37 * MB) < 16)
			want = 0xd0;
		CHECK("big", h[off] == want && h[off + 4095] == 0x5a);
	}
	/* The pages are the parent's alone now: writing all of them copies
	 * nothing. */
	memset(h, 0x11, n);
	CHECK("big", h[n - 1] == 0x11);
	munmap(h, n);
	printf("ok big\n");
}

/* After fork, a read() into a buffer, another thread's write, and a
 * futex word change each stay in the process that made them. Each is in
 * a chunk of its own, inside a mapping, so the first thing to write it
 * after fork is the case's own access, not libc's. */
static char *rbuf_parent, *rbuf_child;
static volatile int *shared_word;
static atomic_int *fword;
static int cmd[2], ack[2];

static void *writer(void *a) {
	(void)a;
	char x;
	if (read(cmd[0], &x, 1) != 1)
		return NULL;
	*shared_word = 2;
	write(ack[1], "k", 1);
	return NULL;
}

static void *waiter(void *a) {
	(void)a;
	while (atomic_load(fword) == 0)
		syscall(SYS_futex, fword, FUTEX_WAIT, 0, NULL, NULL, 0);
	return NULL;
}

static void isolate(void) {
	int go[2], done[2], pp[2], cp[2];
	char *iso = mmap(NULL, 6 * MB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("isolate", iso != MAP_FAILED);
	rbuf_parent = iso + 1 * MB;
	rbuf_child = iso + 2 * MB;
	shared_word = (volatile int *)(iso + 3 * MB);
	fword = (atomic_int *)(iso + 4 * MB);
	strcpy(rbuf_parent, "original");
	strcpy(rbuf_child, "original");
	*shared_word = 1;
	atomic_store(fword, 0);
	CHECK("isolate", pipe(cmd) == 0 && pipe(ack) == 0 && pipe(go) == 0 && pipe(done) == 0 && pipe(pp) == 0 && pipe(cp) == 0);
	pthread_t t;
	CHECK("isolate", pthread_create(&t, NULL, writer, NULL) == 0);
	pid_t c = fork();
	CHECK("isolate", c >= 0);
	char x;
	if (c == 0) {
		/* A read into the child's buffer, which the parent shares
		 * until a write. */
		CCHECK("isolate", write(cp[1], "from child", 11) == 11);
		CCHECK("isolate", read(cp[0], rbuf_child, 64) == 11);
		CCHECK("isolate", strcmp(rbuf_child, "from child") == 0);
		/* A futex the child's threads wait and wake on: its word is
		 * the child's own, and a wake isn't lost. */
		pthread_t w;
		CCHECK("isolate", pthread_create(&w, NULL, waiter, NULL) == 0);
		msleep(20);
		atomic_store(fword, 1);
		syscall(SYS_futex, fword, FUTEX_WAKE, 1, NULL, NULL, 0);
		CCHECK("isolate", pthread_join(w, NULL) == 0);
		/* Wait for the parent's read and its thread's write. */
		CCHECK("isolate", read(go[0], &x, 1) == 1);
		CCHECK("isolate", strcmp(rbuf_parent, "original") == 0);
		CCHECK("isolate", *shared_word == 1);
		write(done[1], "d", 1);
		_exit(0);
	}
	CHECK("isolate", write(pp[1], "from parent", 12) == 12);
	CHECK("isolate", read(pp[0], rbuf_parent, 64) == 12);
	write(cmd[1], "w", 1);
	CHECK("isolate", read(ack[0], &x, 1) == 1);
	CHECK("isolate", *shared_word == 2);
	write(go[1], "g", 1);
	CHECK("isolate", read(done[0], &x, 1) == 1);
	int st = child_status(c);
	CHECK("isolate", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	CHECK("isolate", strcmp(rbuf_child, "original") == 0);
	CHECK("isolate", strcmp(rbuf_parent, "from parent") == 0);
	CHECK("isolate", atomic_load(fword) == 0);
	pthread_join(t, NULL);
	munmap(iso, 6 * MB);
	printf("ok isolate\n");
}

/* A child that writes all of a heap its parent shares, under a --memory
 * that holds only one copy, runs out at a write and gets SIGSEGV; the
 * parent's pages are as they were, and it goes on. */
static void oom(int mb) {
	const size_t n = (size_t)mb * MB;
	unsigned char *h = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("oom", h != MAP_FAILED);
	for (size_t off = 0; off < n; off += 4096)
		h[off] = 0x77;
	pid_t c = fork();
	CHECK("oom", c >= 0);
	if (c == 0) {
		for (size_t off = 0; off < n; off += 4096)
			h[off] = 0x88;
		_exit(0);
	}
	int st = child_status(c);
	CHECK("oom", WIFSIGNALED(st) && WTERMSIG(st) == SIGKILL);
	for (size_t off = 0; off < n; off += 4096)
		CHECK("oom", h[off] == 0x77);
	for (size_t off = 0; off < n; off += 4096)
		h[off] = 0x99;
	c = fork();
	CHECK("oom", c >= 0);
	if (c == 0)
		_exit(h[n - 4096] == 0x99 ? 0 : 1);
	st = child_status(c);
	CHECK("oom", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	munmap(h, n);
	printf("ok oom\n");
}

/* MADV_DONTNEED after fork, of whole chunks and of a page, zeroes the
 * range in the process that asked only. */
static void dontneed(void) {
	const size_t n = 4 * MB;
	unsigned char *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	unsigned char *q = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("dontneed", p != MAP_FAILED && q != MAP_FAILED);
	memset(p, 0xab, n);
	memset(q, 0xcd, n);
	pid_t c = fork();
	CHECK("dontneed", c >= 0);
	if (c == 0) {
		CCHECK("dontneed", madvise(p, n, MADV_DONTNEED) == 0);
		for (size_t i = 0; i < n; i += 512)
			CCHECK("dontneed", p[i] == 0);
		CCHECK("dontneed", madvise(q + MB + 8192, 4096, MADV_DONTNEED) == 0);
		for (size_t i = 0; i < n; i += 512)
			CCHECK("dontneed", q[i] == (i >= MB + 8192 && i < MB + 12288 ? 0 : 0xcd));
		_exit(0);
	}
	int st = child_status(c);
	CHECK("dontneed", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	for (size_t i = 0; i < n; i++)
		CHECK("dontneed", p[i] == 0xab && q[i] == 0xcd);
	printf("ok dontneed\n");
}

/* A 200 MB file mapped private: touching three of its chunks costs about
 * three chunks, and a child after fork reads one the parent never
 * loaded. */
static void filemap(void) {
	const size_t n = 200 * (size_t)MB;
	const char *path = "/tmp/cowfork.dat";
	int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
	CHECK("filemap", fd >= 0);
	CHECK("filemap", ftruncate(fd, n) == 0);
	for (size_t i = 0; i < 200; i++) {
		unsigned char b = (unsigned char)i | 0x80;
		CHECK("filemap", pwrite(fd, &b, 1, i * MB + 123) == 1);
	}
	long before = vmrss();
	const volatile unsigned char *m = mmap(NULL, n, PROT_READ, MAP_PRIVATE, fd, 0);
	CHECK("filemap", m != MAP_FAILED);
	close(fd);
	unlink(path);
	CHECK("filemap", m[123] == 0x80 && m[100 * MB + 123] == (100 | 0x80) && m[199 * MB + 123] == (199 | 0x80));
	CHECK("filemap", m[5 * MB] == 0);
	long after = vmrss();
	CHECK("filemap", before > 0 && after > 0);
	/* Four chunks touched, which is 4 MB, with room to spare. */
	if (after - before > 16 * 1024) {
		printf("FAIL filemap: VmRSS grew %ld kB\n", after - before);
		failed = 1;
		return;
	}
	pid_t c = fork();
	CHECK("filemap", c >= 0);
	if (c == 0) {
		CCHECK("filemap", m[50 * MB + 123] == (50 | 0x80) && m[100 * MB + 123] == (100 | 0x80));
		_exit(0);
	}
	int st = child_status(c);
	CHECK("filemap", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	munmap((void *)m, n);
	printf("ok filemap\n");
}

/* Copies the file at `from` to `to`, executable. */
static int copyfile(const char *from, const char *to) {
	int in = open(from, O_RDONLY);
	if (in < 0)
		return -1;
	int out = open(to, O_WRONLY | O_CREAT | O_TRUNC, 0755);
	if (out < 0) {
		close(in);
		return -1;
	}
	static char buf[1 << 16];
	ssize_t n;
	int r = 0;
	while ((n = read(in, buf, sizeof buf)) > 0)
		if (write(out, buf, n) != n) {
			r = -1;
			break;
		}
	if (n < 0)
		r = -1;
	close(in);
	close(out);
	return r;
}

static void txtbsy(const char *self) {
	const char *path = "/tmp/cowfork.exe";
	CHECK("txtbsy", copyfile(self, path) == 0 || copyfile("/proc/self/exe", path) == 0);
	struct stat st0;
	CHECK("txtbsy", stat(path, &st0) == 0);
	int in[2], out[2];
	CHECK("txtbsy", pipe(in) == 0 && pipe(out) == 0);
	pid_t c = fork();
	CHECK("txtbsy", c >= 0);
	if (c == 0) {
		dup2(in[0], 0);
		dup2(out[1], 1);
		close(in[1]);
		close(out[0]);
		execl(path, "cowfork.exe", "hold", (char *)NULL);
		_exit(127);
	}
	close(in[0]);
	close(out[1]);
	char r;
	CHECK("txtbsy", read(out[0], &r, 1) == 1 && r == 'r');
	errno = 0;
	CHECK("txtbsy", open(path, O_WRONLY) < 0 && errno == ETXTBSY);
	errno = 0;
	CHECK("txtbsy", open(path, O_RDWR | O_TRUNC) < 0 && errno == ETXTBSY);
	errno = 0;
	CHECK("txtbsy", truncate(path, 0) < 0 && errno == ETXTBSY);
	struct stat st1;
	CHECK("txtbsy", stat(path, &st1) == 0 && st1.st_size == st0.st_size);
	int rfd = open(path, O_RDONLY);
	CHECK("txtbsy", rfd >= 0);
	close(rfd);
	close(in[1]);
	int status = child_status(c);
	CHECK("txtbsy", WIFEXITED(status) && WEXITSTATUS(status) == 0);
	int wfd = open(path, O_WRONLY | O_TRUNC);
	CHECK("txtbsy", wfd >= 0);
	close(wfd);
	CHECK("txtbsy", stat(path, &st1) == 0 && st1.st_size == 0);
	unlink(path);
	printf("ok txtbsy\n");
}

static void hold(void) {
	char b;
	if (write(1, "r", 1) != 1)
		_exit(1);
	while (read(0, &b, 1) > 0)
		;
	_exit(0);
}

static sigjmp_buf bus_jmp;
static volatile int bus_code;
static void *volatile bus_addr;

static void on_bus(int sig, siginfo_t *si, void *uc) {
	(void)sig;
	(void)uc;
	bus_code = si->si_code;
	bus_addr = si->si_addr;
	siglongjmp(bus_jmp, 1);
}

static void sigbus(void) {
	const long pg = sysconf(_SC_PAGESIZE);
	const char *path = "/tmp/cowfork.bus";
	int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
	CHECK("sigbus", fd >= 0);
	static char buf[8192];
	memset(buf, 'b', sizeof buf);
	CHECK("sigbus", write(fd, buf, sizeof buf) == (ssize_t)sizeof buf);
	/* In a 1 MiB chunk of its own, which nothing has touched: h9 reads
	 * a lazy mapping's pages at mmap where its chunk is allocated
	 * already, so only there is a truncate before the first touch seen,
	 * and where a mapping lands otherwise differs by architecture. */
	const unsigned long mib = 1UL << 20;
	char *res = mmap(NULL, 3 * mib, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("sigbus", res != MAP_FAILED);
	char *at = (char *)(((unsigned long)res + mib - 1) & ~(mib - 1));
	volatile unsigned char *m = mmap(at, 4 * pg, PROT_READ, MAP_PRIVATE | MAP_FIXED, fd, 0);
	CHECK("sigbus", m != MAP_FAILED);
	/* Truncated before the first touch: page 0 keeps 100 bytes of it. */
	CHECK("sigbus", ftruncate(fd, 100) == 0);
	close(fd);
	unlink(path);
	struct sigaction sa;
	memset(&sa, 0, sizeof sa);
	sa.sa_sigaction = on_bus;
	sa.sa_flags = SA_SIGINFO;
	sigemptyset(&sa.sa_mask);
	CHECK("sigbus", sigaction(SIGBUS, &sa, NULL) == 0);
	CHECK("sigbus", m[0] == 'b' && m[99] == 'b' && m[100] == 0 && m[pg - 1] == 0);
	for (int i = 1; i < 4; i += 2) {
		bus_code = 0;
		bus_addr = NULL;
		if (sigsetjmp(bus_jmp, 1) == 0) {
			(void)m[i * pg + 7];
			printf("FAIL sigbus: page %d read without SIGBUS\n", i);
			failed = 1;
			return;
		}
		CHECK("sigbus", bus_code == BUS_ADRERR && bus_addr == (void *)(m + i * pg + 7));
	}
	int p[2];
	CHECK("sigbus", pipe(p) == 0);
	errno = 0;
	CHECK("sigbus", write(p[1], (void *)(m + pg), 16) < 0 && errno == EFAULT);
	close(p[0]);
	close(p[1]);
	signal(SIGBUS, SIG_DFL);
	munmap((void *)m, 4 * pg);
	printf("ok sigbus\n");
}

static void maps(void) {
	FILE *f = fopen("/proc/self/maps", "r");
	CHECK("maps", f != NULL);
	char line[512];
	unsigned long pe = 0, po = 0;
	char pperm[8] = "", pname[256] = "";
	int self = 0;
	while (fgets(line, sizeof line, f)) {
		unsigned long s, e, o;
		char perm[8], name[256] = "";
		if (sscanf(line, "%lx-%lx %7s %lx %*s %*s %255s", &s, &e, perm, &o, name) < 4)
			continue;
		if (strstr(name, "cowfork"))
			self++;
		if (name[0] && name[0] != '[' && !strcmp(name, pname) && !strcmp(perm, pperm) && s == pe && o == po) {
			printf("FAIL maps: %s in pieces at %lx\n", name, s);
			failed = 1;
			fclose(f);
			return;
		}
		pe = e;
		po = o + (e - s);
		strcpy(pperm, perm);
		strcpy(pname, name);
	}
	fclose(f);
	CHECK("maps", self > 0);
	printf("ok maps\n");
}

/* Unmapped pages don't stay allocated beside the ones a program keeps:
 * of 64 MB written, all but the first page of each MiB is unmapped, and
 * 64 MB more is written. Under --memory 96m that fits only if the
 * unmapped pages went, as on Linux; with 1 MiB chunks it didn't. */
static void holes(void) {
	const size_t n = 64 * (size_t)MB, pg = 4096;
	char *a = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("holes", a != MAP_FAILED);
	memset(a, 'a', n);
	for (size_t i = 0; i < n / MB; i++)
		CHECK("holes", munmap(a + i * MB + pg, MB - pg) == 0);
	char *b = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("holes", b != MAP_FAILED);
	memset(b, 'b', n);
	for (size_t i = 0; i < n / MB; i++)
		CHECK("holes", a[i * MB] == 'a' && a[i * MB + pg - 1] == 'a');
	CHECK("holes", b[0] == 'b' && b[n - 1] == 'b');
	printf("ok holes\n");
}

/* A private file mapping read first (so its chunks are the page
 * cache's, pagecache.zig) and then written: the write stays its own. */
/* After fork, the child's writes give each chunk of a buffer its own
 * copy, so a read or write of it isn't one host slice and goes through a
 * bounce buffer, which h9 takes in pieces of at most 1 MiB (#384). */
static unsigned char pat(size_t i) { return (unsigned char)(i * 7 + i / 4093); }

static void bigio(void) {
	const size_t n = 3 * MB + 4097;
	unsigned char *b = mmap(NULL, 2 * n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("bigio", b != MAP_FAILED);
	unsigned char *src = b + 1, *dst = b + n + 1;
	for (size_t i = 0; i < n - 1; i++)
		src[i] = pat(i);
	memset(dst, 0, n - 1);
	char path[] = "/tmp/bigio.XXXXXX";
	int fd = mkstemp(path);
	CHECK("bigio", fd >= 0);
	unlink(path);
	int pp[2];
	CHECK("bigio", pipe(pp) == 0);
	pid_t c = fork();
	CHECK("bigio", c >= 0);
	if (c == 0) {
		close(pp[0]);
		/* A byte written in each page copies its chunk. */
		for (size_t i = 0; i < n - 1; i += 4096)
			src[i] = pat(i);
		CCHECK("bigio", write(fd, src, n - 1) == (ssize_t)(n - 1));
		CCHECK("bigio", pread(fd, dst, n - 1, 0) == (ssize_t)(n - 1));
		CCHECK("bigio", memcmp(src, dst, n - 1) == 0);
		size_t w = 0;
		while (w < n - 1) {
			ssize_t k = write(pp[1], src + w, n - 1 - w);
			CCHECK("bigio", k > 0);
			w += k;
		}
		_exit(0);
	}
	close(pp[1]);
	/* The parent's reads into its own copy, which the fork shared. */
	size_t r = 0;
	for (;;) {
		ssize_t k = read(pp[0], dst + r, n - 1 - r);
		CHECK("bigio", k >= 0);
		if (k == 0)
			break;
		r += k;
	}
	close(pp[0]);
	int st = child_status(c);
	CHECK("bigio", WIFEXITED(st) && WEXITSTATUS(st) == 0);
	CHECK("bigio", r == n - 1);
	CHECK("bigio", memcmp(src, dst, n - 1) == 0);
	close(fd);
	munmap(b, 2 * n);
	printf("ok bigio\n");
}

static void privwrite(void) {
	const size_t n = 4 * (size_t)MB;
	const char *path = "/tmp/cowfork.priv";
	int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
	CHECK("privwrite", fd >= 0);
	static char buf[1 << 16];
	for (size_t off = 0; off < n; off += sizeof buf) {
		memset(buf, 'a' + (int)(off / MB), sizeof buf);
		CHECK("privwrite", pwrite(fd, buf, sizeof buf, (off_t)off) == (ssize_t)sizeof buf);
	}
	char *a = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
	CHECK("privwrite", a != MAP_FAILED);
	CHECK("privwrite", a[0] == 'a' && a[MB] == 'b' && a[3 * MB + 5] == 'd');
	a[MB] = 'X';
	a[MB + 4096] = 'Y';
	const char *b = mmap(NULL, n, PROT_READ, MAP_PRIVATE, fd, 0);
	CHECK("privwrite", b != MAP_FAILED);
	CHECK("privwrite", b[MB] == 'b' && b[MB + 4096] == 'b' && b[0] == 'a');
	CHECK("privwrite", a[MB] == 'X' && a[MB + 4096] == 'Y' && a[MB + 1] == 'b');
	pid_t c = fork();
	CHECK("privwrite", c >= 0);
	if (c == 0) {
		const char *d = mmap(NULL, n, PROT_READ, MAP_PRIVATE, fd, 0);
		CCHECK("privwrite", d != MAP_FAILED);
		CCHECK("privwrite", d[MB] == 'b' && d[2 * MB] == 'c');
		CCHECK("privwrite", a[MB] == 'X' && b[MB] == 'b');
		a[2 * MB] = 'Z';
		CCHECK("privwrite", d[2 * MB] == 'c' && b[2 * MB] == 'c');
		_exit(0);
	}
	int st;
	CHECK("privwrite", waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 0);
	CHECK("privwrite", a[2 * MB] == 'c' && a[MB] == 'X');
	char one;
	CHECK("privwrite", pread(fd, &one, 1, MB) == 1 && one == 'b');
	CHECK("privwrite", pread(fd, &one, 1, 2 * MB) == 1 && one == 'c');
	/* A write to the file is seen by a mapping made after it. */
	CHECK("privwrite", pwrite(fd, "W", 1, 3 * MB) == 1);
	const char *e = mmap(NULL, n, PROT_READ, MAP_PRIVATE, fd, 0);
	CHECK("privwrite", e != MAP_FAILED && e[3 * MB] == 'W');
	close(fd);
	unlink(path);
	printf("ok privwrite\n");
}

/* racewrite: word w of `rw_buf` belongs to thread w % RW_THREADS, which
 * checks its words still hold what it last wrote before writing the next
 * value; the main thread forks meanwhile. */
enum { RW_THREADS = 6, RW_WORDS = MB / 8, RW_STRIDE = RW_THREADS * 64 };
static uint64_t *rw_buf;
static atomic_int rw_stop;
static atomic_long rw_lost, rw_rounds;

static void *rw_thread(void *arg) {
	long t = (long)arg;
	uint64_t gen = 0;
	while (!atomic_load(&rw_stop)) {
		for (long w = t; w < RW_WORDS; w += RW_STRIDE)
			if (rw_buf[w] != gen) atomic_fetch_add(&rw_lost, 1);
		gen++;
		for (long w = t; w < RW_WORDS; w += RW_STRIDE)
			rw_buf[w] = gen;
		atomic_fetch_add(&rw_rounds, 1);
	}
	return NULL;
}

static void racewrite(void) {
	rw_buf = mmap(NULL, MB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("racewrite", rw_buf != MAP_FAILED);
	memset(rw_buf, 0, MB);
	pthread_t th[RW_THREADS];
	for (long i = 0; i < RW_THREADS; i++)
		CHECK("racewrite", pthread_create(&th[i], NULL, rw_thread, (void *)i) == 0);
	for (int i = 0; i < 1500; i++) {
		pid_t c = fork();
		if (c == 0)
			_exit(0);
		CHECK("racewrite", c > 0 && waitpid(c, NULL, 0) == c);
	}
	atomic_store(&rw_stop, 1);
	for (int i = 0; i < RW_THREADS; i++)
		pthread_join(th[i], NULL);
	CHECK("racewrite", atomic_load(&rw_rounds) > 0);
	CHECK("racewrite", atomic_load(&rw_lost) == 0);
	printf("ok racewrite\n");
}

/* readback: page p of `rb_buf` belongs to thread p % RB_THREADS, which
 * writes a new value to it and reads it straight back; the main thread
 * forks meanwhile, so each chunk's first write after a fork copies it
 * while the other threads' vCPUs may still hold its old pages. */
enum { RB_THREADS = 6, RB_PAGES = MB / 4096 };
static uint64_t *rb_buf;
static atomic_int rb_stop;
static atomic_long rb_stale, rb_rounds;

static void *rb_thread(void *arg) {
	long t = (long)arg;
	for (uint64_t gen = 1; !atomic_load(&rb_stop); gen++) {
		for (long p = t; p < RB_PAGES; p += RB_THREADS) {
			volatile uint64_t *w = &rb_buf[p * 512 + (gen % 64) * 8];
			*w = gen;
			if (*w != gen)
				atomic_fetch_add(&rb_stale, 1);
		}
		atomic_fetch_add(&rb_rounds, 1);
	}
	return NULL;
}

static void readback(void) {
	rb_buf = mmap(NULL, MB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("readback", rb_buf != MAP_FAILED);
	memset(rb_buf, 0, MB);
	pthread_t th[RB_THREADS];
	for (long i = 0; i < RB_THREADS; i++)
		CHECK("readback", pthread_create(&th[i], NULL, rb_thread, (void *)i) == 0);
	for (int i = 0; i < 1500; i++) {
		pid_t c = fork();
		if (c == 0)
			_exit(0);
		CHECK("readback", c > 0 && waitpid(c, NULL, 0) == c);
	}
	atomic_store(&rb_stop, 1);
	for (int i = 0; i < RB_THREADS; i++)
		pthread_join(th[i], NULL);
	CHECK("readback", atomic_load(&rb_rounds) > 0);
	CHECK("readback", atomic_load(&rb_stale) == 0);
	printf("ok readback\n");
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];
		if (!strcmp(a, "big"))
			big();
		else if (!strncmp(a, "oom", 3))
			oom(a[3] == '=' ? atoi(a + 4) : 160);
		else if (!strcmp(a, "isolate"))
			isolate();
		else if (!strcmp(a, "dontneed"))
			dontneed();
		else if (!strcmp(a, "filemap"))
			filemap();
		else if (!strcmp(a, "txtbsy"))
			txtbsy(argv[0]);
		else if (!strcmp(a, "hold"))
			hold();
		else if (!strcmp(a, "sigbus"))
			sigbus();
		else if (!strcmp(a, "maps"))
			maps();
		else if (!strcmp(a, "holes"))
			holes();
		else if (!strcmp(a, "privwrite"))
			privwrite();
		else if (!strcmp(a, "racewrite"))
			racewrite();
		else if (!strcmp(a, "readback"))
			readback();
		else if (!strcmp(a, "bigio"))
			bigio();
		else {
			printf("FAIL %s: no such case\n", a);
			failed = 1;
		}
	}
	return failed;
}
