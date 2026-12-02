/* Metal driver for the GNU Emacs GPU display backend (macOS).
   Copyright (C) 2026 Free Software Foundation, Inc.

This file is part of GNU Emacs.

GNU Emacs is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at
your option) any later version.

GNU Emacs is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.
*/

#ifndef EMACS_MTLTERM_H
#define EMACS_MTLTERM_H

#ifdef HAVE_MTL

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

#include "dispextern.h"
#include "frame.h"
#include "font.h"
#include "sysselect.h"

#include "gfxdrv.h"

/* -----------------------------------------------------------------------
   Glyph atlas cache entry: the driver-side name for the neutral
   struct gfx_glyph (gfxdrv.h) the policy layer sees.
   ----------------------------------------------------------------------- */

typedef struct gfx_glyph MtlGlyphCacheEntry;

#define MTL_ATLAS_WIDTH  2048
#define MTL_ATLAS_HEIGHT 2048

/* -----------------------------------------------------------------------
   Phase 4: Animation types
   ----------------------------------------------------------------------- */

typedef NS_ENUM(NSUInteger, MtlCursorMode) {
  MTL_CURSOR_BLOCK    = 0,  /* Static filled rectangle */
  MTL_CURSOR_SPRING   = 1,  /* Critically-damped spring position */
  MTL_CURSOR_TORPEDO  = 2,  /* Trail of last N positions */
  MTL_CURSOR_SONICBOOM= 3,  /* Expanding ring on jump */
  MTL_CURSOR_RIPPLE   = 4,  /* 3 concentric expanding rings */
  MTL_CURSOR_PIXIEDUST= 5,  /* Radial particle burst */
  MTL_CURSOR_HOLLOW   = 6,  /* Hollow box (outline only) */
  MTL_CURSOR_BEAM     = 7,  /* Thin vertical bar */
  MTL_CURSOR_SMEAR    = 8,  /* Cursor smears from its old cell to the new */
};

typedef NS_ENUM(NSUInteger, MtlScrollEasing) {
  MTL_EASE_NONE        = 0,
  MTL_EASE_LINEAR      = 1,
  MTL_EASE_OUT_QUAD    = 2,  /* default */
  MTL_EASE_OUT_CUBIC   = 3,
  MTL_EASE_SPRING      = 4,
  MTL_EASE_IN_OUT_CUBIC= 5,
};

/* One trail particle (cursor trail / pixiedust) */
typedef struct mtl_particle {
  float x, y;          /* current position */
  float vx, vy;        /* velocity */
  float age;           /* 0.0 = just spawned, 1.0 = dead */
  float size;          /* diameter in pixels */
  unsigned long color; /* packed RRGGBB */
} MtlParticle;

#define MTL_MAX_PARTICLES 80
#define MTL_TRAIL_LEN     40

/* Spring state for one axis */
typedef struct mtl_spring {
  float pos;   /* current */
  float vel;   /* current velocity */
} MtlSpring1D;

/* -----------------------------------------------------------------------
   MtlAnimator: the state of a frame's cursor and scroll animations.
   Guarded by the compositor lock; the compositor thread advances and
   draws them.
   ----------------------------------------------------------------------- */

@class MtlFrameData;

@interface MtlAnimator : NSObject
{
@public
  /* Trail history (torpedo mode) — C arrays cannot be @property */
  float trailX[MTL_TRAIL_LEN];
  float trailY[MTL_TRAIL_LEN];
  /* Seconds since each trail sample was emitted; drives the smooth fade. */
  float trailAge[MTL_TRAIL_LEN];
  /* Particles (pixiedust, sonicboom, ripple) */
  MtlParticle particles[MTL_MAX_PARTICLES];
  /* Smear mode: the four animated corners (TL, TR, BR, BL) and the time
     constant each one approaches its target corner with.  */
  float smearX[4], smearY[4], smearTau[4];
}

@property (nonatomic, assign) MtlCursorMode   cursorMode;
@property (nonatomic, assign) MtlScrollEasing scrollEasing;

/* Whether the next cursor placement starts no burst, trail or smear.  */
@property (nonatomic, assign) BOOL suppressEffects;

/* Cursor state */
@property (nonatomic, assign) float curTargetX, curTargetY;  /* Emacs target */
@property (nonatomic, assign) float curTargetW, curTargetH;
@property (nonatomic, assign) unsigned long cursorColor;     /* real frame cursor color */
@property (nonatomic, assign) MtlSpring1D springX, springY;  /* animated pos */
/* Blink-off phase: hide the cursor body (trails/particles keep animating). */
@property (nonatomic, assign) BOOL cursorHidden;

/* Smear mode: corners not yet settled on the cursor cell.  */
@property (nonatomic, assign) BOOL smearActive;

/* Trail history (torpedo mode) */
@property (nonatomic, assign) NSUInteger trailHead;
@property (nonatomic, assign) NSUInteger trailCount;

/* Particles (pixiedust, sonicboom, ripple) */
@property (nonatomic, assign) NSUInteger nParticles;

/* Scroll animation */
@property (nonatomic, assign) float scrollOffset;   /* current pixel offset */
@property (nonatomic, assign) float scrollTarget;   /* target offset (0 when done) */
@property (nonatomic, assign) float scrollVel;      /* for spring mode */
@property (nonatomic, assign) CFTimeInterval scrollStartTime;
@property (nonatomic, assign) float scrollDuration; /* seconds */

/* Move the cursor to a new cell and start the effects that go with it.  */
- (void)setCursorX:(int)x y:(int)y width:(int)w height:(int)h;

/* Called by mtl_scroll_run to start scroll animation */
- (void)beginScrollBy:(float)pixels;

/* Advance the effects by DT seconds.  Return whether any is still
   running.  */
- (BOOL)stepBy:(float)dt;

/* Retarget the smear-mode corners on a new cursor cell.  */
- (void)smearToX:(float)x y:(float)y width:(float)w height:(float)h;

/* Spawn particles at cursor for pixiedust/sonicboom/ripple modes */
- (void)spawnParticlesAtX:(float)x y:(float)y;

@end

/* -----------------------------------------------------------------------
   MtlVideoPlayer — inline video playback.
   AVPlayer decodes; AVPlayerItemVideoOutput hands BGRA pixel buffers that
   CVMetalTextureCache wraps as Metal textures with zero copies; the
   compositor draws the current frame as a textured quad over the static
   texture each present, and keeps presenting while playback is active.
   ----------------------------------------------------------------------- */

@interface MtlVideoPlayer : NSObject
@property (nonatomic, strong) AVPlayer                 *player;
@property (nonatomic, strong) AVPlayerItemVideoOutput  *output;
@property (nonatomic, assign) CVMetalTextureCacheRef    textureCache;
/* Keep the CoreVideo wrapper alive while its MTLTexture is in use. */
@property (nonatomic, assign) CVMetalTextureRef         currentCVTexture;
@property (nonatomic, strong) id<MTLTexture>            currentTexture;
@property (nonatomic, assign) NSRect                    rect;  /* logical px */
/* Window-interior clip (logical px); NSZeroRect = no clipping.  Keeps a
   half-scrolled video from bleeding over the mode line. */
@property (nonatomic, assign) NSRect                    clipRect;
@property (nonatomic, assign) BOOL                      loop;
/* Whether playback is running, so that new frames are to be expected.
   The main thread sets it, the compositor thread reads it.  */
@property (atomic, assign) BOOL                         playing;
/* NSNotificationCenter token of the end-of-item observer (retained; this
   file is compiled without ARC, so raw ivar assignments would not
   retain).  Its block retains the player until -shutdown removes it.  */
@property (nonatomic, strong) id                        endObserver;

- (instancetype)initWithURL:(NSURL *)url rect:(NSRect)rect loop:(BOOL)loop;
/* Latest decoded frame as a Metal texture (nil before the first frame). */
- (id<MTLTexture>)textureForNow;
/* Whether a frame newer than the one textureForNow returned is ready.  */
- (BOOL)hasNewFrame;
- (BOOL)isPlaying;
- (void)shutdown;
@end

/* -----------------------------------------------------------------------
   MtlFrameData — per-frame Metal rendering state.
   Stored as ObjC associated object on EmacsView.
   ----------------------------------------------------------------------- */

@interface MtlFrameData : NSObject
/* Metal resources */
@property (nonatomic, strong) CAMetalLayer               *metalLayer;
@property (nonatomic, strong) id<MTLBuffer>               uniformBuffer;
@property (nonatomic, strong) id<MTLCommandBuffer>        cmdBuf;
@property (nonatomic, strong) id<MTLRenderCommandEncoder> encoder;
@property (nonatomic, strong) id<CAMetalDrawable>         drawable;
@property (nonatomic, assign) struct frame               *emacsFrame;

/* Intermediate texture: Emacs renders here, the compositor thread blits
   it to the screen.  */
@property (nonatomic, strong) id<MTLTexture>              staticTexture;
/* Scratch texture for scroll_run: a region can't be blitted onto itself when
   source and destination overlap, so we bounce through this. */
@property (nonatomic, strong) id<MTLTexture>              scratchTexture;
@property (nonatomic, strong) id<MTLRenderPipelineState>  blitPipeline;

/* Cursor animations, guarded by the compositor lock.  */
@property (nonatomic, strong) MtlAnimator                *animator;

/* F1: immediate draws (mouse-face highlight, etc.) commit to the static texture
   but defer presenting; this flag tells the policy's flush a present is pending
   so the whole clear+redraw sequence is shown in one go (no flicker).
   (Render-cycle POLICY state -- clear-only deferral, pending gutter clears,
   the expose substitute -- lives in gfxterm.c, not here.) */
@property (nonatomic, assign) BOOL                        needsPresent;

/* Buffer-switch transition: a snapshot of the previous content cross-
   fades over the new one (drawn by the compositor while active).  */
@property (nonatomic, strong) id<MTLTexture>              transitionTexture;
@property (nonatomic, assign) CFTimeInterval              transitionStart;
@property (nonatomic, assign) float                       transitionDuration;

/* Border around the selected window, drawn by the compositor.  The width
   is in logical pixels, 0 means no border.  The rect is empty while the
   frame has no border to show.  */
@property (nonatomic, assign) int                         borderWidth;
@property (nonatomic, assign) unsigned long               borderColor;
@property (nonatomic, assign) NSRect                      borderRect;

/* Dimming of the windows other than the selected one, drawn by the
   compositor: dimRect, the root window's area, is darkened by
   g_mtl_window_dim except for litRect, the selected window's.  Both
   are empty while the frame has nothing to dim.  */
@property (nonatomic, assign) NSRect                      dimRect;
@property (nonatomic, assign) NSRect                      litRect;

/* Translucency (alpha-background), refreshed at the start of each
   render cycle: the opacity, the GFX_BG_* kinds it applies to (bit
   mask) and the blur radius last applied to the window.  */
@property (nonatomic, assign) float                       bgAlpha;
@property (nonatomic, assign) unsigned int                bgKinds;
@property (nonatomic, assign) int                         appliedBlur;

/* Active inline video (one per frame for now), drawn by the compositor
   over the static texture. */
@property (nonatomic, strong) MtlVideoPlayer             *videoPlayer;

/* Main Emacs render cycle (renders to staticTexture) */
- (void)beginFrame;
- (void)endFrame;

/* Have the compositor thread present the frame as it is now: the static
   texture with the overlays on top.  During a render cycle, the present
   waits for the cycle to end.  */
- (void)requestPresent;

/* Drawing helpers */
- (void)fillRect:(NSRect)rect color:(unsigned long)color;
- (void)drawGlyph:(MtlGlyphCacheEntry *)ge
               at:(CGPoint)origin
            color:(unsigned long)fgcolor;
@end

/* -----------------------------------------------------------------------
   MtlView — standalone NSView for test windows.
   ----------------------------------------------------------------------- */

@interface MtlView : NSView
{
@public
  struct frame *emacsframe;
}
@property (nonatomic, strong) CAMetalLayer               *metalLayer;
@property (nonatomic, strong) id<MTLBuffer>               uniformBuffer;
@property (nonatomic, strong) id<MTLCommandBuffer>        frameCommandBuffer;
@property (nonatomic, strong) id<MTLRenderCommandEncoder> frameEncoder;
@property (nonatomic, strong) id<CAMetalDrawable>         frameDrawable;

- (instancetype)initWithFrame:(NSRect)frame emacsFrame:(struct frame *)f;
- (void)setupMetal;
- (void)beginFrame;
- (void)endFrameAndPresent;
- (void)fillRect:(NSRect)rect withColor:(unsigned long)color;
- (void)drawText:(NSString *)text at:(NSPoint)pt
          ctfont:(CTFontRef)font color:(unsigned long)color;
@end

/* -----------------------------------------------------------------------
   MtlWindow
   ----------------------------------------------------------------------- */

@interface MtlWindow : NSWindow
{ @public struct frame *emacsframe; }
@end

/* -----------------------------------------------------------------------
   Per-display info
   ----------------------------------------------------------------------- */

struct mtl_display_info
{
  struct mtl_display_info *next;
  struct terminal          *terminal;
  Mouse_HLInfo              mouse_highlight;
  struct frame             *highlight_frame;
};

/* -----------------------------------------------------------------------
   Global cursor/scroll mode (Lisp-configurable)
   ----------------------------------------------------------------------- */

extern MtlCursorMode   g_mtl_cursor_mode;
extern MtlScrollEasing g_mtl_scroll_easing;
extern float           g_mtl_scroll_duration; /* seconds, default 0.15 */
extern NSUInteger      g_mtl_trail_len;        /* default 20 */
extern float           g_mtl_smear_duration;   /* default 0.12 */
extern float           g_mtl_window_dim;       /* default 0 (none) */
extern BOOL            g_mtl_animations_enabled; /* default YES */
extern BOOL            g_mtl_vsync_enabled;       /* default YES (60fps power cap) */
extern BOOL            g_mtl_cursor_suppress_effects; /* set per-command: skip
                                                         bursts/trail while typing */

/* The compositor thread reads the cursor mode, trail length, smear
   duration and animation switch above, and runs the animator of each
   frame.  Change them only between these two calls.  */
extern void mtl_comp_lock (void);
extern void mtl_comp_unlock (void);

/* -----------------------------------------------------------------------
   Global Metal display list
   ----------------------------------------------------------------------- */

extern struct mtl_display_info *mtl_display_list;

/* -----------------------------------------------------------------------
   Public API
   ----------------------------------------------------------------------- */

extern struct mtl_display_info *mtl_term_init (Lisp_Object display_name);
extern void mtl_term_shutdown (struct terminal *terminal);
extern void mtl_free_frame_resources (struct frame *f);
extern void mtl_destroy_window (struct frame *f);
extern void mtl_default_font_parameter (struct frame *f, Lisp_Object parms);

extern MtlFrameData *mtl_setup_frame (struct frame *f);
extern MtlFrameData *mtl_get_frame_data (struct frame *f);

MtlGlyphCacheEntry *mtl_cache_glyph (CTFontRef font, uint32_t codepoint);

/* Pre-rasterize printable ASCII for FRAME's default face (atlas warm-up). */
extern void mtl_warm_glyph_cache (struct frame *f);

/* Inline video (one player per frame). */
extern bool mtl_video_open (struct frame *f, const char *path,
                            int x, int y, int w, int h, bool loop);
extern bool mtl_video_close (struct frame *f);
extern bool mtl_video_set_paused (struct frame *f, bool paused);
extern bool mtl_video_set_rect (struct frame *f, int x, int y, int w, int h);
extern bool mtl_video_set_clip (struct frame *f, int x, int y, int w, int h);
extern double mtl_video_duration (struct frame *f);
extern double mtl_video_position (struct frame *f);
extern bool mtl_video_seek (struct frame *f, double secs);
extern int mtl_video_playing (struct frame *f);
extern bool mtl_video_size (struct frame *f, double *w, double *h);

/* Buffer-switch crossfade: snapshot current content, fade it out over
   DURATION seconds while the new content shows underneath. */
extern bool mtl_transition_start (struct frame *f, float duration);
extern bool mtl_transition_active_p (struct frame *f);

/* One present in the latency log.  Times are in seconds on the clock of
   CACurrentMediaTime; 0 stands for none.  */
struct mtl_latency_sample
{
  double input;      /* oldest input event the present shows */
  double draw;       /* end of the oldest render cycle it shows */
  double queued;     /* the present was queued */
  double presented;  /* it reached the screen; 0 if not reported */
};

/* Start or stop the latency log; return ON.  */
extern bool mtl_latency_log (bool on);
/* Take T as the time of an input event.  */
extern void mtl_latency_note_input (double t);
/* Store the recorded samples, oldest first, in a malloc'd array at *OUT,
   clear the log and return their number.  */
extern unsigned mtl_latency_take_samples (struct mtl_latency_sample **out);

/* Bring the selected-window border of F and the dimming of its other
   windows up to date.  Present F if one of them changed, or if FORCE
   and F shows one of them, unless a render cycle is open.  */
extern void mtl_update_window_border (struct frame *f, bool force);

extern bool mtl_render_offscreen_png (const char *path, int w, int h,
                                       void (^draw)(id<MTLRenderCommandEncoder>));
extern bool mtl_render_text_png (const char *path);
extern void mtl_patch_terminal_rif (struct frame *f);

/* Device/queue accessors for mtlfns.m (g_device and g_queue are file-static) */
extern id<MTLDevice>       mtl_get_device (void);
extern id<MTLCommandQueue> mtl_get_queue  (void);

/* Diagnostic counters for mtl_draw_glyph_string */
extern int mtl_dgs_call_count;
extern int mtl_dgs_nofd_count;
extern int mtl_dgs_nofont_count;
extern int mtl_dgs_drawn_count;

extern void syms_of_mtlfns (void);

#endif /* HAVE_MTL */
#endif /* EMACS_MTLTERM_H */
