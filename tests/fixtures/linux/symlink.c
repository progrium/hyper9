/* Linux symlinks (design/epoch-0/linux-symlinks.md), hard links and
 * renames (design/file-interface.md), and openat2's RESOLVE_ flags: each
 * case named on the command line prints "ok NAME" or "FAIL NAME: why".
 * The links are made in $DIR, or /tmp. "all" runs the symlink cases. */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int failed;

#define CHECK(name, cond) do { if (!(cond)) { printf("FAIL %s: %s (errno %d %s)\n", name, #cond, errno, strerror(errno)); failed = 1; return; } } while (0)

static char path[4][256];

/* A fresh name in $DIR, in slot i. */
static const char *fresh(int i, const char *name) {
	const char *d = getenv("DIR");
	snprintf(path[i], sizeof path[i], "%s/%s", d ? d : "/tmp", name);
	unlink(path[i]);
	return path[i];
}

static const char *dir(void) {
	const char *d = getenv("DIR");
	return d ? d : "/tmp";
}

/* d_type of name in $DIR, or -1. */
static int dtype(const char *name) {
	DIR *dp = opendir(dir());
	struct dirent *de;
	int t = -1;
	if (dp == NULL)
		return -1;
	while ((de = readdir(dp)) != NULL)
		if (strcmp(de->d_name, name) == 0)
			t = de->d_type;
	closedir(dp);
	return t;
}

/* lstat, fstatat with AT_SYMLINK_NOFOLLOW, readlink, getdents, and
 * O_NOFOLLOW act on a link, a dangling one too; stat and open follow it. */
static void nofollow(void) {
	const char *f = fresh(0, "sl.f"), *l = fresh(1, "sl.l"), *d = fresh(2, "sl.d");
	struct stat st;
	char buf[64];
	int fd;
	ssize_t n;

	fd = open(f, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	CHECK("nofollow", fd >= 0);
	CHECK("nofollow", write(fd, "hello", 5) == 5);
	close(fd);
	CHECK("nofollow", symlink("sl.f", l) == 0);
	CHECK("nofollow", symlink("sl.nowhere", d) == 0);
	CHECK("nofollow", lstat(l, &st) == 0 && S_ISLNK(st.st_mode) && st.st_size == 4);
	CHECK("nofollow", fstatat(AT_FDCWD, l, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode));
	CHECK("nofollow", stat(l, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == 5);
	n = readlink(l, buf, sizeof buf);
	CHECK("nofollow", n == 4 && memcmp(buf, "sl.f", 4) == 0);
	CHECK("nofollow", lstat(d, &st) == 0 && S_ISLNK(st.st_mode));
	errno = 0;
	CHECK("nofollow", stat(d, &st) < 0 && errno == ENOENT);
	CHECK("nofollow", dtype("sl.l") == DT_LNK && dtype("sl.d") == DT_LNK && dtype("sl.f") == DT_REG);
	errno = 0;
	CHECK("nofollow", open(l, O_RDONLY | O_NOFOLLOW) < 0 && errno == ELOOP);
	fd = open(l, O_RDONLY);
	CHECK("nofollow", fd >= 0);
	n = read(fd, buf, sizeof buf);
	close(fd);
	CHECK("nofollow", n == 5 && memcmp(buf, "hello", 5) == 0);
	/* rename and unlink act on the link, not its target. */
	CHECK("nofollow", rename(d, fresh(3, "sl.d2")) == 0);
	CHECK("nofollow", lstat(path[3], &st) == 0 && S_ISLNK(st.st_mode));
	CHECK("nofollow", unlink(l) == 0 && unlink(path[3]) == 0);
	CHECK("nofollow", stat(f, &st) == 0 && st.st_size == 5);
	unlink(f);
	printf("ok nofollow\n");
}

/* A loop of links is ELOOP. */
static void loop(void) {
	const char *a = fresh(0, "sl.a"), *b = fresh(1, "sl.b");
	struct stat st;

	CHECK("loop", symlink("sl.b", a) == 0 && symlink("sl.a", b) == 0);
	errno = 0;
	CHECK("loop", open(a, O_RDONLY) < 0 && errno == ELOOP);
	errno = 0;
	CHECK("loop", stat(a, &st) < 0 && errno == ELOOP);
	CHECK("loop", lstat(a, &st) == 0 && S_ISLNK(st.st_mode));
	unlink(a);
	unlink(b);
	printf("ok loop\n");
}

/* /proc/self/fd/N of a file removed since it was opened still opens. */
static void deleted(void) {
	const char *f = fresh(0, "sl.gone");
	char p[64], buf[16];
	int fd, fd2;
	ssize_t n;

	fd = open(f, O_RDWR | O_CREAT | O_TRUNC, 0644);
	CHECK("deleted", fd >= 0);
	CHECK("deleted", write(fd, "still", 5) == 5);
	CHECK("deleted", unlink(f) == 0);
	snprintf(p, sizeof p, "/proc/self/fd/%d", fd);
	fd2 = open(p, O_RDONLY);
	CHECK("deleted", fd2 >= 0);
	n = pread(fd2, buf, sizeof buf, 0);
	CHECK("deleted", n == 5 && memcmp(buf, "still", 5) == 0);
	close(fd2);
	close(fd);
	printf("ok deleted\n");
}

/* Writes s to p, replacing it. */
static int put(const char *p, const char *s) {
	int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	int ok;
	if (fd < 0)
		return -1;
	ok = write(fd, s, strlen(s)) == (ssize_t)strlen(s);
	close(fd);
	return ok ? 0 : -1;
}

/* Whether p holds exactly s. */
static int holds(const char *p, const char *s) {
	char buf[64];
	int fd = open(p, O_RDONLY);
	ssize_t n;
	if (fd < 0)
		return 0;
	n = read(fd, buf, sizeof buf);
	close(fd);
	return n == (ssize_t)strlen(s) && memcmp(buf, s, n) == 0;
}

/* link makes a second name for the file, not a copy: one inode with a
 * link count of two, and a write through either name shows through the
 * other (design/file-interface.md). */
static void hardlink(void) {
	const char *a = fresh(0, "hl.a"), *b = fresh(1, "hl.b");
	struct stat sa, sb;
	int fd;

	CHECK("hardlink", put(a, "one") == 0);
	CHECK("hardlink", link(a, b) == 0);
	CHECK("hardlink", stat(a, &sa) == 0 && stat(b, &sb) == 0);
	CHECK("hardlink", sa.st_ino == sb.st_ino && sa.st_nlink == 2 && sb.st_nlink == 2);
	fd = open(b, O_WRONLY | O_APPEND);
	CHECK("hardlink", fd >= 0 && write(fd, "two", 3) == 3);
	close(fd);
	CHECK("hardlink", holds(a, "onetwo"));
	errno = 0;
	CHECK("hardlink", link(a, b) < 0 && errno == EEXIST);
	CHECK("hardlink", unlink(a) == 0);
	CHECK("hardlink", stat(b, &sb) == 0 && sb.st_nlink == 1 && holds(b, "onetwo"));
	unlink(b);
	printf("ok hardlink\n");
}

/* rename across directories moves the file itself and replaces what the
 * new name was in one step: the same inode at the new name, and an fd
 * open on the replaced file still reads it. A directory moves whole
 * (design/file-interface.md). */
static void renamedir(void) {
	char da[256], db[256], a[300], b[300], y[300], d[300], dy[320];
	struct stat sa, st;
	char buf[8];
	int fd;

	snprintf(da, sizeof da, "%s/rn.a", dir());
	snprintf(db, sizeof db, "%s/rn.b", dir());
	snprintf(a, sizeof a, "%s/x", da);
	snprintf(b, sizeof b, "%s/x", db);
	snprintf(y, sizeof y, "%s/y", da);
	snprintf(d, sizeof d, "%s/d", db);
	snprintf(dy, sizeof dy, "%s/y", d);
	unlink(a);
	unlink(b);
	unlink(y);
	unlink(dy);
	rmdir(d);
	rmdir(da);
	rmdir(db);
	CHECK("renamedir", mkdir(da, 0755) == 0 && mkdir(db, 0755) == 0);
	CHECK("renamedir", put(a, "new") == 0 && put(b, "old") == 0 && put(y, "y") == 0);
	CHECK("renamedir", stat(a, &sa) == 0);
	fd = open(b, O_RDONLY);
	CHECK("renamedir", fd >= 0);
	CHECK("renamedir", rename(a, b) == 0);
	errno = 0;
	CHECK("renamedir", stat(a, &st) < 0 && errno == ENOENT);
	CHECK("renamedir", stat(b, &st) == 0 && st.st_ino == sa.st_ino && holds(b, "new"));
	CHECK("renamedir", pread(fd, buf, sizeof buf, 0) == 3 && memcmp(buf, "old", 3) == 0);
	close(fd);
	CHECK("renamedir", rename(da, d) == 0 && holds(dy, "y"));
	errno = 0;
	CHECK("renamedir", stat(da, &st) < 0 && errno == ENOENT);
	unlink(dy);
	unlink(b);
	rmdir(d);
	rmdir(db);
	printf("ok renamedir\n");
}

#ifndef SYS_openat2
#define SYS_openat2 437
#endif

/* struct open_how, as Linux's uapi has it. */
struct how {
	unsigned long long flags, mode, resolve;
};

#define RESOLVE_NO_XDEV 0x01
#define RESOLVE_NO_MAGICLINKS 0x02
#define RESOLVE_NO_SYMLINKS 0x04
#define RESOLVE_BENEATH 0x08
#define RESOLVE_IN_ROOT 0x10
#define RESOLVE_CACHED 0x20

/* openat2, with mode 0644 for a create. */
static int openat2_(int dirfd, const char *path, unsigned long long flags, unsigned long long resolve) {
	struct how h = {flags, (flags & O_CREAT) ? 0644 : 0, resolve};
	return syscall(SYS_openat2, dirfd, path, &h, sizeof h);
}

/* Whether fd reads exactly s; closes it. */
static int fdholds(int fd, const char *s) {
	char buf[64];
	ssize_t n;
	if (fd < 0)
		return 0;
	n = read(fd, buf, sizeof buf);
	close(fd);
	return n == (ssize_t)strlen(s) && memcmp(buf, s, n) == 0;
}

/* openat2's tree in $DIR/o2: etc/f holds "outside", and r, the root the
 * cases open from, has etc/f holding "inside", a directory sub, and links
 * abs -> /etc/f, up -> ../etc/f (out of r), lnk -> etc, and dd -> sub/../..
 * Returns r's fd. */
static int o2tree(void) {
	char b[300];
	const char *names[] = {"r/abs", "r/up", "r/lnk", "r/dd", "r/etc/f", "etc/f", "r/new"};
	const char *dirs[] = {"r/sub", "r/etc", "r", "etc", ""};
	for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
		snprintf(b, sizeof b, "%s/o2/%s", dir(), names[i]);
		unlink(b);
	}
	for (size_t i = 0; i < sizeof dirs / sizeof *dirs; i++) {
		snprintf(b, sizeof b, "%s/o2/%s", dir(), dirs[i]);
		rmdir(b);
	}
	const char *mk[] = {"", "etc", "r", "r/etc", "r/sub"};
	for (size_t i = 0; i < sizeof mk / sizeof *mk; i++) {
		snprintf(b, sizeof b, "%s/o2/%s", dir(), mk[i]);
		if (mkdir(b, 0755) < 0)
			return -1;
	}
	snprintf(b, sizeof b, "%s/o2/etc/f", dir());
	if (put(b, "outside") < 0)
		return -1;
	snprintf(b, sizeof b, "%s/o2/r/etc/f", dir());
	if (put(b, "inside") < 0)
		return -1;
	const char *links[][2] = {{"/etc/f", "abs"}, {"../etc/f", "up"}, {"etc", "lnk"}, {"sub/../..", "dd"}};
	for (size_t i = 0; i < 4; i++) {
		snprintf(b, sizeof b, "%s/o2/r/%s", dir(), links[i][1]);
		if (symlink(links[i][0], b) < 0)
			return -1;
	}
	snprintf(b, sizeof b, "%s/o2/r", dir());
	return open(b, O_RDONLY | O_DIRECTORY);
}

/* RESOLVE_IN_ROOT resolves as though r were /: an absolute path, an
 * absolute link, and .. (in the path or in a link) all stay in r, as
 * FEX-Emu needs to find its x86 guest's files in the guest's root. */
static void openat2_root(void) {
	int r = o2tree();
	CHECK("openat2_root", r >= 0);
	CHECK("openat2_root", fdholds(openat2_(r, "etc/f", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "/etc/f", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "abs", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "up", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "../../../etc/f", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "dd/etc/f", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	CHECK("openat2_root", fdholds(openat2_(r, "lnk/../sub/../lnk/f", O_RDONLY, RESOLVE_IN_ROOT), "inside"));
	/* Without the flag, the same names leave r. */
	CHECK("openat2_root", fdholds(openat2_(r, "up", O_RDONLY, 0), "outside"));
	/* O_CREAT makes the file in r, through an absolute link to the
	 * directory; O_NOFOLLOW on a link is ELOOP. */
	int fd = openat2_(r, "/lnk/../new", O_WRONLY | O_CREAT | O_EXCL, RESOLVE_IN_ROOT);
	CHECK("openat2_root", fd >= 0 && write(fd, "n", 1) == 1);
	close(fd);
	CHECK("openat2_root", fdholds(openat(r, "new", O_RDONLY), "n"));
	errno = 0;
	CHECK("openat2_root", openat2_(r, "abs", O_RDONLY | O_NOFOLLOW, RESOLVE_IN_ROOT) < 0 && errno == ELOOP);
	/* "/" and ".." name r itself. */
	fd = openat2_(r, "..", O_RDONLY | O_DIRECTORY, RESOLVE_IN_ROOT);
	CHECK("openat2_root", fd >= 0 && fdholds(openat(fd, "etc/f", O_RDONLY), "inside"));
	close(fd);
	close(r);
	printf("ok openat2_root\n");
}

/* RESOLVE_BENEATH refuses to leave r with EXDEV: an absolute path, an
 * absolute link, and a .. above r, even one that comes back. A .. that
 * stays under r is fine. */
static void openat2_beneath(void) {
	int r = o2tree();
	CHECK("openat2_beneath", r >= 0);
	CHECK("openat2_beneath", fdholds(openat2_(r, "sub/../etc/f", O_RDONLY, RESOLVE_BENEATH), "inside"));
	CHECK("openat2_beneath", fdholds(openat2_(r, "lnk/f", O_RDONLY, RESOLVE_BENEATH), "inside"));
	const char *out[] = {"/etc/f", "abs", "up", "../r/etc/f", "dd/r/etc/f"};
	for (size_t i = 0; i < sizeof out / sizeof *out; i++) {
		errno = 0;
		CHECK("openat2_beneath", openat2_(r, out[i], O_RDONLY, RESOLVE_BENEATH) < 0 && errno == EXDEV);
	}
	errno = 0;
	CHECK("openat2_beneath", openat2_(r, "etc/f", O_RDONLY, RESOLVE_BENEATH | RESOLVE_IN_ROOT) < 0 && errno == EINVAL);
	close(r);
	printf("ok openat2_beneath\n");
}

/* RESOLVE_NO_SYMLINKS makes any link in the path ELOOP, a directory's
 * in the middle too; a path with none opens. */
static void openat2_nosym(void) {
	int r = o2tree();
	CHECK("openat2_nosym", r >= 0);
	CHECK("openat2_nosym", fdholds(openat2_(r, "etc/f", O_RDONLY, RESOLVE_NO_SYMLINKS), "inside"));
	errno = 0;
	CHECK("openat2_nosym", openat2_(r, "abs", O_RDONLY, RESOLVE_NO_SYMLINKS) < 0 && errno == ELOOP);
	errno = 0;
	CHECK("openat2_nosym", openat2_(r, "lnk/f", O_RDONLY, RESOLVE_NO_SYMLINKS) < 0 && errno == ELOOP);
	errno = 0;
	CHECK("openat2_nosym", openat2_(r, "lnk/f", O_RDONLY, RESOLVE_NO_SYMLINKS | RESOLVE_IN_ROOT) < 0 && errno == ELOOP);
	close(r);
	printf("ok openat2_nosym\n");
}

/* With no resolve flags, openat2 is openat; open_how is checked as
 * Linux checks it; and the flags h9 has no use for say so. */
static void openat2_plain(void) {
	int r = o2tree();
	CHECK("openat2_plain", r >= 0);
	CHECK("openat2_plain", fdholds(openat2_(r, "up", O_RDONLY, 0), "outside"));
	char b[300];
	snprintf(b, sizeof b, "%s/o2/r/etc/f", dir());
	CHECK("openat2_plain", fdholds(openat2_(AT_FDCWD, b, O_RDONLY, 0), "inside"));
	/* A mode, with O_CREAT. */
	struct how h = {O_WRONLY | O_CREAT | O_EXCL, 0640, 0};
	int fd = syscall(SYS_openat2, r, "new", &h, sizeof h);
	CHECK("openat2_plain", fd >= 0 && write(fd, "n", 1) == 1);
	close(fd);
	CHECK("openat2_plain", fdholds(openat(r, "new", O_RDONLY), "n"));
	/* A mode without O_CREAT, or with bits past 07777, is EINVAL. */
	struct how bad = {O_RDONLY, 0644, 0};
	errno = 0;
	CHECK("openat2_plain", syscall(SYS_openat2, r, "etc/f", &bad, sizeof bad) < 0 && errno == EINVAL);
	/* Smaller than the first version is EINVAL; a larger struct is
	 * fine if what follows is zero, and E2BIG if it isn't. */
	struct {
		struct how h;
		unsigned long long more;
	} big = {{O_RDONLY, 0, 0}, 0};
	errno = 0;
	CHECK("openat2_plain", syscall(SYS_openat2, r, "etc/f", &big, 16) < 0 && errno == EINVAL);
	CHECK("openat2_plain", fdholds(syscall(SYS_openat2, r, "etc/f", &big, sizeof big), "inside"));
	big.more = 1;
	errno = 0;
	CHECK("openat2_plain", syscall(SYS_openat2, r, "etc/f", &big, sizeof big) < 0 && errno == E2BIG);
	/* An unknown resolve bit is EINVAL; RESOLVE_CACHED is EAGAIN, as
	 * when Linux's cache misses. */
	errno = 0;
	CHECK("openat2_plain", openat2_(r, "etc/f", O_RDONLY, 0x40) < 0 && errno == EINVAL);
	errno = 0;
	CHECK("openat2_plain", openat2_(r, "etc/f", O_RDONLY, RESOLVE_CACHED) < 0 && errno == EAGAIN);
	/* /proc/self/fd/N opens as with openat, and RESOLVE_NO_MAGICLINKS
	 * refuses it. */
	snprintf(b, sizeof b, "/proc/self/fd/%d", r);
	fd = openat2_(AT_FDCWD, b, O_RDONLY | O_DIRECTORY, 0);
	CHECK("openat2_plain", fd >= 0 && fdholds(openat(fd, "etc/f", O_RDONLY), "inside"));
	close(fd);
	errno = 0;
	CHECK("openat2_plain", openat2_(AT_FDCWD, b, O_RDONLY, RESOLVE_NO_MAGICLINKS) < 0 && errno == ELOOP);
	close(r);
	printf("ok openat2_plain\n");
}

int main(int argc, char **argv) {
	setvbuf(stdout, 0, _IONBF, 0);
	for (int i = 1; i < argc; i++) {
		const char *n = argv[i];
		int all = strcmp(n, "all") == 0;
		if (all || !strcmp(n, "nofollow")) nofollow();
		if (all || !strcmp(n, "loop")) loop();
		if (all || !strcmp(n, "deleted")) deleted();
		if (!strcmp(n, "hardlink")) hardlink();
		if (!strcmp(n, "renamedir")) renamedir();
		if (!strcmp(n, "openat2_root")) openat2_root();
		if (!strcmp(n, "openat2_beneath")) openat2_beneath();
		if (!strcmp(n, "openat2_nosym")) openat2_nosym();
		if (!strcmp(n, "openat2_plain")) openat2_plain();
	}
	return failed;
}
