// Xwayland for X11 programs (design/wayland-compositor.md).
//
// h9wl listens on X11's socket for the display itself and starts Xwayland
// when the first X11 client connects, handing it the listening sockets with
// -listenfd and a Wayland connection of its own with WAYLAND_SOCKET.
// Xwayland runs rootful: its root window is one h9wl window, which h9wl
// keeps fullscreen and under the Wayland windows, and X11 programs' windows
// are inside it, managed by whatever X11 window manager the guest runs (or
// none). It isn't -fullscreen, whose root keeps its first size and is
// scaled to the output; a windowed root takes each configure's size, so
// the X screen follows h9's window when it resizes.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "h9wl.h"

static int xfd[2] = {-1, -1};
static struct wl_event_source *xev[2];
static int dispno;
static struct wl_listener client_gone;

static void on_client_gone(struct wl_listener *l, void *data) {
	server.xwayland = NULL;
}

static int listen_unix(const char *path, bool abstract) {
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return -1;
	struct sockaddr_un a = {.sun_family = AF_UNIX};
	socklen_t len;
	if (abstract) {
		a.sun_path[0] = 0;
		strncpy(a.sun_path + 1, path, sizeof a.sun_path - 2);
		len = offsetof(struct sockaddr_un, sun_path) + 1 + strlen(path);
	} else {
		unlink(path);
		strncpy(a.sun_path, path, sizeof a.sun_path - 1);
		len = sizeof a;
	}
	if (bind(fd, (struct sockaddr *)&a, len) < 0 || listen(fd, 16) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

static void start(void) {
	for (int i = 0; i < 2; i++)
		if (xev[i]) {
			wl_event_source_remove(xev[i]);
			xev[i] = NULL;
		}
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) < 0) {
		fprintf(stderr, "h9wl: Xwayland: socketpair: %s\n", strerror(errno));
		return;
	}
	struct wl_client *client = wl_client_create(server.display, sv[0]);
	if (!client) {
		close(sv[0]);
		close(sv[1]);
		return;
	}
	server.xwayland = client;
	client_gone.notify = on_client_gone;
	wl_client_add_destroy_listener(client, &client_gone);
	char disp[16], geom[32];
	// The root's first size, before h9wl's first configure.
	snprintf(geom, sizeof geom, "%dx%d", server.mode.w, server.mode.h);
	snprintf(disp, sizeof disp, ":%d", dispno);
	pid_t pid = fork();
	if (pid == 0) {
		sigset_t none;
		sigemptyset(&none);
		sigprocmask(SIG_SETMASK, &none, NULL);
		char fds[2][16], ws[16];
		int n = 0;
		for (int i = 0; i < 2; i++)
			if (xfd[i] >= 0) {
				fcntl(xfd[i], F_SETFD, 0);
				snprintf(fds[n++], 16, "%d", xfd[i]);
			}
		fcntl(sv[1], F_SETFD, 0);
		snprintf(ws, sizeof ws, "%d", sv[1]);
		setenv("WAYLAND_SOCKET", ws, 1);
		char *argv[16];
		int a = 0;
		argv[a++] = "Xwayland";
		argv[a++] = disp;
		argv[a++] = "-geometry";
		argv[a++] = geom;
		// h9wl takes wl_shm buffers, and the guest has no GL driver.
		argv[a++] = "-shm";
		argv[a++] = "-noreset";
		argv[a++] = "-nolisten";
		argv[a++] = "tcp";
		for (int i = 0; i < n; i++) {
			argv[a++] = "-listenfd";
			argv[a++] = fds[i];
		}
		argv[a] = NULL;
		execvp("Xwayland", argv);
		fprintf(stderr, "h9wl: Xwayland: %s\n", strerror(errno));
		_exit(127);
	}
	close(sv[1]);
	if (pid < 0) fprintf(stderr, "h9wl: Xwayland: fork: %s\n", strerror(errno));
	else fprintf(stderr, "h9wl: started Xwayland on %s\n", disp);
}

static int on_x(int fd, uint32_t mask, void *data) {
	start();
	return 0;
}

int xwayland_init(const char *display) {
	dispno = atoi(display + 1);
	char path[64];
	mkdir("/tmp/.X11-unix", 01777);
	snprintf(path, sizeof path, "/tmp/.X11-unix/X%d", dispno);
	xfd[0] = listen_unix(path, false);
	xfd[1] = listen_unix(path, true);
	if (xfd[0] < 0 && xfd[1] < 0) {
		fprintf(stderr, "h9wl: Xwayland: can't listen on %s: %s\n", path, strerror(errno));
		return -1;
	}
	for (int i = 0; i < 2; i++)
		if (xfd[i] >= 0) xev[i] = wl_event_loop_add_fd(server.loop, xfd[i], WL_EVENT_READABLE, on_x, NULL);
	setenv("DISPLAY", display, 1);
	return 0;
}
