/*
 * The window's input queue (design/gpu-screen.md): every key and pointer
 * event from the window backends, the headless screen's hooks, and
 * /dev/mousein goes through h9_input_post, in order, to #b (h9_kbdkey)
 * and #m (absmousetrack). The files' formats don't change. A later
 * telecons proposal posts remote input here too.
 *
 * Scroll steps are buttons 8 (up) and 16 (down), as Plan 9's mouse
 * format carries them; h9_input_absmouse and h9_input_mouse release each
 * step right after it.
 */

typedef struct H9input H9input;

enum {
	Ikey,		/* r pressed (down) or released */
	Imouse,		/* the pointer at x, y with buttons */
	Imouserel,	/* the pointer moved by x, y with buttons */
};

struct H9input {
	int	kind;
	Rune	r;
	int	down;
	int	scancode;	/* the host's key code, or 0 */
	int	x, y;
	int	buttons;	/* 1 left, 2 middle, 4 right, 8 and 16 scroll */
	ulong	msec;	/* the event's time in ticks(); 0 is when posted */
};

/* Any thread, Proc or not; never sleeps. Events are delivered in the
 * order they were posted. */
void	h9_input_post(H9input*);

/* The backends' entry points, which gfx-gui.h renames theirs to. */
void	h9_input_key(Rune, int);
void	h9_input_absmouse(int, int, int, ulong);
void	h9_input_mouse(int, int, int, ulong);

/* A window backend's absmousetrack (gfx-gui.h): h9_input_absmouse with
 * the buttons h9_input_hostbuttons returns, when it's set, for the
 * buttons the backend reported. src/host/gfx-cocoa.m sets it, as Cocoa's
 * drawterm reads the buttons held now rather than the event's. */
void	h9_gui_absmouse(int, int, int, ulong);
extern int	(*h9_input_hostbuttons)(int);
