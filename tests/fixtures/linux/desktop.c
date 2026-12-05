/* What desktop programs (Chromium, weston, GTK, and SDL) need of the Linux
 * ABI beyond the basics: each case named on the command line prints
 * "ok NAME" or "FAIL NAME: why". */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

static int failed;

#define CHECK(name, cond) do { if (!(cond)) { printf("FAIL %s: %s (errno %d %s)\n", name, #cond, errno, strerror(errno)); failed = 1; return; } } while (0)

static void *park(void *a) {
	int *fd = a;
	char c;
	read(*fd, &c, 1);
	return 0;
}

/* /proc/self/task's link count is 2 plus the threads, as Chromium's
 * zygote checks before it forks. */
static void tasklinks(void) {
	struct stat st;
	CHECK("tasklinks", stat("/proc/self/task", &st) == 0);
	CHECK("tasklinks", st.st_nlink == 3);
	int p[2];
	CHECK("tasklinks", pipe(p) == 0);
	pthread_t t;
	CHECK("tasklinks", pthread_create(&t, 0, park, &p[0]) == 0);
	/* The thread may not be listed the moment clone returns. */
	for (int i = 0; i < 100; i++) {
		CHECK("tasklinks", stat("/proc/self/task", &st) == 0);
		if (st.st_nlink == 4)
			break;
		usleep(10000);
	}
	CHECK("tasklinks", st.st_nlink == 4);
	write(p[1], "x", 1);
	pthread_join(t, 0);
	printf("ok tasklinks\n");
}

/* A route socket's dump ends with NLMSG_DONE, and then the socket is idle:
 * MSG_DONTWAIT is EAGAIN and poll doesn't see it ready. */
static void netlinkidle(void) {
	int fd = socket(AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
	CHECK("netlinkidle", fd >= 0);
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK, .nl_groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR };
	CHECK("netlinkidle", bind(fd, (struct sockaddr *)&sa, sizeof sa) == 0);
	struct { struct nlmsghdr h; struct rtgenmsg g; } req = {
		.h = { .nlmsg_len = sizeof req, .nlmsg_type = RTM_GETADDR, .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP, .nlmsg_seq = 1 },
		.g = { .rtgen_family = AF_UNSPEC },
	};
	CHECK("netlinkidle", send(fd, &req, sizeof req, 0) == sizeof req);
	char buf[8192];
	int done = 0;
	for (int i = 0; i < 64 && !done; i++) {
		ssize_t n = recv(fd, buf, sizeof buf, MSG_DONTWAIT);
		CHECK("netlinkidle", n > 0);
		for (struct nlmsghdr *h = (void *)buf; NLMSG_OK(h, n); h = NLMSG_NEXT(h, n))
			if (h->nlmsg_type == NLMSG_DONE)
				done = 1;
	}
	CHECK("netlinkidle", done);
	errno = 0;
	CHECK("netlinkidle", recv(fd, buf, sizeof buf, MSG_DONTWAIT) < 0 && errno == EAGAIN);
	struct pollfd pf = { .fd = fd, .events = POLLIN };
	CHECK("netlinkidle", poll(&pf, 1, 50) == 0);
	close(fd);
	printf("ok netlinkidle\n");
}

/* recv and recvmsg with MSG_DONTWAIT on a blocking Unix socket are
 * EAGAIN when nothing's there, as libwayland reads. */
static void dontwait(void) {
	int sv[2];
	CHECK("dontwait", socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
	char b[16];
	errno = 0;
	CHECK("dontwait", recv(sv[0], b, sizeof b, MSG_DONTWAIT) < 0 && errno == EAGAIN);
	struct iovec iov = { b, sizeof b };
	struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1 };
	errno = 0;
	CHECK("dontwait", recvmsg(sv[0], &m, MSG_DONTWAIT | MSG_CMSG_CLOEXEC) < 0 && errno == EAGAIN);
	CHECK("dontwait", write(sv[1], "hi", 2) == 2);
	CHECK("dontwait", recvmsg(sv[0], &m, MSG_DONTWAIT) == 2);
	printf("ok dontwait\n");
}

/* mremap grows a MAP_SHARED mapping of a memfd, as wl_shm_pool.resize
 * does: the new mapping shows the same pages, and the file's later ones. */
static void mremapshared(void) {
	int fd = memfd_create("pool", MFD_CLOEXEC);
	CHECK("mremapshared", fd >= 0);
	CHECK("mremapshared", ftruncate(fd, 4096) == 0);
	char *a = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	CHECK("mremapshared", a != MAP_FAILED);
	strcpy(a, "first");
	size_t big = 300000;
	CHECK("mremapshared", ftruncate(fd, big) == 0);
	char *b = mremap(a, 4096, big, MREMAP_MAYMOVE);
	CHECK("mremapshared", b != MAP_FAILED);
	CHECK("mremapshared", strcmp(b, "first") == 0);
	strcpy(b + big - 16, "last");
	char r[8] = {0};
	CHECK("mremapshared", pread(fd, r, 5, big - 16) == 5 && strcmp(r, "last") == 0);
	/* A second mapping of the file sees the first's stores. */
	char *c = mmap(0, big, PROT_READ, MAP_SHARED, fd, 0);
	CHECK("mremapshared", c != MAP_FAILED && strcmp(c, "first") == 0 && strcmp(c + big - 16, "last") == 0);
	b[1] = 'X';
	CHECK("mremapshared", c[1] == 'X');
	/* Unaligned sizes round up, as Linux's do. */
	char *d = mremap(b, big, big + 0x1280, MREMAP_MAYMOVE);
	CHECK("mremapshared", d != MAP_FAILED && d[1] == 'X');
	munmap(c, big);
	munmap(d, big + 0x1280);
	close(fd);
	printf("ok mremapshared\n");
}

/* /proc/self/oom_score_adj reads 0 and takes writes, as Chromium sets it
 * for each renderer. */
static void oomadj(void) {
	int fd = open("/proc/self/oom_score_adj", O_RDWR);
	CHECK("oomadj", fd >= 0);
	char b[8] = {0};
	CHECK("oomadj", read(fd, b, sizeof b - 1) == 2 && strcmp(b, "0\n") == 0);
	CHECK("oomadj", write(fd, "300", 3) == 3);
	close(fd);
	printf("ok oomadj\n");
}

int main(int argc, char **argv) {
	setvbuf(stdout, 0, _IONBF, 0);
	for (int i = 1; i < argc; i++) {
		const char *n = argv[i];
		int all = strcmp(n, "all") == 0;
		if (all || !strcmp(n, "tasklinks")) tasklinks();
		if (all || !strcmp(n, "netlinkidle")) netlinkidle();
		if (all || !strcmp(n, "dontwait")) dontwait();
		if (all || !strcmp(n, "mremapshared")) mremapshared();
		if (all || !strcmp(n, "oomadj")) oomadj();
	}
	return failed;
}
