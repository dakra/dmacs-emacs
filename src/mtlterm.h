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

#include "gfxcomp.h"
#include "gfxdrv.h"

/* -----------------------------------------------------------------------
   Glyph atlas cache entry: the driver-side name for the neutral
   struct gfx_glyph (gfxdrv.h) the policy layer sees.
   ----------------------------------------------------------------------- */

typedef struct gfx_glyph MtlGlyphCacheEntry;

#define MTL_ATLAS_WIDTH  2048
#define MTL_ATLAS_HEIGHT 2048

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
/* Playback rate used whenever playback runs; 1.0 is normal speed.  */
@property (nonatomic, assign) float                     speed;
/* Until this CACurrentMediaTime, the compositor looks for a new frame
   at every refresh, so that a seek or step shows while paused.  Guarded
   by the compositor lock.  */
@property (nonatomic, assign) double                    settleUntil;
/* Whether playback is running, so that new frames are to be expected.
   The main thread sets it, the compositor thread reads it.  */
@property (atomic, assign) BOOL                         playing;
/* Maps a point of the video as it is to be shown to the point of its
   pictures that belongs there, both in the unit square.  All zero while
   that is not known.  A thread of AVFoundation sets it.  */
@property (atomic, assign) CGAffineTransform            orientation;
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
@property (nonatomic, assign) struct frame               *emacsFrame;

/* Intermediate texture: Emacs renders here, the compositor thread blits
   it to the screen.  */
@property (nonatomic, strong) id<MTLTexture>              staticTexture;
/* Scratch texture for scroll_run: a region can't be blitted onto itself when
   source and destination overlap, so we bounce through this. */
@property (nonatomic, strong) id<MTLTexture>              scratchTexture;

/* Immediate draws (mouse-face highlight, etc.) commit to the static texture
   but defer presenting; this flag tells the policy's flush a present is pending
   so the whole clear+redraw sequence is shown in one go (no flicker).
   (Render-cycle POLICY state -- clear-only deferral, pending gutter clears,
   the expose substitute -- lives in gfxterm.c, not here.) */
@property (nonatomic, assign) BOOL                        needsPresent;

/* The earlier content that a cross-fade shows, nil without one.  */
@property (nonatomic, strong) id<MTLTexture>              snapshotTexture;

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

/* The state of the overlays, see gfxcomp.h.  */
- (struct gfx_comp *)comp;

/* Drawing helpers */
- (void)fillRect:(NSRect)rect color:(unsigned long)color;
- (void)drawGlyph:(MtlGlyphCacheEntry *)ge
               at:(CGPoint)origin
            color:(unsigned long)fgcolor;
@end

/* -----------------------------------------------------------------------
   Public API
   ----------------------------------------------------------------------- */

extern MtlFrameData *mtl_setup_frame (struct frame *f);
extern MtlFrameData *mtl_get_frame_data (struct frame *f);

/* Pre-rasterize printable ASCII for FRAME's default face (atlas warm-up). */
extern void mtl_warm_glyph_cache (struct frame *f);

/* Inline video (one player per frame). */
extern bool mtl_video_open (struct frame *f, const char *path,
                            int x, int y, int w, int h, bool loop);
extern bool mtl_video_close (struct frame *f);
extern NSString *mtl_video_error (struct frame *f);
extern bool mtl_video_set_paused (struct frame *f, bool paused);
extern bool mtl_video_set_rect (struct frame *f, int x, int y, int w, int h);
extern bool mtl_video_set_clip (struct frame *f, int x, int y, int w, int h);
extern double mtl_video_duration (struct frame *f);
extern double mtl_video_position (struct frame *f);
extern bool mtl_video_seek (struct frame *f, double secs);
extern int mtl_video_playing (struct frame *f);
extern bool mtl_video_size (struct frame *f, double *w, double *h);
extern bool mtl_video_set_speed (struct frame *f, double rate);
extern bool mtl_video_set_volume (struct frame *f, double volume);
extern bool mtl_video_set_muted (struct frame *f, bool muted);
extern bool mtl_video_step (struct frame *f, int count);

extern void mtl_patch_terminal_rif (struct frame *f);
extern bool mtl_enable_frame (struct frame *f);

/* Device/queue accessors for mtlfns.m (g_device and g_queue are file-static) */
extern id<MTLDevice>       mtl_get_device (void);
extern id<MTLCommandQueue> mtl_get_queue  (void);

/* Counters of the glyph atlas and the glyph cache, for gpu-draw-stats.  */
struct mtl_atlas_stats
{
  int glyphs;           /* bitmaps in the atlas */
  int used_height;      /* rows of the atlas in use, of MTL_ATLAS_HEIGHT */
  int color_glyphs;     /* color glyph textures */
  int rasterized;       /* bitmaps put into an atlas since startup */
  int overflows;        /* atlases discarded because they were full */
  int rescales;         /* atlases discarded for a new backing scale,
                           not counting the one before the first glyph */
  int evictions;        /* cache entries overwritten by another glyph */
};
extern struct mtl_atlas_stats mtl_get_atlas_stats (void);

extern void syms_of_mtlfns (void);

#endif /* HAVE_MTL */
#endif /* EMACS_MTLTERM_H */
