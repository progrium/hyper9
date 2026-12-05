/*
 * The presenter's surface on the Cocoa window (design/gpu-screen.md),
 * with -Dgpu=dawn on macOS. drawterm's backend (gui-cocoa/screen.m) is
 * compiled unmodified and keeps its window, input, cursor, and
 * clipboard; its view is found through AppKit's window list, and a
 * CAMetalLayer of h9's own is added over the view's layer, the top
 * sublayer, sized with it. Dawn presents into that layer, and
 * drawterm's own layer, which its flush no longer updates, is hidden
 * under it.
 */
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#include <webgpu/webgpu.h>

extern int scalef;	/* src/kern/gfx.c: --gfx-scale */

static CAMetalLayer *layer;
static WGPUSurfaceSourceMetalLayer source;

static void
addlayer(void)
{
	NSWindow *w;
	NSView *v;
	CGFloat scale;

	for(w in [NSApp windows]){
		v = [w contentView];
		if(v.layer != nil && [v.layer isKindOfClass:[CAMetalLayer class]])
			break;
		v = nil;
	}
	if(v == nil)
		return;
	layer = [CAMetalLayer layer];
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.opaque = YES;
	layer.frame = v.layer.bounds;
	layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
	scale = v.window.backingScaleFactor * (scalef ? scalef : 1);
	layer.contentsScale = scale;
	[v.layer addSublayer:layer];
}

/* The window's CAMetalLayer for the presenter, or NULL if there's no
 * drawterm view to put it on. Called from screeninit, on a kproc. */
void*
h9_present_window(void)
{
	if(layer == nil){
		if([NSThread isMainThread])
			addlayer();
		else
			dispatch_sync(dispatch_get_main_queue(), ^{ addlayer(); });
	}
	return (__bridge void*)layer;
}

/* The surface source chain for the presenter's Dawn device. */
void*
h9_present_surface_source(void *window)
{
	memset(&source, 0, sizeof source);
	source.chain.sType = WGPUSType_SurfaceSourceMetalLayer;
	source.layer = window;
	return &source;
}

/* The window's backing scale, for scanout's size event. */
int
h9_present_scale(void)
{
	return layer != nil ? (int)layer.contentsScale : 1;
}
