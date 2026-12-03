/* The Linux system call benchmarks (tests/bench.zig): `linux CASE N` runs
 * N iterations of CASE in a static Linux program and prints the time they
 * took, in nanoseconds, from CLOCK_MONOTONIC. `linux nop` exits at once:
 * the start case times it from the host, and fork_exec runs it.
 *
 * The cases are the costs a Linux program pays most often under h9: a
 * system call that only enters and leaves the kernel, file and directory
 * operations on the host tree (each one resolved and checked against the
 * sandbox policy), wakeups between processes and between threads, and
 * starting processes and threads. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static char *self;

static void die(const char *what) {
	fprintf(stderr, "linux bench: %s: %s\n", what, strerror(errno));
	exit(1);
}

static long long now(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (long long)t.tv_sec * 1000000000LL + t.tv_nsec;
}

/* getpid as a raw system call, so libc can't answer it from a cache. */
static void getpid_case(long n) {
	for (long i = 0; i < n; i++) syscall(SYS_getpid);
}

/* Opens and closes this program's own file, in the host tree. */
static void open_close(long n) {
	for (long i = 0; i < n; i++) {
		int fd = open(self, O_RDONLY | O_CLOEXEC);
		if (fd < 0) die("open");
		close(fd);
	}
}

/* stat of this program's file in the host tree: the path resolved on the
 * host, checked against the policy, and stat'ed, with no descriptor. */
static void stat_case(long n) {
	struct stat st;
	for (long i = 0; i < n; i++)
		if (stat(self, &st) < 0) die("stat");
}

/* stat of the root, a tree in h9's memory, which never reaches the host
 * or the policy. */
static void stat_root(long n) {
	struct stat st;
	for (long i = 0; i < n; i++)
		if (stat("/", &st) < 0) die("stat /");
}

/* Creates, writes a byte to, closes, and removes a file in the cwd. */
static void create_case(long n) {
	char name[32];
	for (long i = 0; i < n; i++) {
		snprintf(name, sizeof name, "bench.%ld", i);
		int fd = open(name, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
		if (fd < 0) die("create");
		if (write(fd, "x", 1) != 1) die("write");
		close(fd);
		if (unlink(name) < 0) die("unlink");
	}
}

/* A byte back and forth between two processes over two pipes: n round
 * trips, each two writes, two reads, and two wakeups. */
static void pipe_case(long n) {
	int a[2], b[2];
	char c = 'x';
	if (pipe(a) < 0 || pipe(b) < 0) die("pipe");
	pid_t pid = fork();
	if (pid < 0) die("fork");
	if (pid == 0) {
		for (long i = 0; i < n; i++) {
			if (read(a[0], &c, 1) != 1) _exit(1);
			if (write(b[1], &c, 1) != 1) _exit(1);
		}
		_exit(0);
	}
	for (long i = 0; i < n; i++) {
		if (write(a[1], &c, 1) != 1) die("write");
		if (read(b[0], &c, 1) != 1) die("read");
	}
	int st;
	if (waitpid(pid, &st, 0) < 0 || !WIFEXITED(st) || WEXITSTATUS(st) != 0) die("pipe child");
}

/* Two threads taking turns through a futex word: n round trips, each two
 * FUTEX_WAKEs and up to two FUTEX_WAITs. */
static _Atomic int turn;
static long futex_n;

static void futex_wait(int want) {
	int v;
	while ((v = atomic_load(&turn)) != want)
		syscall(SYS_futex, &turn, FUTEX_WAIT_PRIVATE, v, NULL, NULL, 0);
}

static void futex_pass(int to) {
	atomic_store(&turn, to);
	syscall(SYS_futex, &turn, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
}

static void *futex_peer(void *arg) {
	(void)arg;
	for (long i = 0; i < futex_n; i++) {
		futex_wait(1);
		futex_pass(0);
	}
	return NULL;
}

static void futex_case(long n) {
	pthread_t t;
	futex_n = n;
	atomic_store(&turn, 0);
	if (pthread_create(&t, NULL, futex_peer, NULL) != 0) die("pthread_create");
	for (long i = 0; i < n; i++) {
		futex_pass(1);
		futex_wait(0);
	}
	pthread_join(t, NULL);
}

static void wait_ok(pid_t pid) {
	int st;
	if (waitpid(pid, &st, 0) < 0) die("waitpid");
	if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
		errno = 0;
		die("child failed");
	}
}

/* fork, and the child exits at once. */
static void fork_wait(long n) {
	for (long i = 0; i < n; i++) {
		pid_t pid = fork();
		if (pid < 0) die("fork");
		if (pid == 0) _exit(0);
		wait_ok(pid);
	}
}

/* fork, and the child runs `linux nop`. */
static void fork_exec(long n) {
	for (long i = 0; i < n; i++) {
		pid_t pid = fork();
		if (pid < 0) die("fork");
		if (pid == 0) {
			char *argv[] = { self, "nop", NULL };
			char *envp[] = { NULL };
			execve(self, argv, envp);
			_exit(127);
		}
		wait_ok(pid);
	}
}

static void *nothing(void *arg) { return arg; }

/* pthread_create and pthread_join of a thread that returns at once. */
static void thread_case(long n) {
	for (long i = 0; i < n; i++) {
		pthread_t t;
		if (pthread_create(&t, NULL, nothing, NULL) != 0) die("pthread_create");
		pthread_join(t, NULL);
	}
}

static const struct {
	const char *name;
	void (*fn)(long);
} cases[] = {
	{ "getpid", getpid_case },
	{ "open_close", open_close },
	{ "stat", stat_case },
	{ "stat_root", stat_root },
	{ "create", create_case },
	{ "pipe", pipe_case },
	{ "futex", futex_case },
	{ "fork_wait", fork_wait },
	{ "fork_exec", fork_exec },
	{ "thread", thread_case },
};

int main(int argc, char **argv) {
	self = argv[0];
	if (argc >= 2 && strcmp(argv[1], "nop") == 0) return 0;
	if (argc != 3) {
		fprintf(stderr, "usage: linux CASE N\n");
		return 2;
	}
	long n = atol(argv[2]);
	/* What a host path costs beyond a path in memory: resolving it on the
	 * host and checking the policy (tests/bench.zig gives this case a
	 * longer one), plus the host's own stat. */
	if (strcmp(argv[1], "policy") == 0) {
		long long t0 = now();
		stat_case(n);
		long long t1 = now();
		stat_root(n);
		printf("%lld\n", (t1 - t0) - (now() - t1));
		return 0;
	}
	for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
		if (strcmp(argv[1], cases[i].name) != 0) continue;
		long long t0 = now();
		cases[i].fn(n);
		printf("%lld\n", now() - t0);
		return 0;
	}
	fprintf(stderr, "linux bench: no case %s\n", argv[1]);
	return 2;
}
