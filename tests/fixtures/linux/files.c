/* What databases need of files (design/epoch-0/linux-personality.md): each
 * case named on the command line prints "ok NAME" or "FAIL NAME: why".
 * They work in the directory given by $DIR, or /tmp. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <grp.h>
#include <semaphore.h>
#include <signal.h>
#include <sys/auxv.h>
#include <sys/file.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

static int failed;

#define CHECK(name, cond) do { if (!(cond)) { printf("FAIL %s: %s (errno %d %s)\n", name, #cond, errno, strerror(errno)); failed = 1; return; } } while (0)

static char path[256];

static int fresh(const char *name) {
	const char *d = getenv("DIR");
	snprintf(path, sizeof path, "%s/%s", d ? d : "/tmp", name);
	unlink(path);
	return open(path, O_RDWR | O_CREAT, 0644);
}

static int setlk(int fd, int cmd, short type, off_t start, off_t len) {
	struct flock l = {.l_type = type, .l_whence = SEEK_SET, .l_start = start, .l_len = len};
	return fcntl(fd, cmd, &l);
}

/* The child's exit status says what it saw: 0 for what was expected. */
static int child_status(pid_t c) {
	int st;
	if (waitpid(c, &st, 0) != c || !WIFEXITED(st))
		return -1;
	return WEXITSTATUS(st);
}

static void posix_locks(void) {
	int fd = fresh("locks");
	CHECK("posix_locks", fd >= 0 && write(fd, "0123456789", 10) == 10);
	CHECK("posix_locks", setlk(fd, F_SETLK, F_WRLCK, 0, 5) == 0);
	CHECK("posix_locks", setlk(fd, F_SETLK, F_RDLCK, 5, 5) == 0);
	pid_t parent = getpid();
	pid_t c = fork();
	if (c == 0) {
		int f = open(path, O_RDWR);
		/* A write lock over the parent's conflicts; a read lock over its read lock doesn't. */
		if (setlk(f, F_SETLK, F_WRLCK, 2, 1) == 0 || errno != EAGAIN) _exit(1);
		if (setlk(f, F_SETLK, F_RDLCK, 6, 2) != 0) _exit(2);
		struct flock l = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 0, .l_len = 0};
		if (fcntl(f, F_GETLK, &l) != 0 || l.l_type != F_WRLCK || l.l_pid != parent || l.l_start != 0 || l.l_len != 5) _exit(3);
		/* Waits for the parent to close an fd of the file, which drops its locks. */
		if (setlk(f, F_SETLKW, F_WRLCK, 0, 5) != 0) _exit(4);
		_exit(0);
	}
	usleep(200000);
	/* Closing any fd of the file releases this process's locks. */
	int other = open(path, O_RDONLY);
	close(other);
	CHECK("posix_locks", child_status(c) == 0);
	/* The child's locks went with it. */
	CHECK("posix_locks", setlk(fd, F_SETLK, F_WRLCK, 0, 0) == 0);
	close(fd);
	printf("ok posix_locks\n");
}

static void ofd_flock(void) {
	int a = fresh("ofd");
	int b = open(path, O_RDWR);
	CHECK("ofd_flock", a >= 0 && b >= 0);
	/* OFD locks belong to the open file, so two opens in one process conflict. */
	struct flock l = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 0, .l_len = 1};
	CHECK("ofd_flock", fcntl(a, F_OFD_SETLK, &l) == 0);
	CHECK("ofd_flock", fcntl(b, F_OFD_SETLK, &l) < 0 && errno == EAGAIN);
	l.l_type = F_UNLCK;
	CHECK("ofd_flock", fcntl(a, F_OFD_SETLK, &l) == 0);
	/* flock: shared twice, then exclusive refused; a dup shares the lock. */
	CHECK("ofd_flock", flock(a, LOCK_SH) == 0 && flock(b, LOCK_SH) == 0);
	CHECK("ofd_flock", flock(a, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK);
	CHECK("ofd_flock", flock(b, LOCK_UN) == 0 && flock(a, LOCK_EX | LOCK_NB) == 0);
	int d = dup(a);
	close(a);
	CHECK("ofd_flock", flock(b, LOCK_SH | LOCK_NB) < 0 && errno == EWOULDBLOCK);
	close(d);
	CHECK("ofd_flock", flock(b, LOCK_EX | LOCK_NB) == 0);
	close(b);
	printf("ok ofd_flock\n");
}

/* A blocked F_SETLKW or flock wakes when the lock goes (design/
 * file-interface.md, Part 3): each round a child blocks on the lock the
 * parent holds, and runs once the parent lets it go, and not before. How
 * soon is the engine's, so this checks only that it happens: that the
 * wait is a waker and not a poll is src/kern/linuxnet.zig's case. */
static void lock_wake(void) {
	int fd = fresh("lockwake");
	CHECK("lock_wake", fd >= 0);
	for (int i = 0; i < 20; i++) {
		int fl = i & 1, p[2];
		CHECK("lock_wake", pipe(p) == 0);
		CHECK("lock_wake", fl ? flock(fd, LOCK_EX) == 0 : setlk(fd, F_SETLK, F_WRLCK, 0, 1) == 0);
		pid_t c = fork();
		if (c == 0) {
			int f = open(path, O_RDWR);
			if (f < 0) _exit(1);
			if (fl ? flock(f, LOCK_EX) != 0 : setlk(f, F_SETLKW, F_WRLCK, 0, 1) != 0) _exit(2);
			if (write(p[1], "x", 1) != 1) _exit(3);
			_exit(0);
		}
		close(p[1]);
		/* Still blocked while the parent holds it. */
		struct pollfd pf = {.fd = p[0], .events = POLLIN};
		CHECK("lock_wake", poll(&pf, 1, i == 0 ? 200 : 10) == 0);
		CHECK("lock_wake", fl ? flock(fd, LOCK_UN) == 0 : setlk(fd, F_SETLK, F_UNLCK, 0, 1) == 0);
		char b;
		CHECK("lock_wake", read(p[0], &b, 1) == 1);
		close(p[0]);
		CHECK("lock_wake", child_status(c) == 0);
	}
	close(fd);
	printf("ok lock_wake\n");
}

/* A flock goes with the last fd of its open file, even when that's a
 * child's close-on-exec copy that exec closes after the parent closed its
 * own (Zig's cache locks, held while it spawns clang). */
static void flock_exec(void) {
	int fd = fresh("flexec");
	int p[2];
	CHECK("flock_exec", fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && pipe(p) == 0);
	CHECK("flock_exec", flock(fd, LOCK_EX) == 0);
	pid_t c = fork();
	if (c == 0) {
		char b;
		close(p[1]);
		if (read(p[0], &b, 1) != 1) _exit(2);
		execl("/bin/true", "true", (char *)0);
		_exit(3);
	}
	close(p[0]);
	close(fd);
	CHECK("flock_exec", write(p[1], "x", 1) == 1);
	int st;
	CHECK("flock_exec", waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 0);
	close(p[1]);
	int g = open(path, O_RDWR);
	CHECK("flock_exec", g >= 0 && flock(g, LOCK_EX | LOCK_NB) == 0);
	close(g);
	printf("ok flock_exec\n");
}

/* A close-on-exec fd's O_NONBLOCK goes with it at exec: the new
 * program's next pipe or socket on that number is blocking. Cargo's
 * nonblocking close-on-exec fd became rustc's, and Rust's spawn read
 * EAGAIN from its blocking CLOEXEC socket. */
static void exec_flags_child(void) {
	int p[2];
	while (pipe2(p, 0) == 0 && p[0] != 60 && p[1] != 60 && p[1] < 60)
		;
	int fl = fcntl(60, F_GETFL);
	CHECK("exec_flags", fl >= 0 && (fl & O_NONBLOCK) == 0);
	printf("ok exec_flags\n");
}

static void exec_flags(void) {
	int sv[2];
	CHECK("exec_flags", socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, sv) == 0);
	CHECK("exec_flags", dup3(sv[0], 60, O_CLOEXEC) == 60 && fcntl(60, F_SETFL, O_NONBLOCK) == 0);
	CHECK("exec_flags", (fcntl(60, F_GETFL) & O_NONBLOCK) != 0);
	pid_t c = fork();
	if (c == 0) {
		execl("/proc/self/exe", "files", "exec_flags_child", (char *)0);
		_exit(3);
	}
	int st;
	CHECK("exec_flags", waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 0);
	close(60);
	close(sv[0]);
	close(sv[1]);
}

/* dup2 and F_DUPFD reach any fd under the limit, not only the next
 * few past the table, in a process that has opened nothing. */
static void dup_high(void) {
	CHECK("dup_high", dup2(1, 200) == 200 && fcntl(1, F_DUPFD, 300) == 300);
	CHECK("dup_high", fcntl(200, F_GETFD) == 0 && close(200) == 0 && close(300) == 0);
	printf("ok dup_high\n");
}

/* The memory calls with lengths and addresses near 2^64, which a guest
 * passes as it likes: each is Linux's error, not an overflow, which
 * aborted h9 in a safe build (h9's releases). */
static void mem_lens(void) {
	const unsigned long big = ~0UL, high = ~0UL & ~4095UL;
	char *m = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("mem_lens", m != MAP_FAILED);
	unsigned long a = (unsigned long)m;
	CHECK("mem_lens", syscall(SYS_munmap, a, big) < 0 && errno == EINVAL);
	CHECK("mem_lens", syscall(SYS_mprotect, a, big, PROT_READ) < 0 && errno == ENOMEM);
	CHECK("mem_lens", syscall(SYS_mprotect, high, 4096UL, PROT_READ) < 0 && errno == ENOMEM);
	/* EINVAL where the end wraps, ENOMEM past a 32-bit process's top,
	 * where h9's 64-bit sum doesn't wrap as i386 Linux's does. */
	CHECK("mem_lens", syscall(SYS_madvise, a, big, MADV_DONTNEED) < 0 && (errno == EINVAL || errno == ENOMEM));
	CHECK("mem_lens", syscall(SYS_madvise, high, 4096UL, MADV_DONTNEED) < 0 && (errno == EINVAL || errno == ENOMEM));
	unsigned char vec[2];
	CHECK("mem_lens", syscall(SYS_mincore, a, big, vec) < 0 && errno == ENOMEM);
#ifdef SYS_mmap2
	/* i386's SYS_mmap takes its arguments in memory. */
	const long sys_mmap = SYS_mmap2;
#else
	const long sys_mmap = SYS_mmap;
#endif
	CHECK("mem_lens", syscall(sys_mmap, 0UL, big - 100, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1L, 0L) == -1 && errno == ENOMEM);
	CHECK("mem_lens", syscall(SYS_mremap, a, big, 4096UL, MREMAP_MAYMOVE, 0UL) == -1 && (errno == EINVAL || errno == EFAULT));
	CHECK("mem_lens", syscall(SYS_mremap, a, high, 4096UL, MREMAP_MAYMOVE, 0UL) == -1 && errno == EFAULT);
	CHECK("mem_lens", syscall(SYS_mremap, a, 4096UL, high, MREMAP_MAYMOVE, 0UL) == -1 && errno == ENOMEM);
	void *b0 = (void *)syscall(SYS_brk, 0UL);
	CHECK("mem_lens", (void *)syscall(SYS_brk, big) == b0);
	/* What it had is still there. */
	m[0] = 1;
	m[4096] = 2;
	CHECK("mem_lens", m[0] == 1 && m[4096] == 2 && munmap(m, 8192) == 0);
	printf("ok mem_lens\n");
}

/* Offsets near 2^63, which a guest picks with lseek and pwrite64: a read
 * or write there is Linux's answer, not an overflow, which aborted h9 in
 * a safe build. */
static void big_offsets(void) {
	const off_t top = 0x7fffffffffffffffLL - 10;
	char buf[100] = {0};
	int z = open("/dev/zero", O_RDWR);
	CHECK("big_offsets", z >= 0);
	CHECK("big_offsets", lseek(z, top, SEEK_SET) == top);
	ssize_t r = read(z, buf, sizeof buf);
	CHECK("big_offsets", r == (ssize_t)sizeof buf || (r < 0 && (errno == EINVAL || errno == EOVERFLOW)));
	CHECK("big_offsets", lseek(z, top, SEEK_SET) == top);
	r = write(z, buf, sizeof buf);
	CHECK("big_offsets", r == (ssize_t)sizeof buf || (r < 0 && (errno == EINVAL || errno == EFBIG)));
	close(z);
	int fd = open("/tmp/big_offsets", O_CREAT | O_TRUNC | O_RDWR, 0644);
	CHECK("big_offsets", fd >= 0);
	r = pwrite(fd, buf, sizeof buf, top);
	CHECK("big_offsets", r < 0 && (errno == EFBIG || errno == EINVAL));
	CHECK("big_offsets", lseek(fd, top, SEEK_SET) == top);
	r = write(fd, buf, sizeof buf);
	CHECK("big_offsets", r < 0 && (errno == EFBIG || errno == EINVAL));
	CHECK("big_offsets", pread(fd, buf, sizeof buf, top) == 0);
	close(fd);
	unlink("/tmp/big_offsets");
	printf("ok big_offsets\n");
}

static void shared_map(void) {
	int fd = fresh("shm");
	/* SQLite's -shm: grown by writing its last byte, then mapped at an offset. */
	CHECK("shared_map", fd >= 0 && pwrite(fd, "", 1, 65535) == 1);
	char *m = mmap(0, 32768, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 32768);
	CHECK("shared_map", m != MAP_FAILED);
	strcpy(m, "parent");
	pid_t c = fork();
	if (c == 0) {
		/* A fresh mapping in the child sees the parent's store, and the parent sees the child's. */
		int f = open(path, O_RDWR);
		char *n = mmap(0, 65536, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
		if (n == MAP_FAILED || strcmp(n + 32768, "parent") != 0) _exit(1);
		strcpy(n + 32768 + 100, "child");
		/* read() sees what's mapped, and a pwrite reaches the mappings. */
		char b[8] = {0};
		if (pread(f, b, 6, 32768) != 6 || strcmp(b, "parent") != 0) _exit(2);
		if (pwrite(f, "pw", 2, 32768 + 200) != 2) _exit(3);
		_exit(0);
	}
	CHECK("shared_map", child_status(c) == 0);
	CHECK("shared_map", strcmp(m + 100, "child") == 0 && memcmp(m + 200, "pw", 2) == 0);
	CHECK("shared_map", munmap(m, 32768) == 0);
	close(fd);
	/* With every mapping gone, the file holds what they stored. */
	fd = open(path, O_RDONLY);
	char b[8] = {0};
	CHECK("shared_map", pread(fd, b, 5, 32768 + 100) == 5 && strcmp(b, "child") == 0);
	/* A writable shared mapping needs an fd open for reading and writing. */
	CHECK("shared_map", mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) == MAP_FAILED && errno == EACCES);
	close(fd);
	printf("ok shared_map\n");
}

/* Shared file mappings placed by MAP_FIXED anywhere, beside private
 * pages in the same MiB, as Wine maps its shared user data page at
 * 0x7ffe0000: they see the file's other mappings and its writes. */
static void fixed_shared(void) {
	int fd = fresh("fixed");
	CHECK("fixed_shared", fd >= 0 && ftruncate(fd, (2 << 20) + 16384) == 0);
	char *w = mmap(0, (2 << 20) + 16384, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	char *area = mmap(0, 4 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("fixed_shared", w != MAP_FAILED && area != MAP_FAILED);
	char *base = (char *)(((unsigned long)area + (1 << 20) - 1) & ~((1UL << 20) - 1));
	strcpy(base, "private");
	/* Two pages at file offset 4096, at base + 12 KiB. */
	char *fix = mmap(base + 0x3000, 8192, PROT_READ, MAP_SHARED | MAP_FIXED, fd, 4096);
	CHECK("fixed_shared", fix == base + 0x3000);
	strcpy(w + 4096, "one");
	strcpy(w + 8192, "two");
	CHECK("fixed_shared", strcmp(fix, "one") == 0 && strcmp(fix + 4096, "two") == 0 && strcmp(base, "private") == 0);
	CHECK("fixed_shared", pwrite(fd, "pw", 2, 8192 + 100) == 2 && memcmp(fix + 4096 + 100, "pw", 2) == 0);
	/* Three pages that cross a MiB in memory and a MiB of the file. */
	char *x = mmap(base + 0xff000, 0x3000, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0xfe000);
	CHECK("fixed_shared", x == base + 0xff000);
	strcpy(x + 0x2000, "across");
	CHECK("fixed_shared", strcmp(w + 0x100000, "across") == 0);
	strcpy(w + 0xfe000, "before");
	CHECK("fixed_shared", strcmp(x, "before") == 0);
	/* Across fork: the child's stores reach the parent's mappings, and its private page is its own. */
	pid_t c = fork();
	if (c == 0) {
		if (strcmp(fix, "one") != 0 || strcmp(x + 0x2000, "across") != 0) _exit(1);
		strcpy(w + 4096, "child");
		strcpy(x + 0x1000, "kid");
		strcpy(base, "kid");
		_exit(0);
	}
	CHECK("fixed_shared", child_status(c) == 0);
	CHECK("fixed_shared", strcmp(fix, "child") == 0 && strcmp(w + 0xff000, "kid") == 0 && strcmp(base, "private") == 0);
	/* Unmapping one page leaves the other, and its place is private memory again. */
	CHECK("fixed_shared", munmap(fix, 4096) == 0 && strcmp(fix + 4096, "two") == 0);
	CHECK("fixed_shared", mmap(fix, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == fix);
	strcpy(fix, "anon");
	CHECK("fixed_shared", strcmp(w + 4096, "child") == 0);
	CHECK("fixed_shared", munmap(fix, 8192) == 0 && munmap(x, 0x3000) == 0 && munmap(area, 4 << 20) == 0);
	CHECK("fixed_shared", munmap(w, (2 << 20) + 16384) == 0);
	/* The file kept the stores. */
	char b[8] = {0};
	CHECK("fixed_shared", pread(fd, b, 6, 0x100000) == 6 && strcmp(b, "across") == 0);
	close(fd);
	printf("ok fixed_shared\n");
}

/* A private mapping of a file mapped shared sees later writes to it
 * until a page is written, as on Linux: Wine reads wineserver's session
 * memory through one. */
static void private_sees(void) {
	int fd = fresh("cow");
	CHECK("private_sees", fd >= 0 && ftruncate(fd, 8192) == 0);
	char *w = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	char *r = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
	CHECK("private_sees", w != MAP_FAILED && r != MAP_FAILED);
	strcpy(w, "first");
	CHECK("private_sees", strcmp(r, "first") == 0);
	strcpy(r + 4096, "mine");
	strcpy(w + 4096, "theirs");
	strcpy(w, "second");
	CHECK("private_sees", strcmp(r, "second") == 0 && strcmp(r + 4096, "mine") == 0);
	/* A child sees the file through the pages neither wrote, and its write is its own. */
	pid_t c = fork();
	if (c == 0) {
		if (strcmp(r, "second") != 0 || strcmp(r + 4096, "mine") != 0) _exit(1);
		strcpy(r, "child");
		if (strcmp(w, "second") != 0) _exit(2);
		_exit(0);
	}
	CHECK("private_sees", child_status(c) == 0 && strcmp(r, "second") == 0);
	/* A read() into the mapping writes the process's own copy, not the file. */
	CHECK("private_sees", pwrite(fd, "zz", 2, 100) == 2 && pread(fd, r, 2, 100) == 2);
	strcpy(w, "third");
	CHECK("private_sees", memcmp(r, "zz", 2) == 0 && strcmp(w, "third") == 0);
	CHECK("private_sees", munmap(r, 8192) == 0 && munmap(w, 8192) == 0);
	char b[8] = {0};
	CHECK("private_sees", pread(fd, b, 5, 0) == 5 && strcmp(b, "third") == 0);
	close(fd);
	printf("ok private_sees\n");
}

/* arch_prctl's GS base, where 64-bit Wine keeps the Windows TEB. */
static void gs_base(void) {
#if defined(__x86_64__)
	static long slot[2] = {1234, 5678};
	long got = 0;
	unsigned long base = 0;
	CHECK("gs_base", syscall(SYS_arch_prctl, 0x1001, slot) == 0);
	getpid();
	__asm__ volatile("movq %%gs:8, %0" : "=r"(got));
	CHECK("gs_base", got == 5678);
	CHECK("gs_base", syscall(SYS_arch_prctl, 0x1004, &base) == 0 && base == (unsigned long)slot);
	pid_t c = fork();
	if (c == 0) {
		long v = 0;
		__asm__ volatile("movq %%gs:0, %0" : "=r"(v));
		_exit(v == 1234 ? 0 : 1);
	}
	CHECK("gs_base", child_status(c) == 0);
#endif
	printf("ok gs_base\n");
}

/* An fsync and an fdatasync of a file in $DIR, which the [file-interface]
 * case puts on a .L mount whose server counts its Tfsyncs. */
static void fsync_file(void) {
	int fd = fresh("fsyncf");
	CHECK("fsync_file", fd >= 0 && write(fd, "x", 1) == 1 && fsync(fd) == 0 && fdatasync(fd) == 0);
	close(fd);
	printf("ok fsync_file\n");
}

/* chmod, truncate, and utimensat on a file in $DIR, which the
 * [file-interface] case puts on a .L mount: each is the device's setattr,
 * so the server keeps a time's nanoseconds, which a wstat can't carry. */
static void setattr_ns(void) {
	int fd = fresh("setattrf");
	CHECK("setattr_ns", fd >= 0 && write(fd, "hello", 5) == 5);
	struct timespec ts[2] = {{.tv_nsec = UTIME_OMIT}, {.tv_sec = 1234567890, .tv_nsec = 123456789}};
	CHECK("setattr_ns", utimensat(AT_FDCWD, path, ts, 0) == 0);
	CHECK("setattr_ns", chmod(path, 0600) == 0 && truncate(path, 3) == 0);
	struct stat st;
	CHECK("setattr_ns", stat(path, &st) == 0);
	CHECK("setattr_ns", (st.st_mode & 0777) == 0600 && st.st_size == 3);
	CHECK("setattr_ns", st.st_mtim.tv_sec == 1234567890 && st.st_mtim.tv_nsec == 123456789);
	ts[1].tv_nsec = 5;
	CHECK("setattr_ns", futimens(fd, ts) == 0 && ftruncate(fd, 1) == 0 && fchmod(fd, 0640) == 0);
	CHECK("setattr_ns", fstat(fd, &st) == 0);
	CHECK("setattr_ns", (st.st_mode & 0777) == 0640 && st.st_size == 1 && st.st_mtim.tv_nsec == 5);
	close(fd);
	printf("ok setattr_ns\n");
}

/* An open file's fstat is its path's stat: the same inode, size, and
 * times to the nanosecond, change time too. git records a file's fstat
 * and checks its stat later, and died "shallow file has changed since we
 * read it" when an fstat through a union had whole seconds. */
static void fstat_stat(void) {
	int fd = fresh("fstatf");
	CHECK("fstat_stat", fd >= 0 && write(fd, "hello", 5) == 5);
	struct stat a, b;
	CHECK("fstat_stat", fstat(fd, &a) == 0 && stat(path, &b) == 0);
	CHECK("fstat_stat", a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size);
	CHECK("fstat_stat", a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec);
	CHECK("fstat_stat", a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec);
	close(fd);
	unlink(path);
	printf("ok fstat_stat\n");
}

static void fsync_rusage(void) {
	int fd = fresh("sync");
	CHECK("fsync_rusage", fd >= 0 && write(fd, "x", 1) == 1 && fsync(fd) == 0 && fdatasync(fd) == 0);
	close(fd);
	pid_t c = fork();
	if (c == 0) {
		struct timespec t0, t;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		volatile unsigned long x = 0;
		do {
			for (int i = 0; i < 100000; i++) x += i;
			clock_gettime(CLOCK_MONOTONIC, &t);
		} while ((t.tv_sec - t0.tv_sec) * 1000 + (t.tv_nsec - t0.tv_nsec) / 1000000 < 300);
		_exit(0);
	}
	int st;
	struct rusage ru;
	CHECK("fsync_rusage", wait4(c, &st, 0, &ru) == c);
	CHECK("fsync_rusage", ru.ru_utime.tv_sec * 1000000 + ru.ru_utime.tv_usec + ru.ru_stime.tv_sec * 1000000 + ru.ru_stime.tv_usec > 0);
	struct rusage ch;
	CHECK("fsync_rusage", getrusage(RUSAGE_CHILDREN, &ch) == 0 && ch.ru_utime.tv_sec * 1000000 + ch.ru_utime.tv_usec + ch.ru_stime.tv_sec * 1000000 + ch.ru_stime.tv_usec > 0);
	struct rusage self;
	CHECK("fsync_rusage", getrusage(RUSAGE_SELF, &self) == 0 && self.ru_maxrss > 0);
	printf("ok fsync_rusage\n");
}

static void dir_sync(void) {
	/* PostgreSQL's durable_rename: write, fsync, rename, fsync the directory. */
	const char *d = getenv("DIR");
	if (!d) d = "/tmp";
	int fd = fresh("dsync.tmp");
	char tmp[256];
	snprintf(tmp, sizeof tmp, "%s", path);
	snprintf(path, sizeof path, "%s/dsync", d);
	CHECK("dir_sync", fd >= 0 && write(fd, "x", 1) == 1 && fsync(fd) == 0 && rename(tmp, path) == 0);
	close(fd);
	int dfd = open(d, O_RDONLY | O_DIRECTORY);
	CHECK("dir_sync", dfd >= 0);
	CHECK("dir_sync", fsync(dfd) == 0 && fdatasync(dfd) == 0 && syncfs(dfd) == 0);
	close(dfd);
	sync();
	CHECK("dir_sync", syncfs(-1) < 0 && errno == EBADF);
	CHECK("dir_sync", fsync(dfd) < 0 && errno == EBADF);
	unlink(path);
	printf("ok dir_sync\n");
}

static void sync_open(void) {
	/* PostgreSQL's wal_sync_method open_datasync and open_sync: writes
	 * through an fd opened O_DSYNC or O_SYNC are on disk when they return. */
	int fd = fresh("odsync");
	close(fd);
	fd = open(path, O_RDWR | O_DSYNC);
	CHECK("sync_open", fd >= 0);
	int fl = fcntl(fd, F_GETFL);
	CHECK("sync_open", (fl & O_DSYNC) == O_DSYNC && (fl & O_SYNC) != O_SYNC);
	struct iovec iov[2] = {{"cd", 2}, {"ef", 2}};
	CHECK("sync_open", write(fd, "ab", 2) == 2 && writev(fd, iov, 2) == 4 && pwrite(fd, "gh", 2, 6) == 2);
	/* F_SETFL can't change them, on Linux as here. */
	CHECK("sync_open", fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
	fl = fcntl(fd, F_GETFL);
	CHECK("sync_open", (fl & O_DSYNC) == O_DSYNC && (fl & O_NONBLOCK) == O_NONBLOCK);
	CHECK("sync_open", fcntl(fd, F_SETFL, 0) == 0 && (fcntl(fd, F_GETFL) & O_DSYNC) == O_DSYNC);
	int d = dup(fd);
	CHECK("sync_open", d >= 0 && (fcntl(d, F_GETFL) & O_DSYNC) == O_DSYNC && close(d) == 0);
	char b[16];
	CHECK("sync_open", pread(fd, b, sizeof b, 0) == 8 && memcmp(b, "abcdefgh", 8) == 0);
	close(fd);
	fd = fresh("osync");
	close(fd);
	fd = open(path, O_WRONLY | O_SYNC | O_APPEND);
	CHECK("sync_open", fd >= 0 && (fcntl(fd, F_GETFL) & O_SYNC) == O_SYNC && write(fd, "x", 1) == 1);
	close(fd);
	fd = fresh("plain");
	CHECK("sync_open", fd >= 0 && (fcntl(fd, F_GETFL) & (O_DSYNC | O_SYNC)) == 0 && write(fd, "x", 1) == 1);
	close(fd);
	printf("ok sync_open\n");
}

static void read_cache(void) {
	int fd = fresh("cache");
	char page[4096];
	for (int i = 0; i < 64; i++) {
		memset(page, 'a' + i % 26, sizeof page);
		CHECK("read_cache", write(fd, page, sizeof page) == sizeof page);
	}
	/* Page-by-page reads, then a write through another fd: the next read sees it. */
	char b[4096];
	for (int i = 0; i < 64; i++)
		CHECK("read_cache", pread(fd, b, sizeof b, i * 4096) == 4096 && b[0] == 'a' + i % 26 && b[4095] == b[0]);
	int w = open(path, O_WRONLY);
	CHECK("read_cache", pwrite(w, "ZZ", 2, 4096 * 3 + 10) == 2);
	CHECK("read_cache", pread(fd, b, 4, 4096 * 3 + 9) == 4 && memcmp(b, "dZZd", 4) == 0);
	/* A read past the end, and a truncate. */
	CHECK("read_cache", pread(fd, b, 100, 64 * 4096 - 50) == 50);
	CHECK("read_cache", ftruncate(w, 4096) == 0 && pread(fd, b, 10, 8192) == 0);
	close(w);
	close(fd);
	printf("ok read_cache\n");
}

static void falloc(void) {
	/* PostgreSQL grows relations with posix_fallocate. */
	int fd = fresh("falloc");
	struct stat st;
	CHECK("falloc", fd >= 0 && write(fd, "abc", 3) == 3);
	CHECK("falloc", posix_fallocate(fd, 0, 65536) == 0 && fstat(fd, &st) == 0 && st.st_size == 65536);
	CHECK("falloc", fallocate(fd, FALLOC_FL_KEEP_SIZE, 0, 1 << 20) == 0 && fstat(fd, &st) == 0 && st.st_size == 65536);
	CHECK("falloc", fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, 0, 4096) < 0 && errno == EOPNOTSUPP);
	char b[4];
	CHECK("falloc", pread(fd, b, 4, 0) == 4 && memcmp(b, "abc", 4) == 0);
	/* A lock from SEEK_END is relative to that length. */
	struct flock l = {.l_type = F_WRLCK, .l_whence = SEEK_END, .l_start = -1, .l_len = 1};
	CHECK("falloc", fcntl(fd, F_SETLK, &l) == 0);
	l.l_whence = SEEK_SET;
	l.l_start = 0;
	l.l_len = 0;
	CHECK("falloc", fcntl(fd, F_GETLK, &l) == 0 && l.l_type == F_UNLCK);
	close(fd);
	printf("ok falloc\n");
}

/* Redis's AOF moves its rewrite from its dir into appendonlydir, over an
 * existing file. In a host tree it's the host's rename; in an overlay
 * (/tmp) it's a move in memory, which Zig's cache needs for directories
 * too: each entry is made in tmp/ and renamed into o/. */
static void rename_across(void) {
	const char *d = getenv("DIR");
	char a[300], b[300], f[300], g[300], s[300], t[300], u[300];
	snprintf(a, sizeof a, "%s/ra", d ? d : "/tmp");
	snprintf(b, sizeof b, "%s/rb", d ? d : "/tmp");
	snprintf(f, sizeof f, "%s/f", a);
	snprintf(g, sizeof g, "%s/g", b);
	snprintf(s, sizeof s, "%s/sub", a);
	snprintf(t, sizeof t, "%s/sub", b);
	snprintf(u, sizeof u, "%s/sub/in", b);
	mkdir(a, 0755);
	mkdir(b, 0755);
	int fd = open(f, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	CHECK("rename_across", fd >= 0 && write(fd, "new", 3) == 3 && close(fd) == 0);
	fd = open(g, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	CHECK("rename_across", fd >= 0 && write(fd, "old!", 4) == 4 && close(fd) == 0);
	char buf[8] = {0};
	CHECK("rename_across", rename(f, g) == 0 && access(f, F_OK) < 0);
	fd = open(g, O_RDONLY);
	CHECK("rename_across", fd >= 0 && read(fd, buf, sizeof buf) == 3 && memcmp(buf, "new", 3) == 0);
	close(fd);
	CHECK("rename_across", rename(g, f) == 0 && unlink(f) == 0);
	/* A directory with a file in it, and not into itself. */
	CHECK("rename_across", mkdir(s, 0755) == 0);
	snprintf(f, sizeof f, "%s/in", s);
	fd = open(f, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	CHECK("rename_across", fd >= 0 && close(fd) == 0);
	CHECK("rename_across", rename(s, t) == 0 && access(s, F_OK) < 0 && access(u, F_OK) == 0);
	snprintf(g, sizeof g, "%s/sub/x", b);
	CHECK("rename_across", rename(b, g) < 0 && errno == EINVAL);
	CHECK("rename_across", unlink(u) == 0 && rmdir(t) == 0);
	/* Zig's cache: renameat from tmp/'s fd into o/'s, then ftruncate and
	 * fchmod of the output it still has open. */
	int da = open(a, O_RDONLY | O_DIRECTORY), db = open(b, O_RDONLY | O_DIRECTORY);
	CHECK("rename_across", da >= 0 && db >= 0);
	fd = openat(da, "out", O_RDWR | O_CREAT | O_TRUNC, 0644);
	CHECK("rename_across", fd >= 0 && write(fd, "0123456789", 10) == 10);
	CHECK("rename_across", renameat(da, "out", db, "out") == 0 && faccessat(db, "out", F_OK, 0) == 0);
	struct stat st;
	CHECK("rename_across", ftruncate(fd, 4) == 0 && fchmod(fd, 0755) == 0 && fstat(fd, &st) == 0 && st.st_size == 4);
	CHECK("rename_across", fstatat(db, "out", &st, 0) == 0 && st.st_size == 4 && (st.st_mode & 0777) == 0755);
	close(fd);
	CHECK("rename_across", unlinkat(db, "out", 0) == 0);
	close(da);
	close(db);
	CHECK("rename_across", rmdir(a) == 0 && rmdir(b) == 0);
	printf("ok rename_across\n");
}

/* A file its owner can't read or write (mode 0000) can still have its
 * times and mode set, and be renamed, as apk does writing etc/shadow: it
 * creates a mode-0000 temporary, sets its times, and renames it into place.
 * On a host tree h9 mustn't need to open the host file for those. */
static void mode_zero(void) {
	const char *d = getenv("DIR");
	char a[300], b[300], c[300], sub[300];
	snprintf(a, sizeof a, "%s/z.tmp", d ? d : "/tmp");
	snprintf(b, sizeof b, "%s/z", d ? d : "/tmp");
	snprintf(sub, sizeof sub, "%s/zd", d ? d : "/tmp");
	snprintf(c, sizeof c, "%s/zd/z", d ? d : "/tmp");
	unlink(a);
	unlink(b);
	unlink(c);
	rmdir(sub);
	int fd = open(a, O_WRONLY | O_CREAT | O_EXCL, 0);
	CHECK("mode_zero", fd >= 0 && write(fd, "root:*:1::::::\n", 15) == 15 && close(fd) == 0);
	struct stat st;
	CHECK("mode_zero", stat(a, &st) == 0 && (st.st_mode & 0777) == 0 && st.st_size == 15);
	struct timespec ts[2] = {{.tv_sec = 1000000000}, {.tv_sec = 1234567890}};
	CHECK("mode_zero", utimensat(AT_FDCWD, a, ts, 0) == 0);
	CHECK("mode_zero", stat(a, &st) == 0 && st.st_mtime == 1234567890);
	CHECK("mode_zero", chmod(a, 0) == 0);
	CHECK("mode_zero", rename(a, b) == 0 && access(a, F_OK) < 0);
	CHECK("mode_zero", stat(b, &st) == 0 && (st.st_mode & 0777) == 0 && st.st_mtime == 1234567890);
	CHECK("mode_zero", mkdir(sub, 0755) == 0 && rename(b, c) == 0 && access(b, F_OK) < 0);
	CHECK("mode_zero", chmod(c, 0640) == 0 && stat(c, &st) == 0 && (st.st_mode & 0777) == 0640 && st.st_size == 15);
	CHECK("mode_zero", unlink(c) == 0 && rmdir(sub) == 0);
	printf("ok mode_zero\n");
}

/* On arm64, EL0 reads of the ID registers are emulated, as Linux does and
 * HWCAP_CPUID says: Zig and LLVM read them to pick the host CPU. */
static void id_regs(void) {
#if defined(__aarch64__)
	CHECK("id_regs", (getauxval(AT_HWCAP) & (1 << 11)) != 0);
	unsigned long midr, mpidr, isar0, pfr0;
	__asm__ volatile("mrs %0, midr_el1" : "=r"(midr));
	__asm__ volatile("mrs %0, mpidr_el1" : "=r"(mpidr));
	__asm__ volatile("mrs %0, id_aa64isar0_el1" : "=r"(isar0));
	__asm__ volatile("mrs %0, id_aa64pfr0_el1" : "=r"(pfr0));
	/* HVF's trap is emulated with Armv8.0's values; the emulator's CPU
	 * answers for itself. Either way MIDR is an Armv8 part with
	 * architecture 0xf, and MPIDR has its RES1 bit. */
	(void)isar0;
	(void)pfr0;
	CHECK("id_regs", (midr >> 16 & 0xf) == 0xf && (mpidr & 0x80000000) != 0);
#endif
	printf("ok id_regs\n");
}

/* On arm64, each feature AT_HWCAP and AT_HWCAP2 name runs at EL0, and
 * the ID registers say the same features, field by field, as Linux's do:
 * on HVF and KVM, they're the host CPU's. A feature the CPU hasn't is
 * SIGILL here, which names it. */
#if defined(__aarch64__)
#include <setjmp.h>
static sigjmp_buf hw_jb;
static void hw_ill(int sig) {
	(void)sig;
	siglongjmp(hw_jb, 1);
}
struct hwfeat {
	const char *name;
	int word, bit;
	int reg; /* index into regs below, or -1 */
	int shift, min, sgn;
	unsigned insn; /* run with x9 at a zeroed, aligned buffer; 0 for none */
};
static const struct hwfeat hwfeats[] = {
	{"fp", 0, 0, 0, 16, 0, 1, 0},
	{"asimd", 0, 1, 0, 20, 0, 1, 0},
	{"aes", 0, 3, 2, 4, 1, 0, 0x4e284820},
	{"pmull", 0, 4, 2, 4, 2, 0, 0x0ee2e020},
	{"sha1", 0, 5, 2, 8, 1, 0, 0x5e280820},
	{"sha2", 0, 6, 2, 12, 1, 0, 0x5e024020},
	{"crc32", 0, 7, 2, 16, 1, 0, 0x1acb514a},
	{"atomics", 0, 8, 2, 20, 2, 0, 0xb8ea012b},
	{"fphp", 0, 9, 0, 16, 1, 1, 0x1ee22820},
	{"asimdhp", 0, 10, 0, 20, 1, 1, 0x4e421420},
	{"asimdrdm", 0, 12, 2, 28, 1, 0, 0x6e828420},
	{"jscvt", 0, 13, 3, 12, 1, 0, 0x1e7e000a},
	{"fcma", 0, 14, 3, 16, 1, 0, 0x6e82c420},
	{"lrcpc", 0, 15, 3, 20, 1, 0, 0x38bfc12a},
	{"dcpop", 0, 16, 3, 0, 1, 0, 0xd50b7c29},
	{"sha3", 0, 17, 2, 32, 1, 0, 0xce020c20},
	{"sm3", 0, 18, 2, 36, 1, 0, 0xce420c20},
	{"sm4", 0, 19, 2, 40, 1, 0, 0xcec08420},
	{"asimddp", 0, 20, 2, 44, 1, 0, 0x4e829420},
	{"sha512", 0, 21, 2, 12, 2, 0, 0xce628020},
	{"asimdfhm", 0, 23, 2, 48, 1, 0, 0x0e22ec20},
	{"dit", 0, 24, 0, 48, 1, 0, 0xd503405f},
	{"uscat", 0, 25, 6, 32, 1, 0, 0},
	{"ilrcpc", 0, 26, 3, 20, 2, 0, 0x9940012a},
	{"flagm", 0, 27, 2, 52, 1, 0, 0xd500401f},
	{"ssbs", 0, 28, 1, 4, 2, 0, 0xd503403f},
	{"sb", 0, 29, 3, 36, 1, 0, 0xd50330ff},
	{"dcpodp", 1, 0, 3, 0, 2, 0, 0xd50b7d29},
	{"flagm2", 1, 7, 2, 52, 2, 0, 0xd500405f},
	{"frint", 1, 8, 3, 32, 1, 0, 0x1e284020},
	{"i8mm", 1, 13, 3, 52, 1, 0, 0x4e82a420},
	{"bf16", 1, 14, 3, 44, 1, 0, 0x6e42fc20},
	{"dgh", 1, 15, 3, 48, 1, 0, 0xd50320df},
	{"rng", 1, 16, 2, 60, 1, 0, 0xd53b240a},
	{"afp", 1, 20, 5, 44, 1, 0, 0},
	{"rpres", 1, 21, 4, 4, 1, 0, 0},
	{"ebf16", 1, 32, 3, 44, 2, 0, 0},
	{"cssc", 1, 34, 4, 52, 1, 0, 0xdac0214a},
	{"rprfm", 1, 35, 4, 48, 1, 0, 0xf8aa4938},
	{"hbc", 1, 44, 4, 20, 1, 0, 0x54000030},
	{"lrcpc3", 1, 46, 3, 20, 3, 0, 0x994b192a},
	{"lse128", 1, 47, 2, 20, 3, 0, 0x192b112a},
};
/* Runs one instruction, from a page of its own, as the CPU decodes it. */
static int hw_run(unsigned insn, void *buf) {
	static unsigned *code;
	if (!code) {
		code = mmap(0, 4096, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (code == MAP_FAILED) return -1;
	}
	code[0] = insn;
	code[1] = 0xd65f03c0; /* ret */
	__builtin___clear_cache((char *)code, (char *)(code + 2));
	register void *x9 __asm__("x9") = buf;
	__asm__ volatile("blr %1" : "+r"(x9) : "r"(code) : "x10", "x11", "x30", "v0", "v1", "v2", "v3", "cc", "memory");
	return 0;
}
#endif

static void hwcaps(void) {
#if defined(__aarch64__)
	unsigned long caps[2] = {getauxval(AT_HWCAP), getauxval(AT_HWCAP2)};
	unsigned long regs[7];
	/* PFR0, PFR1, ISAR0, ISAR1, ISAR2, MMFR1, MMFR2 */
	__asm__ volatile("mrs %0, s3_0_c0_c4_0" : "=r"(regs[0]));
	__asm__ volatile("mrs %0, s3_0_c0_c4_1" : "=r"(regs[1]));
	__asm__ volatile("mrs %0, s3_0_c0_c6_0" : "=r"(regs[2]));
	__asm__ volatile("mrs %0, s3_0_c0_c6_1" : "=r"(regs[3]));
	__asm__ volatile("mrs %0, s3_0_c0_c6_2" : "=r"(regs[4]));
	__asm__ volatile("mrs %0, s3_0_c0_c7_1" : "=r"(regs[5]));
	__asm__ volatile("mrs %0, s3_0_c0_c7_2" : "=r"(regs[6]));
	static unsigned long buf[8] __attribute__((aligned(16)));
	int bad = 0;
	struct sigaction sa = {.sa_handler = hw_ill}, old;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGILL, &sa, &old);
	for (unsigned i = 0; i < sizeof hwfeats / sizeof hwfeats[0]; i++) {
		const struct hwfeat *f = &hwfeats[i];
		int has = (caps[f->word] >> f->bit) & 1;
		int field = (regs[f->reg] >> f->shift) & 0xf;
		if (f->sgn && field >= 8) field -= 16;
		if (has != (field >= f->min)) {
			printf("FAIL hwcaps: %s is %d in AT_HWCAP%s but its ID field is %d\n", f->name, has, f->word ? "2" : "", field);
			failed = bad = 1;
			break;
		}
		if (!has || !f->insn) continue;
		memset(buf, 0, sizeof buf);
		if (sigsetjmp(hw_jb, 1)) {
			printf("FAIL hwcaps: %s is in AT_HWCAP%s but SIGILL\n", f->name, f->word ? "2" : "");
			failed = bad = 1;
			break;
		}
		hw_run(f->insn, buf);
	}
	sigaction(SIGILL, &old, 0);
	if (bad) return;
	/* /proc/cpuinfo names the same features. */
	FILE *fp = fopen("/proc/cpuinfo", "r");
	CHECK("hwcaps", fp != NULL);
	char line[1024];
	int seen = 0;
	while (fgets(line, sizeof line, fp)) {
		if (strncmp(line, "Features", 8)) continue;
		seen = 1;
		for (unsigned i = 0; i < sizeof hwfeats / sizeof hwfeats[0]; i++) {
			const struct hwfeat *f = &hwfeats[i];
			char want[32];
			snprintf(want, sizeof want, " %s ", f->name);
			char *nl = strchr(line, '\n');
			if (nl) *nl = ' ';
			char *colon = strchr(line, ':');
			int named = colon && strstr(colon, want) != NULL;
			int has = (caps[f->word] >> f->bit) & 1;
			if (named != has) {
				printf("FAIL hwcaps: cpuinfo %s %s\n", named ? "names" : "leaves out", f->name);
				failed = 1;
				fclose(fp);
				return;
			}
		}
		break;
	}
	fclose(fp);
	CHECK("hwcaps", seen);
#endif
	printf("ok hwcaps\n");
}

/* On x86-64, CPUID shows no AVX feature, in any leaf, when it shows no
 * AVX: KVM and the emulator hide AVX, and Zig takes AVX10 (leaf 0x24)
 * on its own. The sud engine runs on the host's CPU, which has it or
 * hasn't. */
/* An INT3, or a BRK on arm64, is SIGTRAP to a handler, which returns
 * past it: x86 leaves the PC after INT3, and arm64 at the BRK (Go's
 * runtime injects debugger calls this way: TestDebugCall). */
static volatile int trapped;

static void ontrap(int sig, siginfo_t *si, void *p) {
	(void)si;
#if defined(__aarch64__)
	((ucontext_t *)p)->uc_mcontext.pc += 4;
#else
	(void)p;
#endif
	trapped = sig;
}

static void sigtrap(void) {
	struct sigaction sa = {0};
	sa.sa_sigaction = ontrap;
	sa.sa_flags = SA_SIGINFO;
	CHECK("sigtrap", sigaction(SIGTRAP, &sa, 0) == 0);
#if defined(__aarch64__)
	__asm__ volatile("brk #0");
#else
	__asm__ volatile("int3");
#endif
	CHECK("sigtrap", trapped == SIGTRAP);
	printf("ok sigtrap\n");
}

/* On arm64, an exclusive load at an address its size doesn't divide
 * takes an alignment fault: SIGBUS with BUS_ADRALN and the address in
 * si_addr, as on Linux, and a handler that steps past the instruction
 * goes on. Without a handler it kills with SIGBUS. FEX-Emu relies on
 * this for x86's unaligned locked accesses. */
#if defined(__aarch64__)
static volatile int bus_sig, bus_code;
static void *volatile bus_addr;
static void onbus(int sig, siginfo_t *si, void *ctx) {
	ucontext_t *uc = ctx;
	bus_sig = sig;
	bus_code = si->si_code;
	bus_addr = si->si_addr;
	uc->uc_mcontext.pc += 4;
}

static void ldaxr(void *a) {
	unsigned long v;
	__asm__ volatile("ldaxr %0, [%1]\n\tclrex" : "=&r"(v) : "r"(a) : "memory");
	(void)v;
}
#endif

static void unaligned(void) {
#if defined(__aarch64__)
	static _Alignas(16) unsigned char buf[64];
	/* Eight bytes from 15 cross the 16-byte line at 16. */
	void *a = buf + 15;
	struct sigaction sa = {0};
	sa.sa_sigaction = onbus;
	sa.sa_flags = SA_SIGINFO;
	CHECK("unaligned", sigaction(SIGBUS, &sa, 0) == 0);
	for (int i = 0; i < 2; i++) {
		bus_sig = bus_code = 0;
		bus_addr = 0;
		ldaxr(a);
		CHECK("unaligned", bus_sig == SIGBUS && bus_code == BUS_ADRALN && bus_addr == a);
	}
	/* An aligned one is no fault. */
	bus_sig = 0;
	ldaxr(buf + 16);
	CHECK("unaligned", bus_sig == 0);
	pid_t c = fork();
	if (c == 0) {
		signal(SIGBUS, SIG_DFL);
		ldaxr(a);
		_exit(0);
	}
	int st;
	CHECK("unaligned", waitpid(c, &st, 0) == c && WIFSIGNALED(st) && WTERMSIG(st) == SIGBUS);
	signal(SIGBUS, SIG_DFL);
#endif
	printf("ok unaligned\n");
}

/* The user address space is 48 bits on arm64 and 47 on amd64, as
 * Linux gives them with 4 KiB pages: the stack is near the top, a hint
 * that fits is taken, and an address past the top can't be mapped.
 * FEX-Emu probes for 48 bits this way. */
static void va_bits(void) {
#if defined(__aarch64__) || defined(__x86_64__)
#if defined(__aarch64__)
	const unsigned long top = 1ul << 48;
#else
	const unsigned long top = 1ul << 47;
#endif
	int local;
	unsigned long sp = (unsigned long)&local;
	CHECK("va_bits", sp < top && sp > top / 2);
	void *a = mmap(0, 1 << 16, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("va_bits", a != MAP_FAILED && (unsigned long)a > top / 2 && (unsigned long)a < top);
	munmap(a, 1 << 16);
	void *want = (void *)(top - (1ul << 40));
	a = mmap(want, 1 << 16, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("va_bits", a == want);
	*(volatile char *)a = 1;
	munmap(a, 1 << 16);
	/* An address just under the top maps (between the stack and mmap's
	 * base), and the top itself doesn't. */
	a = mmap((void *)(top - (1ul << 26)), 1 << 12, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
	CHECK("va_bits", a == (void *)(top - (1ul << 26)));
	munmap(a, 1 << 12);
	errno = 0;
	a = mmap((void *)top, 1 << 12, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
	CHECK("va_bits", a == MAP_FAILED && errno == ENOMEM);
	/* A reservation of an eighth of the space (16 or 32 TiB), as FEX-Emu
	 * makes of the top half on arm64: made, used a page of, and unmapped
	 * at once. */
	char *r = mmap((void *)(top / 2), top / 8, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE | MAP_FIXED_NOREPLACE, -1, 0);
	CHECK("va_bits", r == (char *)(top / 2));
	CHECK("va_bits", mprotect(r + (1ul << 40), 1 << 12, PROT_READ | PROT_WRITE) == 0);
	r[(1ul << 40) + 1] = 7;
	CHECK("va_bits", munmap(r, top / 8) == 0);
#endif
	printf("ok va_bits\n");
}

/* The vDSO's clock, where the engine gives one (linux/vclock.zig),
 * agrees with the syscall's: libc's clock_gettime and gettimeofday
 * (musl's take the vDSO's when it has them) read the same clocks as
 * SYS_clock_gettime, within a millisecond, and never go back. The
 * [linux-personality] case counts the syscalls this makes. */
#ifndef SYS_clock_gettime
#define SYS_clock_gettime SYS_clock_gettime64 /* i386, with musl's 64-bit time_t */
#endif

static long long tsns(const struct timespec *t) {
	return t->tv_sec * 1000000000LL + t->tv_nsec;
}

static void vdso_clock(void) {
	struct timespec a, b, c, prev = {0, 0};
	for (int i = 0; i < 100000; i++) {
		CHECK("vdso_clock", clock_gettime(CLOCK_MONOTONIC, &a) == 0);
		CHECK("vdso_clock", tsns(&a) >= tsns(&prev));
		prev = a;
	}
	const clockid_t ids[] = {CLOCK_MONOTONIC, CLOCK_REALTIME, CLOCK_BOOTTIME};
	for (int i = 0; i < 30; i++) {
		clockid_t id = ids[i % 3];
		CHECK("vdso_clock", clock_gettime(id, &a) == 0);
		CHECK("vdso_clock", syscall(SYS_clock_gettime, id, &b) == 0);
		CHECK("vdso_clock", clock_gettime(id, &c) == 0);
		CHECK("vdso_clock", tsns(&a) <= tsns(&b) + 1000000 && tsns(&b) <= tsns(&c) + 1000000);
	}
	struct timeval tv;
	CHECK("vdso_clock", gettimeofday(&tv, 0) == 0 && syscall(SYS_clock_gettime, CLOCK_REALTIME, &b) == 0);
	long long d = tv.tv_sec * 1000000000LL + tv.tv_usec * 1000LL - tsns(&b);
	CHECK("vdso_clock", d < 1000000 && d > -1000000);
	printf("ok vdso_clock\n");
}

static void cpuid_avx(void) {
#if defined(__x86_64__)
	unsigned a, b, c, d, max;
	__asm__ volatile("cpuid" : "=a"(max), "=b"(b), "=c"(c), "=d"(d) : "a"(0), "c"(0));
	__asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(1), "c"(0));
	if (!(c & (1u << 28))) {
		if (max >= 7) {
			__asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(7), "c"(0));
			CHECK("cpuid_avx", !(b & (1u << 5)) && !(b & (1u << 16)));
			if (a >= 1) {
				__asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(7), "c"(1));
				CHECK("cpuid_avx", !(a & ((1u << 4) | (1u << 23))) && !(d & ((1u << 4) | (1u << 5) | (1u << 10) | (1u << 19))));
			}
		}
		if (max >= 0x24) {
			__asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(0x24), "c"(0));
			CHECK("cpuid_avx", b == 0);
		}
	}
#endif
	printf("ok cpuid_avx\n");
}

/* MADV_FREE is EINVAL, as before Linux 4.5, and DONTNEED still zeroes. */
static void madv_free(void) {
	char *m = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("madv_free", m != MAP_FAILED);
	m[0] = 1;
	CHECK("madv_free", madvise(m, 4096, 8 /* MADV_FREE */) < 0 && errno == EINVAL);
	CHECK("madv_free", m[0] == 1 && madvise(m, 4096, MADV_DONTNEED) == 0 && m[0] == 0);
	munmap(m, 4096);
	printf("ok madv_free\n");
}

/* MADV_DONTNEED over whole 1 MiB chunks frees them, so h9's resident
 * size (which ru_maxrss reports) goes down, and the pages read zero and
 * can be written again. */
static long rss_kb(void) {
	struct rusage ru;
	return getrusage(RUSAGE_SELF, &ru) == 0 ? ru.ru_maxrss : -1;
}

static void madv_release(void) {
	const size_t size = 8 << 20;
	char *m = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("madv_release", m != MAP_FAILED);
	long before = rss_kb();
	for (size_t i = 0; i < size; i += 4096) m[i] = 1;
	long full = rss_kb();
	CHECK("madv_release", full - before >= 7 << 10);
	CHECK("madv_release", madvise(m, size, MADV_DONTNEED) == 0);
	CHECK("madv_release", full - rss_kb() >= 6 << 10);
	for (size_t i = 0; i < size; i += 4096) CHECK("madv_release", m[i] == 0);
	m[size / 2] = 2;
	CHECK("madv_release", m[size / 2] == 2);
	munmap(m, size);
	printf("ok madv_release\n");
}

static void sysv_shm(void) {
	/* PostgreSQL's interlock: a keyed segment, attached, its attach count read. */
	int id = shmget(0x5a5a0001, 100, IPC_CREAT | IPC_EXCL | 0600);
	CHECK("sysv_shm", id >= 0);
	CHECK("sysv_shm", shmget(0x5a5a0001, 100, IPC_CREAT | IPC_EXCL | 0600) < 0 && errno == EEXIST);
	CHECK("sysv_shm", shmget(0x5a5a0001, 50, 0) == id);
	char *m = shmat(id, 0, 0);
	CHECK("sysv_shm", m != (void *)-1);
	strcpy(m, "parent");
	struct shmid_ds ds;
	CHECK("sysv_shm", shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_nattch == 1 && ds.shm_segsz == 100 && ds.shm_perm.uid == geteuid());
	pid_t c = fork();
	if (c == 0) {
		/* The child has it attached too, and a fresh attach sees the same store. */
		struct shmid_ds d;
		if (shmctl(id, IPC_STAT, &d) != 0 || d.shm_nattch != 2) _exit(1);
		char *n = shmat(id, 0, 0);
		if (n == (void *)-1 || strcmp(n, "parent") != 0) _exit(2);
		strcpy(n + 50, "child");
		_exit(0);
	}
	CHECK("sysv_shm", child_status(c) == 0 && strcmp(m + 50, "child") == 0);
	CHECK("sysv_shm", shmctl(id, IPC_RMID, 0) == 0);
	/* Removed, it stays until detached. */
	CHECK("sysv_shm", strcmp(m, "parent") == 0 && shmdt(m) == 0);
	CHECK("sysv_shm", shmctl(id, IPC_STAT, &ds) < 0 && errno == EINVAL);
	printf("ok sysv_shm\n");
}

static void map_exit(void) {
	/* A child exits with a file still mapped shared and written: its
	 * exit writes the pages back (PostgreSQL's dynamic shared memory in
	 * /dev/shm). */
	int fd = fresh("map_exit");
	CHECK("map_exit", fd >= 0 && ftruncate(fd, 8192) == 0);
	pid_t c = fork();
	if (c == 0) {
		char *m = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (m == MAP_FAILED) _exit(1);
		strcpy(m, "child");
		_exit(0);
	}
	CHECK("map_exit", child_status(c) == 0);
	char b[8] = {0};
	CHECK("map_exit", pread(fd, b, 6, 0) == 6 && strcmp(b, "child") == 0);
	close(fd);
	unlink(path);
	printf("ok map_exit\n");
}

static void shared_sem(void) {
	/* Process-shared semaphores in a MAP_SHARED mapping, as PostgreSQL's,
	 * with pages the parent never touched before the fork. */
	size_t len = 4 << 20;
	char *m = mmap(0, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	CHECK("shared_sem", m != MAP_FAILED);
	sem_t *s = (sem_t *)(m + len - 4096);
	pid_t c = fork();
	if (c == 0) {
		/* The parent sets the semaphore up after the fork. */
		usleep(100000);
		if (sem_wait(s) != 0) _exit(1);
		if (strcmp(m + 2 * 1048576, "data") != 0) _exit(2);
		strcpy(m + 3 * 1048576, "reply");
		sem_post(s + 1);
		_exit(0);
	}
	CHECK("shared_sem", sem_init(s, 1, 0) == 0 && sem_init(s + 1, 1, 0) == 0);
	strcpy(m + 2 * 1048576, "data");
	CHECK("shared_sem", sem_post(s) == 0 && sem_wait(s + 1) == 0);
	CHECK("shared_sem", strcmp(m + 3 * 1048576, "reply") == 0);
	CHECK("shared_sem", child_status(c) == 0);
	printf("ok shared_sem\n");
}

static void signal_fd(void) {
	sigset_t set;
	sigemptyset(&set);
	sigaddset(&set, SIGURG);
	sigaddset(&set, SIGUSR1);
	CHECK("signal_fd", sigprocmask(SIG_BLOCK, &set, 0) == 0);
	int fd = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
	CHECK("signal_fd", fd >= 0);
	struct signalfd_siginfo si;
	CHECK("signal_fd", read(fd, &si, sizeof si) < 0 && errno == EAGAIN);
	/* PostgreSQL's latch: a signal to itself wakes epoll through the fd. */
	kill(getpid(), SIGURG);
	int ep = epoll_create1(0);
	struct epoll_event ev = {.events = EPOLLIN, .data.u32 = 7}, out;
	CHECK("signal_fd", epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) == 0);
	CHECK("signal_fd", epoll_wait(ep, &out, 1, 2000) == 1 && out.data.u32 == 7);
	CHECK("signal_fd", read(fd, &si, sizeof si) == sizeof si && si.ssi_signo == SIGURG);
	CHECK("signal_fd", epoll_wait(ep, &out, 1, 0) == 0);
	/* From another process, while a blocking epoll_wait waits. */
	pid_t parent = getpid();
	pid_t c = fork();
	if (c == 0) {
		usleep(100000);
		kill(parent, SIGUSR1);
		_exit(0);
	}
	CHECK("signal_fd", epoll_wait(ep, &out, 1, 5000) == 1);
	CHECK("signal_fd", read(fd, &si, sizeof si) == sizeof si && si.ssi_signo == SIGUSR1);
	CHECK("signal_fd", child_status(c) == 0);
	close(ep);
	close(fd);
	sigprocmask(SIG_UNBLOCK, &set, 0);
	printf("ok signal_fd\n");
}

static volatile int alarms;
static void on_alarm(int s) { (void)s; alarms++; }

static void itimer(void) {
	signal(SIGALRM, on_alarm);
	/* A one-shot timer interrupts a sleep, and getitimer counts down. */
	struct itimerval v = {.it_value = {.tv_usec = 200000}}, cur;
	CHECK("itimer", setitimer(ITIMER_REAL, &v, 0) == 0);
	CHECK("itimer", getitimer(ITIMER_REAL, &cur) == 0 && cur.it_value.tv_sec == 0 && cur.it_value.tv_usec > 0 && cur.it_value.tv_usec <= 200000);
	struct timespec t0, t1, ts = {.tv_sec = 5};
	clock_gettime(CLOCK_MONOTONIC, &t0);
	CHECK("itimer", nanosleep(&ts, 0) < 0 && errno == EINTR && alarms == 1);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
	CHECK("itimer", ms >= 150 && ms < 2000);
	/* An interval timer repeats until cleared. */
	struct itimerval r = {.it_interval = {.tv_usec = 50000}, .it_value = {.tv_usec = 50000}};
	CHECK("itimer", setitimer(ITIMER_REAL, &r, 0) == 0);
	while (alarms < 4) pause();
	struct itimerval z = {0};
	CHECK("itimer", setitimer(ITIMER_REAL, &z, &cur) == 0 && cur.it_interval.tv_usec == 50000);
	/* alarm cancels and reports what was left. */
	CHECK("itimer", alarm(100) == 0 && alarm(0) >= 99);
	signal(SIGALRM, SIG_DFL);
	printf("ok itimer\n");
}

static void creds(void) {
	/* As su does: root drops to another user, who can't come back. */
	pid_t c = fork();
	if (c == 0) {
		gid_t g[2] = {70, 71};
		if (getuid() != 0 || geteuid() != 0) _exit(1);
		if (setgroups(2, g) != 0 || setgid(70) != 0 || setuid(70) != 0) _exit(2);
		if (getuid() != 70 || geteuid() != 70 || getgid() != 70 || getegid() != 70) _exit(3);
		gid_t got[4];
		if (getgroups(4, got) != 2 || got[1] != 71) _exit(4);
		if (setuid(0) == 0 || errno != EPERM || setgroups(0, 0) == 0) _exit(5);
		/* A file it makes is its own. */
		int fd = fresh("creds");
		struct stat st;
		if (fd < 0 || fstat(fd, &st) != 0 || st.st_uid != 70) _exit(6);
		_exit(0);
	}
	CHECK("creds", child_status(c) == 0);
	CHECK("creds", getuid() == 0);
	printf("ok creds\n");
}

static void many_fds(void) {
	/* Past 100 fds, as zig does compiling musl: nothing on stderr, which
	 * Plan 9 would warn on, and zig build takes for a failed compile. */
	int p[2], fds[250], n = 0, saved = dup(2);
	CHECK("many_fds", saved >= 0 && pipe(p) == 0 && dup2(p[1], 2) == 2);
	while (n < 250 && (fds[n] = dup(p[1])) >= 0) n++;
	int top = n ? fds[n - 1] : -1;
	for (int i = 0; i < n; i++) close(fds[i]);
	dup2(saved, 2);
	close(saved);
	close(p[1]);
	char b[256];
	ssize_t r = read(p[0], b, sizeof b);
	close(p[0]);
	CHECK("many_fds", n == 250 && top > 200);
	if (r > 0) fprintf(stderr, "%.*s", (int)r, b);
	CHECK("many_fds", r == 0);
	printf("ok many_fds\n");
}

/* 600 files open at once in a host tree, each a host fd of h9's: past
 * macOS's soft limit of 256, which h9 raises at start, and inside the
 * 1024 RLIMIT_NOFILE a Linux program is told it has. */
static void host_fds(void) {
	int fds[600], n = 0;
	while (n < 600 && (fds[n] = open("/mnt/term/cwd/files", O_RDONLY | O_CLOEXEC)) >= 0) n++;
	int err = errno;
	for (int i = 0; i < n; i++) close(fds[i]);
	errno = err;
	CHECK("host_fds", n == 600);
	printf("ok host_fds\n");
}

/* PR_SET_NAME with a name longer than Linux's 15 bytes keeps the first
 * 15, as Wine names its threads. */
static void prctl_name(void) {
	CHECK("prctl_name", prctl(PR_SET_NAME, "a-much-longer-thread-name", 0, 0, 0) == 0);
	CHECK("prctl_name", prctl(PR_SET_NAME, "short", 0, 0, 0) == 0);
	printf("ok prctl_name\n");
}

/* WebKit's shared memory: shm_open, unlink, then ftruncate and mmap
 * the open file; and memfd_create, which does the same in one call.
 * The file is gone from the directory but still sized, stat-able, and
 * mappable through its fd, and a fork sees writes through the map. */
static void unlinked(void) {
	int fd = fresh("unl");
	struct stat st;
	CHECK("unlinked", fd >= 0 && unlink(path) == 0 && access(path, F_OK) != 0);
	CHECK("unlinked", ftruncate(fd, 8192) == 0 && fstat(fd, &st) == 0 && st.st_size == 8192);
	char *m = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	CHECK("unlinked", m != MAP_FAILED);
	strcpy(m + 4096, "gone");
	char b[8] = {0};
	CHECK("unlinked", pread(fd, b, 4, 4096) == 4 && !strcmp(b, "gone"));
	CHECK("unlinked", munmap(m, 8192) == 0 && close(fd) == 0);

	fd = memfd_create("h9test", MFD_CLOEXEC | MFD_ALLOW_SEALING);
	CHECK("unlinked", fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC));
	CHECK("unlinked", ftruncate(fd, 4096) == 0 && fstat(fd, &st) == 0 && st.st_size == 4096);
	CHECK("unlinked", fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK) == 0);
	m = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	CHECK("unlinked", m != MAP_FAILED);
	pid_t c = fork();
	if (c == 0) { strcpy(m, "child"); _exit(0); }
	CHECK("unlinked", child_status(c) == 0 && !strcmp(m, "child"));
	munmap(m, 4096), close(fd);
	printf("ok unlinked\n");
}

/* WebKit's out-of-line IPC messages: the sender fills a memfd (or an
 * unlinked shm_open file), passes it with SCM_RIGHTS, and unmaps and
 * closes its copy before the receiver maps it. The data stays with the
 * file, which only the passed fd still names. */
static int pass_fd(int s, int fd) {
	char d = 'm', cb[CMSG_SPACE(sizeof(int))] = {0};
	struct iovec v = {&d, 1};
	struct msghdr h = {.msg_iov = &v, .msg_iovlen = 1, .msg_control = cb, .msg_controllen = sizeof cb};
	struct cmsghdr *c = CMSG_FIRSTHDR(&h);
	c->cmsg_level = SOL_SOCKET, c->cmsg_type = SCM_RIGHTS, c->cmsg_len = CMSG_LEN(sizeof(int));
	memcpy(CMSG_DATA(c), &fd, sizeof fd);
	return sendmsg(s, &h, 0);
}

static int take_fd(int s) {
	char d, cb[CMSG_SPACE(sizeof(int))];
	struct iovec v = {&d, 1};
	struct msghdr h = {.msg_iov = &v, .msg_iovlen = 1, .msg_control = cb, .msg_controllen = sizeof cb};
	int fd = -1;
	if (recvmsg(s, &h, 0) != 1 || CMSG_FIRSTHDR(&h) == NULL) return -1;
	memcpy(&fd, CMSG_DATA(CMSG_FIRSTHDR(&h)), sizeof fd);
	return fd;
}

static void shm_pass(void) {
	int sv[2];
	CHECK("shm_pass", socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sv) == 0);
	pid_t c = fork();
	if (c == 0) {
		close(sv[0]);
		for (int k = 0; k < 2; k++) {
			int fd = take_fd(sv[1]);
			struct stat st;
			if (fd < 0 || fstat(fd, &st) != 0 || st.st_size != 11656) _exit(1);
			char *m = mmap(0, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
			if (m == MAP_FAILED) _exit(2);
			if (strcmp(m + 8000, k ? "via shm_open" : "via memfd") != 0) _exit(3 + k);
			munmap(m, st.st_size), close(fd);
		}
		_exit(0);
	}
	close(sv[1]);
	for (int k = 0; k < 2; k++) {
		int fd;
		if (k == 0) fd = memfd_create("h9test", MFD_CLOEXEC);
		else {
			char name[32];
			snprintf(name, sizeof name, "/h9test.%d", getpid());
			fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
			shm_unlink(name);
		}
		CHECK("shm_pass", fd >= 0 && ftruncate(fd, 11656) == 0);
		char *m = mmap(0, 11656, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		CHECK("shm_pass", m != MAP_FAILED);
		strcpy(m + 8000, k ? "via shm_open" : "via memfd");
		CHECK("shm_pass", pass_fd(sv[0], fd) == 1);
		CHECK("shm_pass", munmap(m, 11656) == 0 && close(fd) == 0);
	}
	CHECK("shm_pass", child_status(c) == 0);
	close(sv[0]);
	printf("ok shm_pass\n");
}

/* Private file mappings are read from the file as pages are first
 * touched, so the file must still be readable after the fd is closed,
 * and each page must come from its own offset after splits, moves,
 * forks, and MADV_DONTNEED. Pages straddle h9's 1 MiB chunks. */
static int stamp_ok(const char *p, int i) {
	char want[16];
	snprintf(want, sizeof want, "page %d", i);
	return strcmp(p, want) == 0;
}

static void lazy_map(void) {
	enum { NP = 3 * 256 + 3 };
	const size_t size = (size_t)NP * 4096 - 4000;
	int fd = fresh("lazy");
	CHECK("lazy_map", fd >= 0);
	char *buf = calloc(1, (size_t)NP * 4096);
	for (int i = 0; i < NP; i++) snprintf(buf + (size_t)i * 4096, 16, "page %d", i);
	CHECK("lazy_map", pwrite(fd, buf, size, 0) == (ssize_t)size);
	free(buf);
	/* From page 1 on, so file offsets and chunk offsets differ. */
	char *m = mmap(0, size - 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 4096);
	CHECK("lazy_map", m != MAP_FAILED && close(fd) == 0);
	CHECK("lazy_map", stamp_ok(m + 300 * 4096, 301) && stamp_ok(m, 1));
	/* The tail of the last page, past the end of the file, reads zero. */
	char *last = m + (size_t)(NP - 2) * 4096;
	CHECK("lazy_map", stamp_ok(last, NP - 1) && last[95] == 0 && last[4095] == 0);
	/* A written page goes back to the file's after MADV_DONTNEED. */
	strcpy(m + 600 * 4096, "mine");
	CHECK("lazy_map", madvise(m + 600 * 4096, 4096, MADV_DONTNEED) == 0 && stamp_ok(m + 600 * 4096, 601));
	strcpy(m + 2 * 4096, "kept");
	pid_t c = fork();
	if (c == 0) {
		if (!stamp_ok(m + 700 * 4096, 701) || strcmp(m + 2 * 4096, "kept") != 0) _exit(1);
		_exit(0);
	}
	CHECK("lazy_map", child_status(c) == 0);
	/* Unmapping the start leaves the rest reading from the file. */
	CHECK("lazy_map", munmap(m, 400 * 4096) == 0 && stamp_ok(m + 500 * 4096, 501));
	CHECK("lazy_map", mprotect(m + 450 * 4096, 4096, PROT_READ) == 0 && stamp_ok(m + 450 * 4096, 451) && stamp_ok(m + 451 * 4096, 452));
	CHECK("lazy_map", munmap(m + 400 * 4096, size - 4096 - 400 * 4096) == 0);

	/* mremap moves a mapping with its file offset: a grown mapping reads
	 * on into the file, and a page zeroed before the move stays zero. */
	fd = open(path, O_RDONLY);
	CHECK("lazy_map", fd >= 0);
	char *r = mmap(0, 3 * 4096, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("lazy_map", r != MAP_FAILED);
	char *f = mmap(r, 2 * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, 5 * 4096);
	CHECK("lazy_map", f == r && close(fd) == 0);
	memset(f, 0, 4096);
	char *g = mremap(f, 2 * 4096, 300 * 4096, MREMAP_MAYMOVE);
	CHECK("lazy_map", g != MAP_FAILED && g != f);
	char zero[4096] = {0};
	CHECK("lazy_map", memcmp(g, zero, 4096) == 0 && stamp_ok(g + 4096, 6) && stamp_ok(g + 299 * 4096, 304));
	munmap(g, 300 * 4096), munmap(r + 2 * 4096, 4096);
	unlink(path);
	printf("ok lazy_map\n");
}

/* MADV_DONTNEED on a page of the program's own writable data segment,
 * which the file backs, leaves the file's bytes: Bun's standalone
 * executables (Claude Code) hand back the pages of their embedded
 * sources in such a segment and read them again later. */
static char image_page[2 * 4096] __attribute__((aligned(4096))) = {[0] = 'i', [4095] = 'm', [4096] = 'g'};

static void image_dontneed(void) {
	volatile char *p = image_page;
	CHECK("image_dontneed", madvise(image_page, sizeof image_page, MADV_DONTNEED) == 0);
	CHECK("image_dontneed", p[0] == 'i' && p[4095] == 'm' && p[4096] == 'g');
	printf("ok image_dontneed\n");
}

/* A path through /proc/self/fd/N, for a directory opened O_PATH, walks
 * on from that directory, as Claude Code makes its temp directories. */
static void proc_fd_dir(void) {
	char dir[64], via[96], file[96];
	snprintf(dir, sizeof dir, "/tmp/procfd.%d", (int)getpid());
	CHECK("proc_fd_dir", mkdir(dir, 0700) == 0);
	int d = open(dir, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
	CHECK("proc_fd_dir", d >= 0);
	snprintf(via, sizeof via, "/proc/self/fd/%d/sub", d);
	CHECK("proc_fd_dir", mkdir(via, 0700) == 0);
	snprintf(via, sizeof via, "/proc/self/fd/%d/sub/f", d);
	int f = open(via, O_WRONLY | O_CREAT | O_EXCL, 0600);
	CHECK("proc_fd_dir", f >= 0 && write(f, "hi", 2) == 2 && close(f) == 0);
	snprintf(file, sizeof file, "%s/sub/f", dir);
	struct stat st;
	CHECK("proc_fd_dir", stat(file, &st) == 0 && st.st_size == 2);
	CHECK("proc_fd_dir", unlink(via) == 0 && stat(file, &st) < 0 && errno == ENOENT);
	snprintf(via, sizeof via, "/proc/self/fd/%d/sub", d);
	CHECK("proc_fd_dir", rmdir(via) == 0 && close(d) == 0 && rmdir(dir) == 0);
	printf("ok proc_fd_dir\n");
}

/* O_PATH fds as musl sees them: its O_ACCMODE has O_PATH (its O_SEARCH)
 * in it, so F_GETFL's access mode reads as O_SEARCH, not O_RDONLY, as
 * once tripped h9's own musl build on the host (issue 351). Each names
 * its file for fstat, fchdir, and the *at calls, and reads nothing. */
static void o_path(void) {
	char dir[64], file[80], buf[4];
	struct stat st;
	snprintf(dir, sizeof dir, "/tmp/opath.%d", (int)getpid());
	snprintf(file, sizeof file, "%s/f", dir);
	CHECK("o_path", mkdir(dir, 0700) == 0);
	int f = open(file, O_WRONLY | O_CREAT | O_EXCL, 0600);
	CHECK("o_path", f >= 0 && write(f, "hi", 2) == 2 && close(f) == 0);
	int d = open(dir, O_PATH | O_DIRECTORY | O_CLOEXEC);
	int p = open(file, O_PATH | O_CLOEXEC);
	CHECK("o_path", d >= 0 && p >= 0);
	for (int i = 0; i < 2; i++) {
		int fl = fcntl(i ? p : d, F_GETFL);
		CHECK("o_path", fl >= 0 && (fl & O_PATH) != 0 && (fl & (O_WRONLY | O_RDWR)) == 0);
#ifdef O_SEARCH
		CHECK("o_path", (fl & O_ACCMODE) == O_SEARCH);
#endif
	}
	CHECK("o_path", fstat(d, &st) == 0 && S_ISDIR(st.st_mode));
	CHECK("o_path", fstat(p, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == 2);
	CHECK("o_path", read(p, buf, sizeof buf) < 0 && errno == EBADF);
	CHECK("o_path", read(d, buf, sizeof buf) < 0 && errno == EBADF);
	CHECK("o_path", fstatat(d, "f", &st, 0) == 0 && st.st_size == 2);
	f = openat(d, "f", O_RDONLY | O_CLOEXEC);
	CHECK("o_path", f >= 0 && read(f, buf, sizeof buf) == 2 && memcmp(buf, "hi", 2) == 0 && close(f) == 0);
	CHECK("o_path", fchdir(d) == 0 && access("f", R_OK) == 0 && chdir("/") == 0);
	CHECK("o_path", close(p) == 0 && unlinkat(d, "f", 0) == 0 && close(d) == 0 && rmdir(dir) == 0);
	printf("ok o_path\n");
}

/* A directory fd opened while the directory is only below an up layer
 * (design/epoch-0/upper-layers.md) still names it once a create through it has
 * made the directory in the layer, as apk's cache fd does: renameat and
 * fstatat from it work, and the directory keeps its inode, as on
 * overlayfs. Run by name, with /etc/apk below a layer. */
static void dirfd_copyup(void) {
	struct stat a, b;
	int d = open("/etc/apk", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	CHECK("dirfd_copyup", d >= 0 && fstat(d, &a) == 0);
	int f = openat(d, ".new.x", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
	CHECK("dirfd_copyup", f >= 0 && write(f, "x", 1) == 1 && close(f) == 0);
	CHECK("dirfd_copyup", renameat(d, ".new.x", d, "x") == 0);
	CHECK("dirfd_copyup", fstatat(d, "x", &b, 0) == 0 && b.st_size == 1);
	CHECK("dirfd_copyup", fstatat(d, ".new.x", &b, 0) < 0 && errno == ENOENT);
	CHECK("dirfd_copyup", stat("/etc/apk", &b) == 0 && b.st_ino == a.st_ino);
	CHECK("dirfd_copyup", fstat(d, &b) == 0 && b.st_ino == a.st_ino);
	CHECK("dirfd_copyup", unlinkat(d, "x", 0) == 0 && close(d) == 0);
	printf("ok dirfd_copyup\n");
}

/* /proc/self/exe opens and stats as the program's file, as on Linux:
 * rustup-init.sh reads its first bytes to tell 64-bit from 32-bit. */
static void proc_exe(void) {
	char b[5], target[256];
	struct stat a, t;
	int fd = open("/proc/self/exe", O_RDONLY | O_CLOEXEC);
	CHECK("proc_exe", fd >= 0 && read(fd, b, 5) == 5 && close(fd) == 0);
	CHECK("proc_exe", memcmp(b, "\177ELF", 4) == 0 && (b[4] == 1 || b[4] == 2));
	ssize_t n = readlink("/proc/self/exe", target, sizeof target - 1);
	CHECK("proc_exe", n > 0);
	target[n] = 0;
	CHECK("proc_exe", stat("/proc/self/exe", &a) == 0 && stat(target, &t) == 0);
	CHECK("proc_exe", S_ISREG(a.st_mode) && a.st_size == t.st_size && a.st_size > 0);
	CHECK("proc_exe", lstat("/proc/self/exe", &a) == 0 && S_ISLNK(a.st_mode));
	printf("ok proc_exe\n");
}

/* lseek(SEEK_END) on a file whose name is too long for the first stat
 * buffer the kernel tries: rustup resumes a download of its
 * <64-hex-char hash>.partial that way. */
static void seek_long_name(void) {
	char path[256];
	int n = snprintf(path, sizeof path, "/tmp/seek.%d.", (int)getpid());
	memset(path + n, 'a', 200);
	path[n + 200] = 0;
	int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
	CHECK("seek_long_name", fd >= 0 && write(fd, "hello", 5) == 5);
	CHECK("seek_long_name", lseek(fd, 0, SEEK_END) == 5);
	CHECK("seek_long_name", close(fd) == 0 && unlink(path) == 0);
	printf("ok seek_long_name\n");
}

/* mremap over a range that two anonymous mappings make, from an earlier
 * grow in place or from two mmaps side by side, sees one mapping, as on
 * Linux, which joins them; a grow in place that can't be done is
 * ENOMEM. Zig's page allocator takes EFAULT there as impossible. */
static void mremap_span(void) {
	long pg = 4096;
	char *a = mmap(0, 64 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("mremap_span", a != MAP_FAILED && munmap(a + 4 * pg, 60 * pg) == 0);
	a[0] = 'a';
	CHECK("mremap_span", mremap(a, 4 * pg, 7 * pg, 0) == a);
	a[6 * pg] = 'b';
	CHECK("mremap_span", mremap(a, 7 * pg, 11 * pg, 0) == a && a[0] == 'a' && a[6 * pg] == 'b');
	CHECK("mremap_span", munmap(a, 11 * pg) == 0);
	char *b = mmap(0, 64 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("mremap_span", b != MAP_FAILED && munmap(b + 4 * pg, 60 * pg) == 0);
	CHECK("mremap_span", mmap(b + 4 * pg, 4 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == b + 4 * pg);
	/* The page after is taken, so growing in place can't be done. */
	CHECK("mremap_span", mmap(b + 8 * pg, pg, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == b + 8 * pg);
	CHECK("mremap_span", mremap(b, 8 * pg, 12 * pg, 0) == MAP_FAILED && errno == ENOMEM);
	CHECK("mremap_span", munmap(b, 9 * pg) == 0);
	printf("ok mremap_span\n");
}

/* Resource limits are kept per process: setrlimit and prlimit set them,
 * prlimit on another process too, and a fork inherits them (Go raises
 * its open-file limit at start and puts it back for its children).
 * mincore's errors are Linux's. */
static void rlimits(void) {
	struct rlimit l, got;
	CHECK("rlimits", getrlimit(RLIMIT_NOFILE, &l) == 0);
	struct rlimit set = {.rlim_cur = 43, .rlim_max = l.rlim_max};
	CHECK("rlimits", setrlimit(RLIMIT_NOFILE, &set) == 0);
	CHECK("rlimits", getrlimit(RLIMIT_NOFILE, &got) == 0 && got.rlim_cur == 43);
	struct rlimit bad = {.rlim_cur = 2, .rlim_max = 1};
	CHECK("rlimits", setrlimit(RLIMIT_NOFILE, &bad) == -1 && errno == EINVAL);
	int go[2], back[2];
	CHECK("rlimits", pipe(go) == 0 && pipe(back) == 0);
	pid_t c = fork();
	if (c == 0) {
		char b;
		struct rlimit r;
		getrlimit(RLIMIT_NOFILE, &r);
		if (r.rlim_cur != 43) _exit(4);
		write(back[1], "x", 1);
		read(go[0], &b, 1);
		getrlimit(RLIMIT_NOFILE, &r);
		_exit(r.rlim_cur == 42 ? 0 : 5);
	}
	char b;
	CHECK("rlimits", read(back[0], &b, 1) == 1);
	struct rlimit child = {.rlim_cur = 42, .rlim_max = l.rlim_max}, old;
	CHECK("rlimits", prlimit(c, RLIMIT_NOFILE, &child, &old) == 0 && old.rlim_cur == 43);
	CHECK("rlimits", write(go[1], "x", 1) == 1);
	int st;
	CHECK("rlimits", waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 0);
	CHECK("rlimits", setrlimit(RLIMIT_NOFILE, &l) == 0);
	unsigned char vec[4];
	char *m = mmap(0, 4 * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	CHECK("rlimits", m != MAP_FAILED);
	CHECK("rlimits", mincore(m, 4 * 4096, vec) == 0 && vec[0] == 1 && vec[3] == 1);
	CHECK("rlimits", mincore(m + 1, 4096, vec) == -1 && errno == EINVAL);
	munmap(m, 4 * 4096);
	CHECK("rlimits", mincore(m, 4096, vec) == -1 && errno == ENOMEM);
	printf("ok rlimits\n");
}

/* Linux's answers at the edges of a path: a trailing slash follows a
 * link even for lstat and has to name a directory, a link to "file/"
 * is ENOTDIR, a name over NAME_MAX is ENAMETOOLONG, rename of a . is
 * EBUSY, an O_CREAT open of a dangling link makes its target, a read of
 * a directory is EISDIR, a link of a symbolic link is a link, a file
 * isn't epoll's, and an overlay keeps utimensat's nanoseconds. Go's os
 * tests check each. */
static void path_edges(void) {
	char base[200], a[300], b[300];
	const char *d = getenv("DIR");
	snprintf(base, sizeof base, "%s/edges.%d", d ? d : "/tmp", getpid());
	CHECK("path_edges", mkdir(base, 0755) == 0);
	snprintf(a, sizeof a, "%s/dir", base);
	CHECK("path_edges", mkdir(a, 0755) == 0);
	snprintf(a, sizeof a, "%s/file", base);
	int fd = open(a, O_RDWR | O_CREAT, 0644);
	CHECK("path_edges", fd >= 0);
	close(fd);
	struct stat st;
	snprintf(a, sizeof a, "%s/dlink", base);
	CHECK("path_edges", symlink("dir", a) == 0);
	snprintf(a, sizeof a, "%s/dlink/", base);
	CHECK("path_edges", lstat(a, &st) == 0 && S_ISDIR(st.st_mode));
	snprintf(a, sizeof a, "%s/dlink/.", base);
	CHECK("path_edges", lstat(a, &st) == 0 && S_ISDIR(st.st_mode));
	snprintf(a, sizeof a, "%s/flink", base);
	CHECK("path_edges", symlink("file/", a) == 0);
	CHECK("path_edges", stat(a, &st) == -1 && errno == ENOTDIR);
	snprintf(a, sizeof a, "%s/file/", base);
	CHECK("path_edges", lstat(a, &st) == -1 && errno == ENOTDIR);
	char longname[300];
	memset(longname, 'a', 256);
	longname[256] = 0;
	snprintf(a, sizeof a, "%s/%s", base, longname);
	CHECK("path_edges", open(a, O_RDWR | O_CREAT, 0644) == -1 && errno == ENAMETOOLONG);
	snprintf(a, sizeof a, "%s/dir/.", base);
	snprintf(b, sizeof b, "%s/other", base);
	CHECK("path_edges", rename(a, b) == -1 && errno == EBUSY);
	CHECK("path_edges", rmdir(a) == -1 && errno == EINVAL);
	snprintf(a, sizeof a, "%s/dangling", base);
	CHECK("path_edges", symlink("made", a) == 0);
	fd = open(a, O_RDWR | O_CREAT, 0644);
	CHECK("path_edges", fd >= 0);
	close(fd);
	snprintf(b, sizeof b, "%s/made", base);
	CHECK("path_edges", lstat(b, &st) == 0 && S_ISREG(st.st_mode));
	snprintf(a, sizeof a, "%s/dir", base);
	fd = open(a, O_RDONLY);
	char buf[64];
	CHECK("path_edges", fd >= 0 && read(fd, buf, sizeof buf) == -1 && errno == EISDIR);
	close(fd);
	snprintf(a, sizeof a, "%s/dlink", base);
	snprintf(b, sizeof b, "%s/dlink2", base);
	CHECK("path_edges", link(a, b) == 0 && readlink(b, buf, sizeof buf) == 3);
	snprintf(a, sizeof a, "%s/file", base);
	fd = open(a, O_RDONLY);
	int ep = epoll_create1(0);
	struct epoll_event ev = {.events = EPOLLIN};
	CHECK("path_edges", fd >= 0 && ep >= 0 && epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) == -1 && errno == EPERM);
	close(ep);
	close(fd);
	struct timespec ts[2] = {{.tv_sec = 1000000000, .tv_nsec = 123456789}, {.tv_sec = 1000000001, .tv_nsec = 987654321}};
	CHECK("path_edges", utimensat(AT_FDCWD, a, ts, 0) == 0 && stat(a, &st) == 0);
	CHECK("path_edges", st.st_atim.tv_sec == 1000000000 && st.st_mtim.tv_sec == 1000000001);
	CHECK("path_edges", st.st_atim.tv_nsec == 123456789 && st.st_mtim.tv_nsec == 987654321);
	printf("ok path_edges\n");
}

int main(int argc, char **argv) {
	setvbuf(stdout, 0, _IONBF, 0);
	for (int i = 1; i < argc; i++) {
		const char *n = argv[i];
		int all = strcmp(n, "all") == 0;
		if (all || !strcmp(n, "posix_locks")) posix_locks();
		if (all || !strcmp(n, "ofd_flock")) ofd_flock();
		if (all || !strcmp(n, "flock_exec")) flock_exec();
		if (!strcmp(n, "exec_flags")) exec_flags();
		if (all || !strcmp(n, "dup_high")) dup_high();
		if (!strcmp(n, "exec_flags_child")) exec_flags_child();
		if (!strcmp(n, "lock_wake")) lock_wake();
		if (all || !strcmp(n, "mem_lens")) mem_lens();
		if (all || !strcmp(n, "big_offsets")) big_offsets();
		if (all || !strcmp(n, "shared_map")) shared_map();
		if (all || !strcmp(n, "fixed_shared")) fixed_shared();
		if (all || !strcmp(n, "private_sees")) private_sees();
		if (all || !strcmp(n, "gs_base")) gs_base();
		if (all || !strcmp(n, "prctl_name")) prctl_name();
		if (all || !strcmp(n, "fsync_rusage")) fsync_rusage();
		if (!strcmp(n, "fsync_file")) fsync_file();
		if (!strcmp(n, "setattr_ns")) setattr_ns();
		if (all || !strcmp(n, "fstat_stat")) fstat_stat();
		if (all || !strcmp(n, "dir_sync")) dir_sync();
		if (all || !strcmp(n, "sync_open")) sync_open();
		if (all || !strcmp(n, "read_cache")) read_cache();
		if (all || !strcmp(n, "falloc")) falloc();
		if (all || !strcmp(n, "rename_across")) rename_across();
		if (all || !strcmp(n, "mode_zero")) mode_zero();
		if (all || !strcmp(n, "madv_free")) madv_free();
		if (all || !strcmp(n, "madv_release")) madv_release();
		if (all || !strcmp(n, "id_regs")) id_regs();
		if (all || !strcmp(n, "unaligned")) unaligned();
		if (all || !strcmp(n, "va_bits")) va_bits();
		if (all || !strcmp(n, "vdso_clock")) vdso_clock();
		if (all || !strcmp(n, "hwcaps")) hwcaps();
		if (all || !strcmp(n, "sysv_shm")) sysv_shm();
		if (all || !strcmp(n, "map_exit")) map_exit();
		if (all || !strcmp(n, "shared_sem")) shared_sem();
		if (all || !strcmp(n, "signal_fd")) signal_fd();
		if (all || !strcmp(n, "itimer")) itimer();
		if (all || !strcmp(n, "creds")) creds();
		if (all || !strcmp(n, "many_fds")) many_fds();
		if (all || !strcmp(n, "unlinked")) unlinked();
		if (all || !strcmp(n, "shm_pass")) shm_pass();
		if (all || !strcmp(n, "lazy_map")) lazy_map();
		if (all || !strcmp(n, "image_dontneed")) image_dontneed();
		if (all || !strcmp(n, "proc_fd_dir")) proc_fd_dir();
		if (all || !strcmp(n, "o_path")) o_path();
		if (all || !strcmp(n, "seek_long_name")) seek_long_name();
		if (all || !strcmp(n, "mremap_span")) mremap_span();
		if (all || !strcmp(n, "host_fds")) host_fds();
		if (!strcmp(n, "dirfd_copyup")) dirfd_copyup();
		if (all || !strcmp(n, "proc_exe")) proc_exe();
		if (all || !strcmp(n, "cpuid_avx")) cpuid_avx();
		if (all || !strcmp(n, "sigtrap")) sigtrap();
		if (all || !strcmp(n, "rlimits")) rlimits();
		if (!strcmp(n, "path_edges")) path_edges();
	}
	return failed;
}
