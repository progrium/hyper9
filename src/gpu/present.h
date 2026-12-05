/*
 * The presenter (design/gpu-screen.md): the screen's pixels reach the
 * window, or the headless screen, through a GPU texture. devdraw keeps
 * drawing into gscreen with memdraw on the CPU; each flush adds its
 * rectangle to the pending damage, and the presenter's kproc, once per
 * frame, uploads only the damaged rows into the screen texture and
 * presents it.
 *
 * Whatever is shown is a frame (H9frame): a texture, the damage since
 * the previous frame, the time its pixels were captured, and a sequence
 * number. Each frame goes to the presenter's sinks in order. The device's
 * own surface (the window, or the headless screen's offscreen texture) is
 * the first; a later telecons proposal adds the host encoder as another,
 * without changing anything a guest sees.
 *
 * The GPU work is behind H9pdev, a device: Dawn's screen device
 * (present-dawn.cc, -Dgpu=dawn), or the reference device
 * (present-ref.c), which keeps its "texture" in host memory and makes the
 * same calls in the same order, so the presenter's damage, frames, and
 * readback are tested in builds without Dawn. H9_PRESENT in the
 * environment picks one: "off" (the backend's own flush), "ref", or
 * "dawn"; unset is Dawn where it's built and has an adapter, else off.
 *
 * Threads. Every device call is made on the presenter's kproc, one at a
 * time, so a device needs no locking and Dawn's device is used from one
 * thread. h9_present_flush is called by devdraw with drawlock held; the
 * kproc takes drawlock only to copy the damaged rows into the texture.
 */

typedef struct H9frame H9frame;
typedef struct H9pdev H9pdev;
typedef struct H9sink H9sink;

enum {
	H9maxdamage = 16,	/* more rectangles than this become their union */
};

struct H9frame {
	void	*tex;		/* the device's texture (a WGPUTexture on Dawn) */
	int	dx, dy;		/* its size in pixels */
	Rectangle	damage[H9maxdamage];	/* what changed since the last frame, in texture coordinates */
	int	ndamage;	/* 0 is none: the whole texture is new */
	uvlong	capture;	/* host monotonic ns when the pixels were taken from gscreen */
	uvlong	seq;		/* 1, 2, ... per presenter, with no gaps */
};

/*
 * A frame's consumer. present is called on the presenter's kproc, in
 * sequence order, after the device has shown the frame; the texture is
 * valid only for the call.
 */
struct H9sink {
	char	*name;
	void	(*present)(H9sink*, H9frame*);
	void	*aux;
	H9sink	*next;
};

/*
 * A screen device. Every call is on the presenter's kproc. Returns 0, or
 * <0 with the reason in err.
 */
struct H9pdev {
	char	*name;
	/* Opens the device with a dx by dy screen texture (bgra8unorm,
	 * gscreen's XRGB32 bytes) and, unless window is nil, a surface on the
	 * backend's native window (a CAMetalLayer on macOS). */
	int	(*open)(H9pdev*, int dx, int dy, void *window, char *err, int nerr);
	/* Remakes the screen texture at a new size. */
	int	(*resize)(H9pdev*, int dx, int dy, char *err, int nerr);
	/* Copies r of src (rows of stride bytes, src at r.min) into the
	 * screen texture at r. No GPU wait. */
	void	(*upload)(H9pdev*, Rectangle r, uchar *src, long stride);
	/* Shows the screen texture: on the window's surface, or into the
	 * headless screen's offscreen texture. Fills f->tex. */
	int	(*present)(H9pdev*, H9frame *f, char *err, int nerr);
	/* Gives up (held) or takes back the window's surface, for scanout's
	 * claim; nothing on the headless screen. */
	int	(*hold)(H9pdev*, int held, char *err, int nerr);
	/* The last presented frame's pixels, XRGB32 rows, into buf (n
	 * bytes, at least 4*dx*dy). Waits for the GPU. */
	int	(*readback)(H9pdev*, uchar *buf, long n, char *err, int nerr);
	void	(*close)(H9pdev*);
	void	*aux;
};

extern H9pdev h9_pref;		/* present-ref.c */
extern H9pdev *h9_pdawn;	/* present-dawn.cc, or nil without -Dgpu=dawn */

/*
 * Starts the presenter for a dx by dy screen, on the window's surface
 * (window nil for the headless screen). Returns 0, or <0 if there's no
 * device (H9_PRESENT=off, no Dawn or no adapter): the backend's own flush
 * is used then, with why in err.
 */
int	h9_present_start(int dx, int dy, void *window, char *err, int nerr);
/* The window backend's native window for a surface, or nil. */
void	*h9_present_window(void);
/* Whether the presenter has the screen. */
int	h9_present_active(void);
/* The device's name ("dawn", "ref"), or why there's none. */
char	*h9_present_device(void);
/* devdraw's flush: r changed in gscreen. Called with drawlock held. */
void	h9_present_flush(Rectangle r);
/* The screen was resized (the window backend's screensize). */
void	h9_present_resize(int dx, int dy);
/* Adds a sink after the others. */
void	h9_present_addsink(H9sink*);
/*
 * Waits until every flush so far has been presented, then reads the last
 * frame's pixels back. Any thread, Proc or not: it polls. Returns 0, or
 * -1 if the presenter isn't active or the device failed.
 */
int	h9_present_readback(uchar *buf, long n);
/* The sequence number of the last frame presented. */
uvlong	h9_present_seq(void);

/*
 * Scanout (design/gpu-screen.md), for #G. h9_present_claim gives a
 * connection the screen ("no screen" without one, "screen in use" when
 * another has it): the presenter gives up the window's surface, and
 * resized is called, on the presenter's kproc, with the screen's size in
 * pixels and its scale, before claim returns and on each resize.
 * h9_present_native is the window's native handle (a CAMetalLayer on
 * macOS) for the connection's own surface, or nil for the headless
 * screen, where the connection hands its frames in with h9_present_frame
 * instead: w by h BGRA pixels, rows stride bytes apart, with the
 * damaged rectangles (none is all of it), copied before it returns.
 * h9_present_release gives the screen back to devdraw.
 */
int	h9_present_claim(void *owner, void (*resized)(void *owner, int w, int h, int scale), char *err, int nerr);
void	h9_present_release(void *owner);
void	*h9_present_native(void);
void	h9_present_frame(void *owner, uchar *bgra, int w, int h, long stride, Rectangle *rects, int nrects);
