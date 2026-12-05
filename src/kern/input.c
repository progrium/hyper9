/*
 * The window's input queue (design/gpu-screen.md); input.h describes it.
 *
 * Posting appends to a ring under a spin lock. Whoever finds the queue
 * idle drains it, delivering each event with the lock released, so
 * events from several threads are delivered one at a time, in the order
 * they were posted, and a post never waits for another thread's delivery
 * to finish, only for the lock.
 */

#include "u.h"
#include "lib.h"
#include "dat.h"
#include "fns.h"
#include "error.h"

#include <draw.h>
#include <memdraw.h>
#include "screen.h"
#include "input.h"

extern void h9_kbdkey(Rune, int);	/* src/kern/dev/gfx.zig */

int	(*h9_input_hostbuttons)(int);

enum {
	Nq = 256,	/* a full queue drops the oldest event */
};

static struct {
	Lock	lk;
	H9input	q[Nq];
	uint	rd, wr;
	int	draining;
	ulong	dropped;
} in;

static void
deliver(H9input *e)
{
	switch(e->kind){
	case Ikey:
		h9_kbdkey(e->r, e->down);
		break;
	case Imouse:
		absmousetrack(e->x, e->y, e->buttons, e->msec);
		break;
	case Imouserel:
		mousetrack(e->x, e->y, e->buttons, e->msec);
		break;
	}
}

void
h9_input_post(H9input *e)
{
	H9input ev;

	if(e->msec == 0 && e->kind != Ikey)
		e->msec = ticks();
	lock(&in.lk);
	if(in.wr - in.rd == Nq){
		in.rd++;
		in.dropped++;
	}
	in.q[in.wr++ % Nq] = *e;
	if(in.draining){
		unlock(&in.lk);
		return;
	}
	in.draining = 1;
	while(in.rd != in.wr){
		ev = in.q[in.rd++ % Nq];
		unlock(&in.lk);
		deliver(&ev);
		lock(&in.lk);
	}
	in.draining = 0;
	unlock(&in.lk);
}

/*
 * A scroll step from a backend is a press of 8 or 16 that the backend
 * never releases (Cocoa's and Win32's wheels), so a second step the same
 * way left the buttons unchanged and readers that count presses saw one
 * step. Each step is released right after it.
 */
static void
scrolled(H9input *e)
{
	if((e->buttons & (8|16)) == 0)
		return;
	e->buttons &= ~(8|16);
	if(e->kind == Imouserel)
		e->x = e->y = 0;
	h9_input_post(e);
}

void
h9_input_key(Rune r, int down)
{
	H9input e;

	memset(&e, 0, sizeof e);
	e.kind = Ikey;
	e.r = r;
	e.down = down;
	h9_input_post(&e);
}

void
h9_input_absmouse(int x, int y, int b, ulong msec)
{
	H9input e;

	memset(&e, 0, sizeof e);
	e.kind = Imouse;
	e.x = x;
	e.y = y;
	e.buttons = b;
	e.msec = msec;
	h9_input_post(&e);
	scrolled(&e);
}

void
h9_input_mouse(int dx, int dy, int b, ulong msec)
{
	H9input e;

	memset(&e, 0, sizeof e);
	e.kind = Imouserel;
	e.x = dx;
	e.y = dy;
	e.buttons = b;
	e.msec = msec;
	h9_input_post(&e);
	scrolled(&e);
}

/* A window backend's pointer at x, y (gfx-gui.h's absmousetrack). */
void
h9_gui_absmouse(int x, int y, int b, ulong msec)
{
	if(h9_input_hostbuttons != nil)
		b = h9_input_hostbuttons(b);
	h9_input_absmouse(x, y, b, msec);
}
