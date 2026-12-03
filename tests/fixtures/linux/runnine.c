/* A Linux program running 9front programs, as Go's os/exec does: vfork
 * (clone with CLONE_VFORK) and exec. Each case prints "ok NAME" or what
 * went wrong.
 *
 * "vfork": the parent is released at the child's exec of a 9front
 * program, not at its exit: the child runs rc, which waits on a pipe the
 * parent writes only once it's back from vfork.
 *
 * "kill" and "term": SIGKILL or SIGTERM to a 9front rc stops it.
 *
 * "group": the child puts itself in a new process group before it
 * execs rc, which starts a 9front child of its own that holds the
 * output pipe open; SIGKILL to the group stops both, so the pipe reads
 * EOF. */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static char *const rc = "/9/bin/rc";

/* vfork and exec rc -c cmd, with in and out its stdin and stdout when
 * they're not -1, in a new process group when pg is set. */
static pid_t spawn(const char *cmd, int in, int out, int pg) {
	char *argv[] = {rc, "-c", (char *)cmd, NULL};
	pid_t pid = vfork();
	if (pid == 0) {
		if (pg) setpgid(0, 0);
		if (in >= 0) dup2(in, 0);
		if (out >= 0) dup2(out, 1);
		execv(rc, argv);
		_exit(127);
	}
	return pid;
}

/* Waits up to ms for fd to read EOF, discarding what it reads; 1 on EOF. */
static int eofwithin(int fd, int ms) {
	char buf[256];
	for (;;) {
		struct pollfd p = {fd, POLLIN, 0};
		int n = poll(&p, 1, ms);
		if (n <= 0) return 0;
		ssize_t r = read(fd, buf, sizeof buf);
		if (r <= 0) return 1;
	}
}

/* Waits up to ms for pid; its status, or -1 if it's still running. */
static int waitwithin(pid_t pid, int ms) {
	for (int i = 0; i < ms / 10; i++) {
		int st;
		pid_t r = waitpid(pid, &st, WNOHANG);
		if (r == pid) return st;
		usleep(10000);
	}
	return -1;
}

static int casevfork(void) {
	int p[2];
	if (pipe(p) < 0) return printf("pipe: %s\n", strerror(errno)), 1;
	/* rc reads a line from the pipe and echoes it. If vfork holds the
	 * parent until rc exits, nobody writes the line. */
	pid_t pid = spawn("read; echo got", p[0], -1, 0);
	if (pid < 0) return printf("vfork: %s\n", strerror(errno)), 1;
	close(p[0]);
	printf("parent back\n");
	fflush(stdout);
	if (write(p[1], "line\n", 5) != 5) return printf("write: %s\n", strerror(errno)), 1;
	close(p[1]);
	int st = waitwithin(pid, 10000);
	if (st < 0) return printf("rc still running\n"), 1;
	if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) return printf("status %#x\n", st), 1;
	printf("ok vfork\n");
	return 0;
}

static int casesig(const char *name, int sig) {
	pid_t pid = spawn("sleep 100", -1, -1, 0);
	if (pid < 0) return printf("vfork: %s\n", strerror(errno)), 1;
	usleep(200000);
	if (kill(pid, sig) < 0) return printf("kill: %s\n", strerror(errno)), 1;
	int st = waitwithin(pid, 10000);
	if (st < 0) {
		kill(pid, SIGKILL);
		return printf("rc still running after %s\n", name), 1;
	}
	if (!WIFSIGNALED(st) && !(WIFEXITED(st) && WEXITSTATUS(st) != 0))
		return printf("status %#x\n", st), 1;
	printf("ok %s\n", name);
	return 0;
}

static int casegroup(int sig, const char *name) {
	int p[2];
	if (pipe(p) < 0) return printf("pipe: %s\n", strerror(errno)), 1;
	/* rc's child sleep holds the pipe too. */
	pid_t pid = spawn("sleep 100; echo done", -1, p[1], 1);
	if (pid < 0) return printf("vfork: %s\n", strerror(errno)), 1;
	close(p[1]);
	usleep(300000);
	if (kill(-pid, sig) < 0) return printf("kill: %s\n", strerror(errno)), 1;
	int eof = eofwithin(p[0], 10000);
	int st = waitwithin(pid, 5000);
	if (st < 0) return printf("rc still running after %s to its group\n", name), 1;
	if (!eof) return printf("rc's child still holds the pipe after %s to the group\n", name), 1;
	printf("ok %s\n", name);
	return 0;
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	if (argc < 2) return fprintf(stderr, "usage: runnine vfork|kill|term|group|groupterm\n"), 2;
	if (strcmp(argv[1], "vfork") == 0) return casevfork();
	if (strcmp(argv[1], "kill") == 0) return casesig("kill", SIGKILL);
	if (strcmp(argv[1], "term") == 0) return casesig("term", SIGTERM);
	if (strcmp(argv[1], "group") == 0) return casegroup(SIGKILL, "group");
	if (strcmp(argv[1], "groupterm") == 0) return casegroup(SIGTERM, "groupterm");
	return fprintf(stderr, "runnine: unknown case %s\n", argv[1]), 2;
}
