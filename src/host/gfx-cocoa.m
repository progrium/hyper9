/*
 * macOS --gfx (design/epoch-0/gfx.md): closing the window or choosing Quit
 * ends AppKit, which calls exit itself. h9 observes the app's termination
 * instead, and src/gfx.zig's handler takes it through the machine's
 * hangup path and exits with the run's status, as the Windows console's
 * close handler does.
 *
 * drawterm's view reads the mouse buttons held when it handles an event
 * ([NSEvent pressedMouseButtons]), not the event's own, so a click whose
 * button is up again by then (a trackpad's tap, or Screen Sharing's
 * click) came through as a move and was lost. A local event monitor,
 * which AppKit calls ahead of the view, keeps the buttons from the events
 * themselves, and the window's pointer events take those
 * (h9_input_hostbuttons, src/kern/input.c).
 */
#import <Cocoa/Cocoa.h>

/* Set by src/gfx.zig; doesn't return. */
void (*h9_gfx_onterminate)(void);

extern int (*h9_input_hostbuttons)(int);	/* src/kern/input.c */

static int evbuttons;	/* Plan 9's: 1 left, 2 middle, 4 right */

static int
eventbit(NSEvent *e)
{
	switch([e buttonNumber]){
	case 0: return 1;
	case 1: return 4;
	case 2: return 2;
	}
	return 0;
}

/* The buttons to post for drawterm's b: the events' own, with drawterm's
 * mapping of option and command with the left button to 2 and 4, and b's
 * scroll steps. */
static int
hostbuttons(int b)
{
	int u;
	NSEventModifierFlags m;

	u = evbuttons;
	if(u == 1){
		m = [NSEvent modifierFlags];
		if(m & NSEventModifierFlagOption)
			u = 2;
		else if(m & NSEventModifierFlagCommand)
			u = 4;
	}
	return u | (b & (8|16));
}

/* Called on the main thread before AppKit runs (guimain). */
void
h9_gfx_cocoa_observe(void)
{
	NSEventMask mask;

	[NSApplication sharedApplication];
	mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp
		| NSEventMaskRightMouseDown | NSEventMaskRightMouseUp
		| NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp
		| NSEventMaskMouseMoved;
	[NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent*(NSEvent *e){
		switch([e type]){
		case NSEventTypeLeftMouseDown:
		case NSEventTypeRightMouseDown:
		case NSEventTypeOtherMouseDown:
			evbuttons |= eventbit(e);
			break;
		case NSEventTypeMouseMoved:
			/* No button is down; this also drops a release that a
			 * tracking loop (a drag of the title bar) kept from us. */
			evbuttons = 0;
			break;
		default:
			evbuttons &= ~eventbit(e);
		}
		return e;
	}];
	h9_input_hostbuttons = hostbuttons;
	[[NSNotificationCenter defaultCenter]
		addObserverForName:NSApplicationWillTerminateNotification
		object:nil
		queue:nil
		usingBlock:^(NSNotification *n){
			(void)n;
			if(h9_gfx_onterminate != NULL)
				h9_gfx_onterminate();
		}];
}
