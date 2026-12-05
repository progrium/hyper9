/*
 * The presenter's reference device (design/gpu-screen.md, present.h):
 * the screen texture and the headless screen's offscreen texture are
 * buffers in host memory, and present copies one to the other as Dawn's
 * blit pass does. It makes the device calls a GPU would get, so the
 * presenter's damage tracking, frames, sinks, and readback are tested in
 * builds without Dawn (H9_PRESENT=ref). It has no window surface.
 */

#include "u.h"
#include "lib.h"
#include "dat.h"
#include "fns.h"
#include "error.h"

#include <draw.h>
#include <memdraw.h>
#include "screen.h"
#include "present.h"

typedef struct Rdev Rdev;
struct Rdev {
	int	dx, dy;
	uchar	*tex;	/* the screen texture */
	uchar	*out;	/* what was presented */
	uvlong	uploaded;	/* bytes uploaded, for tests */
};

static Rdev ref;

static int
refalloc(Rdev *r, int dx, int dy, char *err, int nerr)
{
	uchar *t, *o;

	t = mallocz(4L*dx*dy, 1);
	o = mallocz(4L*dx*dy, 1);
	if(t == nil || o == nil){
		free(t);
		free(o);
		snprint(err, nerr, "no memory for a %dx%d texture", dx, dy);
		return -1;
	}
	free(r->tex);
	free(r->out);
	r->tex = t;
	r->out = o;
	r->dx = dx;
	r->dy = dy;
	return 0;
}

static int
refopen(H9pdev *d, int dx, int dy, void *window, char *err, int nerr)
{
	if(window != nil){
		snprint(err, nerr, "the reference device has no window surface");
		return -1;
	}
	return refalloc(d->aux, dx, dy, err, nerr);
}

static int
refresize(H9pdev *d, int dx, int dy, char *err, int nerr)
{
	return refalloc(d->aux, dx, dy, err, nerr);
}

static void
refupload(H9pdev *d, Rectangle r, uchar *src, long stride)
{
	Rdev *t;
	int y;
	long n;

	t = d->aux;
	n = 4L*Dx(r);
	for(y = r.min.y; y < r.max.y; y++){
		memmove(t->tex + 4L*(y*t->dx + r.min.x), src, n);
		src += stride;
	}
	t->uploaded += n*Dy(r);
}

static int
refpresent(H9pdev *d, H9frame *f, char *err, int nerr)
{
	Rdev *t;

	USED(err);
	USED(nerr);
	t = d->aux;
	memmove(t->out, t->tex, 4L*t->dx*t->dy);
	f->tex = t->out;
	return 0;
}

static int
refhold(H9pdev *d, int held, char *err, int nerr)
{
	USED(d);
	USED(held);
	USED(err);
	USED(nerr);
	return 0;
}

static int
refreadback(H9pdev *d, uchar *buf, long n, char *err, int nerr)
{
	Rdev *t;

	t = d->aux;
	if(n < 4L*t->dx*t->dy){
		snprint(err, nerr, "buffer too small");
		return -1;
	}
	memmove(buf, t->out, 4L*t->dx*t->dy);
	return 0;
}

static void
refclose(H9pdev *d)
{
	Rdev *t;

	t = d->aux;
	free(t->tex);
	free(t->out);
	t->tex = t->out = nil;
}

/* For tests: bytes uploaded so far. */
uvlong
h9_present_ref_uploaded(void)
{
	return ref.uploaded;
}

H9pdev h9_pref = {
	.name = "ref",
	.open = refopen,
	.resize = refresize,
	.upload = refupload,
	.present = refpresent,
	.hold = refhold,
	.readback = refreadback,
	.close = refclose,
	.aux = &ref,
};
