/*
 * The presenter (design/gpu-screen.md); present.h describes it.
 */

#include "u.h"
#include "lib.h"
#include "dat.h"
#include "fns.h"
#include "error.h"

#include <draw.h>
#include <memdraw.h>
#include "screen.h"
#include "tsleep.h"
#include "present.h"

#ifndef H9_GPU_DAWN
H9pdev *h9_pdawn;
#endif

/*
 * The window backend's native window for a surface: the Cocoa backend's
 * CAMetalLayer (src/host/present-cocoa.m). Without one, a window uses
 * its backend's own flush.
 */
__attribute__((weak)) void*
h9_present_window(void)
{
	return nil;
}

enum {
	Framems = 16,	/* at most one frame this often, so flushes coalesce */
	Readbackms = 5000,
};

static struct {
	Lock	lk;	/* everything below up to the kproc's own state */
	Rendez	work;
	int	active;
	char	why[128];
	Rectangle	damage[H9maxdamage];
	int	ndamage;
	int	all;	/* the whole screen is damaged */
	int	resized;
	int	dx, dy;	/* the size the screen texture should have */
	uvlong	flushes;	/* flushes recorded */
	uvlong	shown;	/* flushes presented */
	/* a readback request: answered once shown >= rbmark */
	int	rbreq;
	int	rbdone;
	int	rbret;
	uvlong	rbmark;
	uchar	*rbbuf;
	long	rbn;
	H9sink	*sinks;
	uvlong	seq;
	void	*window;	/* the native window, or nil for the headless screen */
	/* scanout's claim (design/gpu-screen.md): a #G connection has the
	 * screen, and the presenter has given up its surface */
	void	*owner;
	void	(*resizedcb)(void*, int, int, int);
	int	claimreq;	/* 1 take it, -1 give it back */
	int	claimdone;
	/* on the headless screen, the claim's frames, staged here */
	uchar	*sbuf;
	int	sdx, sdy;
	Rectangle	sdamage[H9maxdamage];
	int	snd;
	int	spending;

	/* the kproc's own */
	int	held;
	int	toldx, toldy;	/* the size the claim was last told */
	H9pdev	*dev;
	Rendez	pace;
	uvlong	last;	/* when the last frame was presented */
	int	texdx, texdy;
} P;

static void
setwhy(char *s)
{
	strecpy(P.why, P.why+sizeof P.why, s);
}

int
h9_present_active(void)
{
	return P.active;
}

char*
h9_present_device(void)
{
	if(P.active)
		return P.dev->name;
	return P.why[0] ? P.why : "not started";
}

uvlong
h9_present_seq(void)
{
	return P.seq;
}

void
h9_present_addsink(H9sink *s)
{
	H9sink **l;

	lock(&P.lk);
	for(l = &P.sinks; *l != nil; l = &(*l)->next)
		;
	s->next = nil;
	*l = s;
	unlock(&P.lk);
}

/* Adds r to the pending damage. Called with P.lk held. */
static void
adddamage(Rectangle r)
{
	int i;

	if(P.all || badrect(r) || Dx(r) <= 0 || Dy(r) <= 0)
		return;
	for(i = 0; i < P.ndamage; i++){
		if(rectinrect(r, P.damage[i]))
			return;
		if(rectinrect(P.damage[i], r)){
			P.damage[i] = r;
			return;
		}
	}
	if(P.ndamage == H9maxdamage){
		/* Too many: the union of all of them. */
		for(i = 1; i < P.ndamage; i++)
			combinerect(&P.damage[0], P.damage[i]);
		combinerect(&P.damage[0], r);
		P.ndamage = 1;
		return;
	}
	P.damage[P.ndamage++] = r;
}

static int
haswork(void *a)
{
	USED(a);
	return P.all || P.ndamage > 0 || P.resized || P.rbreq || P.claimreq || P.spending;
}

void
h9_present_flush(Rectangle r)
{
	if(!P.active)
		return;
	lock(&P.lk);
	adddamage(r);
	P.flushes++;
	unlock(&P.lk);
	wakeup(&P.work);
}

void
h9_present_resize(int dx, int dy)
{
	if(!P.active)
		return;
	lock(&P.lk);
	P.dx = dx;
	P.dy = dy;
	P.resized = 1;
	P.all = 1;
	P.ndamage = 0;
	P.flushes++;
	unlock(&P.lk);
	wakeup(&P.work);
}

static void
fail(char *what, char *err)
{
	char buf[sizeof P.why];

	snprint(buf, sizeof buf, "%s: %s", what, err);
	iprint("h9: presenter: %s\n", buf);
	lock(&P.lk);
	setwhy(buf);
	unlock(&P.lk);
}

/*
 * The backend's display scale for scanout's size event: the Cocoa
 * window's backing scale (src/host/present-cocoa.m), else 1.
 */
__attribute__((weak)) int
h9_present_scale(void)
{
	return 1;
}

/* Presents the screen texture as a frame with damage f->damage. */
static int
show(H9frame *f, int all)
{
	char err[128];
	H9sink *s;

	if(all)
		f->ndamage = 0;
	f->dx = P.texdx;
	f->dy = P.texdy;
	f->seq = P.seq + 1;
	if(P.dev->present(P.dev, f, err, sizeof err) < 0){
		fail("present", err);
		return -1;
	}
	P.seq = f->seq;
	P.last = h9_tnow();
	for(s = P.sinks; s != nil; s = s->next)
		s->present(s, f);
	return 0;
}

static void
markshown(uvlong mark)
{
	lock(&P.lk);
	if(mark > P.shown)
		P.shown = mark;
	unlock(&P.lk);
}

/* Resizes the screen texture to gscreen's size if it changed. */
static int
fitscreen(int *changed)
{
	char err[128];
	int dx, dy;

	*changed = 0;
	if(gscreen == nil)
		return 0;
	dx = Dx(gscreen->r);
	dy = Dy(gscreen->r);
	if(dx == P.texdx && dy == P.texdy)
		return 0;
	if(P.dev->resize(P.dev, dx, dy, err, sizeof err) < 0){
		fail("resize", err);
		return -1;
	}
	P.texdx = dx;
	P.texdy = dy;
	*changed = 1;
	return 0;
}

/* Takes or gives back the screen for scanout's claim, on request. */
static int
claim(void)
{
	char err[128];
	int req, changed;

	lock(&P.lk);
	req = P.claimreq;
	unlock(&P.lk);
	if(req == 0)
		return 0;
	if(P.dev->hold(P.dev, req > 0, err, sizeof err) < 0){
		fail("hold", err);
		return -1;
	}
	P.held = req > 0;
	if(P.held){
		qlock(&drawlock);
		if(fitscreen(&changed) < 0){
			qunlock(&drawlock);
			return -1;
		}
		qunlock(&drawlock);
		P.toldx = P.texdx;
		P.toldy = P.texdy;
		P.resizedcb(P.owner, P.texdx, P.texdy, h9_present_scale());
	}
	lock(&P.lk);
	if(!P.held){
		/* devdraw's whole screen again */
		P.all = 1;
		P.spending = 0;
		P.snd = 0;
	}
	P.claimreq = 0;
	P.claimdone = 1;
	unlock(&P.lk);
	return 0;
}

/*
 * A frame while scanout holds the screen: devdraw's damage waits for the
 * release, which redraws the whole screen; a resize is told to the
 * claim; on the headless screen, the claim's staged frame is uploaded
 * and presented.
 */
static int
heldframe(void)
{
	H9frame f;
	uvlong mark;
	int i, n, changed;

	qlock(&drawlock);
	if(fitscreen(&changed) < 0){
		qunlock(&drawlock);
		return -1;
	}
	qunlock(&drawlock);
	if(P.texdx != P.toldx || P.texdy != P.toldy){
		P.toldx = P.texdx;
		P.toldy = P.texdy;
		P.resizedcb(P.owner, P.texdx, P.texdy, h9_present_scale());
	}
	memset(&f, 0, sizeof f);
	lock(&P.lk);
	P.ndamage = 0;
	P.all = 0;
	P.resized = 0;
	mark = P.flushes;
	n = 0;
	if(P.spending){
		for(i = 0; i < P.snd; i++){
			Rectangle r = P.sdamage[i];

			if(!rectclip(&r, Rect(0, 0, P.texdx, P.texdy)))
				continue;
			P.dev->upload(P.dev, r, P.sbuf + 4L*(r.min.y*P.sdx + r.min.x), 4L*P.sdx);
			f.damage[n++] = r;
		}
		P.spending = 0;
		P.snd = 0;
	}
	f.capture = h9_tnow();
	unlock(&P.lk);
	f.ndamage = n;
	if(n > 0 && show(&f, 0) < 0)
		return -1;
	markshown(mark);
	return 0;
}

/*
 * One frame: the resize, the damaged rows into the texture, the present,
 * and the sinks. Returns 0, or -1 if the device failed.
 */
static int
frame(void)
{
	H9frame f;
	Rectangle d[H9maxdamage], sr;
	int i, n, all, resized, dx, dy;
	uvlong mark;
	char err[128];

	memset(&f, 0, sizeof f);
	if(claim() < 0)
		return -1;
	if(P.held)
		return heldframe();
	qlock(&drawlock);
	lock(&P.lk);
	resized = P.resized;
	dx = P.dx;
	dy = P.dy;
	all = P.all;
	n = P.ndamage;
	memmove(d, P.damage, n*sizeof d[0]);
	P.resized = 0;
	P.all = 0;
	P.ndamage = 0;
	mark = P.flushes;
	unlock(&P.lk);

	/* A backend that resized gscreen without telling screensize */
	if(gscreen != nil && (Dx(gscreen->r) != dx || Dy(gscreen->r) != dy)){
		dx = Dx(gscreen->r);
		dy = Dy(gscreen->r);
		resized = 1;
		all = 1;
	}
	if(resized && (dx != P.texdx || dy != P.texdy)){
		if(P.dev->resize(P.dev, dx, dy, err, sizeof err) < 0){
			qunlock(&drawlock);
			fail("resize", err);
			return -1;
		}
		P.texdx = dx;
		P.texdy = dy;
	}
	if(gscreen == nil){
		qunlock(&drawlock);
		goto done;
	}
	sr = gscreen->r;
	if(all){
		d[0] = sr;
		n = 1;
	}
	f.ndamage = 0;
	for(i = 0; i < n; i++){
		Rectangle r = d[i];

		if(!rectclip(&r, sr))
			continue;
		/* gscreen may be bigger than the texture until a resize lands */
		r = rectsubpt(r, sr.min);
		if(!rectclip(&r, Rect(0, 0, P.texdx, P.texdy)))
			continue;
		P.dev->upload(P.dev, r, byteaddr(gscreen, addpt(r.min, sr.min)),
			gscreen->width*sizeof(ulong));
		f.damage[f.ndamage++] = r;
	}
	f.capture = h9_tnow();
	qunlock(&drawlock);
	if(f.ndamage == 0)
		goto done;
	if(show(&f, all) < 0)
		return -1;
done:
	markshown(mark);
	return 0;
}

static void
readback(void)
{
	char err[128];
	int ret;

	lock(&P.lk);
	if(!P.rbreq || P.shown < P.rbmark){
		unlock(&P.lk);
		return;
	}
	unlock(&P.lk);
	ret = P.dev->readback(P.dev, P.rbbuf, P.rbn, err, sizeof err);
	if(ret < 0)
		iprint("h9: presenter: readback: %s\n", err);
	lock(&P.lk);
	P.rbret = ret;
	P.rbreq = 0;
	P.rbdone = 1;
	unlock(&P.lk);
}

static void
presentproc(void *a)
{
	uvlong now, ms;
	int rb;

	USED(a);
	for(;;){
		sleep(&P.work, haswork, nil);
		lock(&P.lk);
		rb = P.rbreq;
		unlock(&P.lk);
		/* Pace frames so several flushes are one upload, unless a
		 * reader is waiting. On a window, the surface's present
		 * paces too. */
		now = h9_tnow();
		if(!rb && P.last != 0 && now - P.last < Framems*1000000ULL){
			ms = (Framems*1000000ULL - (now - P.last)) / 1000000ULL;
			if(ms > 0)
				tsleep(&P.pace, return0, nil, ms);
		}
		if(frame() < 0)
			break;
		readback();
	}
	/* The device failed: the screen stays as it was, and readers fail. */
	lock(&P.lk);
	P.active = 0;
	if(P.rbreq){
		P.rbret = -1;
		P.rbreq = 0;
		P.rbdone = 1;
	}
	unlock(&P.lk);
	pexit("", 0);
}

int
h9_present_readback(uchar *buf, long n)
{
	int i, ret;

	lock(&P.lk);
	if(!P.active || P.rbreq){
		unlock(&P.lk);
		return -1;
	}
	P.rbbuf = buf;
	P.rbn = n;
	P.rbmark = P.flushes;
	P.rbdone = 0;
	P.rbreq = 1;
	unlock(&P.lk);
	wakeup(&P.work);
	for(i = 0; i < Readbackms; i++){
		lock(&P.lk);
		if(P.rbdone){
			ret = P.rbret;
			P.rbdone = 0;
			unlock(&P.lk);
			return ret;
		}
		unlock(&P.lk);
		osmsleep(1);
	}
	/* The kproc is stuck; leave the request for it, failed. */
	return -1;
}

static H9pdev*
choose(char *err, int nerr)
{
	char *s;

	s = getenv("H9_PRESENT");
	if(s != nil && strcmp(s, "off") == 0){
		snprint(err, nerr, "H9_PRESENT=off");
		return nil;
	}
	if(s != nil && strcmp(s, "ref") == 0)
		return &h9_pref;
	if(h9_pdawn == nil){
		snprint(err, nerr, "built without -Dgpu=dawn");
		return nil;
	}
	return h9_pdawn;
}

int
h9_present_start(int dx, int dy, void *window, char *err, int nerr)
{
	H9pdev *d;

	if(P.active)
		return 0;
	if((d = choose(err, nerr)) == nil){
		setwhy(err);
		return -1;
	}
	if(d->open(d, dx, dy, window, err, nerr) < 0){
		setwhy(err);
		return -1;
	}
	P.dev = d;
	P.window = window;
	P.texdx = P.dx = dx;
	P.texdy = P.dy = dy;
	P.all = 1;
	P.active = 1;
	kproc("present", presentproc, nil);
	wakeup(&P.work);
	return 0;
}

/*
 * Scanout's hooks (design/gpu-screen.md), for #G's scanout file: a
 * connection claims the screen, and the presenter gives up the window's
 * surface so the connection's device can configure its own on the same
 * native window (h9_present_native). On the headless screen, which has
 * no surface, the connection hands its frames in with h9_present_frame.
 * Releasing gives the screen back, and devdraw's whole screen is shown
 * again. Claim and release are called from a Proc, and wait for the
 * presenter's kproc.
 */

static int
waitclaim(void)
{
	int i;

	for(i = 0; i < Readbackms; i++){
		lock(&P.lk);
		if(P.claimdone){
			P.claimdone = 0;
			unlock(&P.lk);
			return 0;
		}
		unlock(&P.lk);
		osmsleep(1);
	}
	return -1;
}

int
h9_present_claim(void *owner, void (*resized)(void*, int w, int h, int scale), char *err, int nerr)
{
	lock(&P.lk);
	if(!P.active){
		unlock(&P.lk);
		snprint(err, nerr, "no screen");
		return -1;
	}
	if(P.owner != nil){
		unlock(&P.lk);
		snprint(err, nerr, "screen in use");
		return -1;
	}
	P.owner = owner;
	P.resizedcb = resized;
	P.claimdone = 0;
	P.claimreq = 1;
	unlock(&P.lk);
	wakeup(&P.work);
	if(waitclaim() < 0){
		snprint(err, nerr, "the presenter didn't answer");
		return -1;
	}
	return 0;
}

void
h9_present_release(void *owner)
{
	lock(&P.lk);
	if(P.owner != owner || !P.active){
		if(P.owner == owner)
			P.owner = nil;
		unlock(&P.lk);
		return;
	}
	P.claimdone = 0;
	P.claimreq = -1;
	unlock(&P.lk);
	wakeup(&P.work);
	waitclaim();
	lock(&P.lk);
	P.owner = nil;
	P.resizedcb = nil;
	unlock(&P.lk);
}

void*
h9_present_native(void)
{
	return P.window;
}

void
h9_present_frame(void *owner, uchar *bgra, int w, int h, long stride, Rectangle *rects, int nrects)
{
	Rectangle all[1], r;
	int i, y;

	lock(&P.lk);
	if(P.owner != owner || P.window != nil){
		unlock(&P.lk);
		return;
	}
	if(P.sbuf == nil || P.sdx != w || P.sdy != h){
		free(P.sbuf);
		P.sbuf = mallocz(4L*w*h, 1);
		P.sdx = w;
		P.sdy = h;
		P.snd = 0;
		if(P.sbuf == nil){
			unlock(&P.lk);
			return;
		}
	}
	if(nrects == 0){
		all[0] = Rect(0, 0, w, h);
		rects = all;
		nrects = 1;
	}
	for(i = 0; i < nrects; i++){
		r = rects[i];
		if(!rectclip(&r, Rect(0, 0, w, h)))
			continue;
		for(y = r.min.y; y < r.max.y; y++)
			memmove(P.sbuf + 4L*(y*w + r.min.x), bgra + stride*y + 4L*r.min.x, 4L*Dx(r));
		if(P.snd < H9maxdamage)
			P.sdamage[P.snd++] = r;
		else{
			P.sdamage[0] = Rect(0, 0, w, h);
			P.snd = 1;
		}
	}
	P.spending = 1;
	P.flushes++;
	unlock(&P.lk);
	wakeup(&P.work);
}
