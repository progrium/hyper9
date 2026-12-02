/* Linux terminals in 9front windows (design/linux-window-tty.md): run on
 * a window's cons, each case appends "ok NAME ..." or "FAIL NAME: why" to
 * the log file named after it, since its stdout is the window.
 *
 *   wintty tty LOG        isatty and ttyname on fds 0 and 1
 *   wintty keys LOG N     reads N bytes in raw mode, and logs them in hex
 *   wintty sigint LOG     ^C in raw mode with ISIG: SIGINT
 *   wintty winch LOG S    counts SIGINT and SIGWINCH for S seconds
 *   wintty threads LOG S  the same, with a second thread asleep
 *   wintty hup LOG        waits for SIGHUP
 *   wintty term LOG       execs itself as `env`, which logs TERM
 *   wintty sleep LOG S    connects, then sleeps S seconds without reading
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static const char *logpath;

static void logf_(const char *fmt, ...) {
	char b[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(b, sizeof b, fmt, ap);
	va_end(ap);
	int fd = open(logpath, O_WRONLY | O_CREAT | O_APPEND, 0666);
	if (fd < 0)
		return;
	if (n > 0)
		write(fd, b, n < (int)sizeof b ? n : (int)sizeof b - 1);
	close(fd);
}

/* Connects the window (its first terminal call) and returns its termios:
 * through stdin, or stdout for a job rc runs with &, whose stdin is
 * /dev/null. */
static int connect_tty(const char *name, struct termios *t) {
	if (tcgetattr(0, t) != 0 && tcgetattr(1, t) != 0) {
		logf_("FAIL %s: tcgetattr: %s\n", name, strerror(errno));
		return -1;
	}
	return 0;
}

static void sleep_ms(long ms) {
	struct timespec ts = {ms / 1000, (ms % 1000) * 1000000};
	while (nanosleep(&ts, &ts) != 0 && errno == EINTR)
		;
}

static volatile sig_atomic_t nint, nwinch, nhup;
static void onint(int s) { (void)s; nint++; }
static void onwinch(int s) { (void)s; nwinch++; }
static void onhup(int s) { (void)s; nhup++; }

static void handle(int sig, void (*f)(int)) {
	struct sigaction sa;
	memset(&sa, 0, sizeof sa);
	sa.sa_handler = f;
	sigaction(sig, &sa, 0);
}

static void tty(void) {
	struct termios t;
	if (connect_tty("tty", &t) != 0)
		return;
	char *n = ttyname(0);
	if (!isatty(0) || !isatty(1) || n == 0) {
		logf_("FAIL tty: isatty %d %d, ttyname %s\n", isatty(0), isatty(1), n ? n : "none");
		return;
	}
	pid_t fg = tcgetpgrp(0);
	logf_("ok tty %s %s\n", n, fg == getpgrp() ? "fg" : "notfg");
}

static void keys(int want) {
	struct termios t, raw;
	if (connect_tty("keys", &t) != 0)
		return;
	raw = t;
	cfmakeraw(&raw);
	tcsetattr(0, TCSANOW, &raw);
	unsigned char b[64];
	int got = 0;
	while (got < want && got < (int)sizeof b) {
		int n = read(0, b + got, want - got);
		if (n <= 0)
			break;
		got += n;
	}
	tcsetattr(0, TCSANOW, &t);
	char hex[3 * sizeof b + 1];
	hex[0] = 0;
	for (int i = 0; i < got; i++)
		sprintf(hex + strlen(hex), i ? " %02x" : "%02x", b[i]);
	logf_("ok keys %s\n", hex);
}

static void sigint(void) {
	struct termios t, raw;
	if (connect_tty("sigint", &t) != 0)
		return;
	handle(SIGINT, onint);
	raw = t;
	raw.c_lflag &= ~(ICANON | ECHO);
	raw.c_cc[VMIN] = 1;
	raw.c_cc[VTIME] = 0;
	tcsetattr(0, TCSANOW, &raw);
	logf_("ready sigint\n");
	for (int i = 0; i < 200 && nint == 0; i++)
		sleep_ms(100);
	tcsetattr(0, TCSANOW, &t);
	logf_(nint ? "ok sigint\n" : "FAIL sigint: no SIGINT\n");
}

static void *sleeper(void *a) {
	(void)a;
	for (;;)
		sleep_ms(1000);
	return 0;
}

static void winch(int secs, int threads) {
	struct termios t;
	const char *name = threads ? "threads" : "winch";
	if (connect_tty(name, &t) != 0)
		return;
	handle(SIGINT, onint);
	handle(SIGWINCH, onwinch);
	if (threads) {
		pthread_t th;
		pthread_create(&th, 0, sleeper, 0);
	}
	struct winsize w;
	ioctl(0, TIOCGWINSZ, &w);
	logf_("ready %s %d %d\n", name, w.ws_row, w.ws_col);
	int seen = 0;
	for (int i = 0; i < secs * 10; i++) {
		sleep_ms(100);
		if (nwinch != seen) {
			seen = nwinch;
			ioctl(0, TIOCGWINSZ, &w);
			logf_("winch %d %d\n", w.ws_row, w.ws_col);
		}
	}
	logf_("ok %s ints %d winches %d\n", name, (int)nint, (int)nwinch);
}

static void hup(void) {
	struct termios t;
	if (connect_tty("hup", &t) != 0)
		return;
	handle(SIGHUP, onhup);
	/* vt interrupts its child's group as it exits. */
	signal(SIGINT, SIG_IGN);
	logf_("ready hup\n");
	for (int i = 0; i < 300 && nhup == 0; i++)
		sleep_ms(100);
	logf_(nhup ? "ok hup\n" : "FAIL hup: no SIGHUP\n");
}

static void term(char *self) {
	struct termios t;
	if (connect_tty("term", &t) != 0)
		return;
	struct winsize w;
	ioctl(0, TIOCGWINSZ, &w);
	logf_("size %d %d\n", w.ws_row, w.ws_col);
	char *argv[] = {self, "env", (char *)logpath, 0};
	extern char **environ;
	execve("/proc/self/exe", argv, environ);
	logf_("FAIL term: execve: %s\n", strerror(errno));
}

int main(int argc, char **argv) {
	if (argc < 3) {
		fprintf(stderr, "usage: wintty case log [arg]\n");
		return 2;
	}
	logpath = argv[2];
	const char *c = argv[1];
	int n = argc > 3 ? atoi(argv[3]) : 0;
	if (strcmp(c, "tty") == 0)
		tty();
	else if (strcmp(c, "keys") == 0)
		keys(n);
	else if (strcmp(c, "sigint") == 0)
		sigint();
	else if (strcmp(c, "winch") == 0)
		winch(n, 0);
	else if (strcmp(c, "threads") == 0)
		winch(n, 1);
	else if (strcmp(c, "hup") == 0)
		hup();
	else if (strcmp(c, "term") == 0)
		term(argv[0]);
	else if (strcmp(c, "env") == 0) {
		const char *t = getenv("TERM");
		logf_("ok term %s\n", t ? t : "unset");
	} else if (strcmp(c, "sleep") == 0) {
		struct termios t;
		if (connect_tty("sleep", &t) == 0) {
			logf_("ready sleep\n");
			sleep_ms(n * 1000L);
			logf_("ok sleep\n");
		}
	} else {
		logf_("FAIL %s: no such case\n", c);
		return 2;
	}
	return 0;
}
