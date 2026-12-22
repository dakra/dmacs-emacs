/* Metal driver for the GNU Emacs GPU display backend (macOS).
   Copyright (C) 2026 Free Software Foundation, Inc.

This file is part of GNU Emacs.

GNU Emacs is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

GNU Emacs is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.

ARCHITECTURE
------------
Metal rendering is added on top of standard NS frames:
  1. Normal NS frame created by the NS backend (EmacsView in NSWindow)
  2. `gpu-enable-for-frame' called from Lisp adds a CAMetalLayer sublayer
     on top of EmacsView, stored as an associated object
  3. redisplay_interface hooks draw into a texture instead of CoreGraphics;
     the compositor thread draws that texture into the layer
  4. The NS backend handles events, scrollbars, menus — Metal handles pixels

Glyph atlas: 2048×2048 R8Unorm texture (grayscale coverage).
Shaders embedded as source string, compiled at runtime via newLibraryWithSource:.
Font rasterization: CoreText via macfont_get_nsctfont() (macfont.m).
*/

#include <config.h>

#ifdef HAVE_MTL

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <pthread.h>
#include <sys/mman.h>

#include "lisp.h"
#include "blockinput.h"
#include "frame.h"
#include "window.h"
#include "termchar.h"
#include "dispextern.h"
#include "buffer.h"
#include "character.h"
#include "charset.h"
#include "composite.h"
#include "fontset.h"
#include "font.h"
#include "systime.h"
#include "atimer.h"
#include "termhooks.h"
#include "coding.h"
#include "keyboard.h"
#include "menu.h"
#include "macfont.h"
#include "nsterm.h"

#include "mtlterm.h"

/* -----------------------------------------------------------------------
   Metal shader source (embedded so we don't need a .metallib bundle).
   Compiled at runtime with newLibraryWithSource:options:error:.
   ----------------------------------------------------------------------- */

static NSString * const MTL_SHADER_SOURCE = @R"MSL(
#include <metal_stdlib>
using namespace metal;

struct GlyphVertex {
  float2 position  [[attribute(0)]];
  float2 texCoord  [[attribute(1)]];
  float4 color     [[attribute(2)]];
};

struct RectVertex {
  float2 position  [[attribute(0)]];
  float4 color     [[attribute(1)]];
};

struct Uniforms {
  float2 screenSize;
};

struct GlyphOut {
  float4 position [[position]];
  float2 texCoord;
  float4 color;
};

struct RectOut {
  float4 position [[position]];
  float4 color;
};

static float2 to_ndc(float2 px, float2 sz) {
  return float2((px.x / sz.x) * 2.0 - 1.0,
                1.0 - (px.y / sz.y) * 2.0);
}

vertex GlyphOut glyph_vertex(GlyphVertex in [[stage_in]],
                              constant Uniforms &u [[buffer(1)]]) {
  GlyphOut out;
  out.position = float4(to_ndc(in.position, u.screenSize), 0.0, 1.0);
  out.texCoord = in.texCoord;
  out.color    = in.color;
  return out;
}

// Premultiplied output plus a second blend source holding the coverage:
// the pipeline computes dst = color + dst * (1 - factor.a), so a solid
// quad (coverage 1) replaces the destination -- translucent backgrounds
// included -- while glyphs composite over what is below.
struct GlyphFragOut {
  float4 color  [[color(0), index(0)]];
  float4 factor [[color(0), index(1)]];
};

fragment GlyphFragOut glyph_fragment(GlyphOut in [[stage_in]],
                                texture2d<float> atlas [[texture(0)]],
                                sampler smp           [[sampler(0)]]) {
  float coverage = atlas.sample(smp, in.texCoord).r;
  float a = in.color.a * coverage;
  GlyphFragOut out;
  out.color  = float4(in.color.rgb * a, a);
  out.factor = float4(coverage);
  return out;
}

vertex RectOut rect_vertex(RectVertex in [[stage_in]],
                            constant Uniforms &u [[buffer(1)]]) {
  RectOut out;
  out.position = float4(to_ndc(in.position, u.screenSize), 0.0, 1.0);
  out.color    = in.color;
  return out;
}

fragment float4 rect_fragment(RectOut in [[stage_in]]) {
  return in.color;
}

// Full-screen blit: copy the staticTexture to screen
struct BlitVertex {
  float2 position [[attribute(0)]];
  float2 texCoord [[attribute(1)]];
};
struct BlitOut {
  float4 position [[position]];
  float2 texCoord;
};
vertex BlitOut blit_vertex(BlitVertex in [[stage_in]]) {
  BlitOut out;
  out.position = float4(in.position, 0.0, 1.0);
  out.texCoord = in.texCoord;
  return out;
}
fragment float4 blit_fragment(BlitOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]],
                               sampler smp          [[sampler(0)]]) {
  return tex.sample(smp, in.texCoord);
}

// A shape of one color: particles, the cursor trail and the cursor body
struct ParticleVertex {
  float2 position [[attribute(0)]];
  float4 color    [[attribute(1)]]; // rgb + alpha (pre-multiplied age)
};
struct ParticleOut {
  float4 position [[position]];
  float4 color;
};
vertex ParticleOut particle_vertex(ParticleVertex in [[stage_in]],
                                    constant Uniforms &u [[buffer(1)]]) {
  ParticleOut out;
  out.position = float4(to_ndc(in.position, u.screenSize), 0.0, 1.0);
  out.color    = in.color;
  return out;
}
fragment float4 particle_fragment(ParticleOut in [[stage_in]]) {
  return in.color;
}

// Inline image — sample RGBA texture and output directly with alpha
struct ImageVertex {
  float2 position [[attribute(0)]];
  float2 texCoord [[attribute(1)]];
  float  alpha    [[attribute(2)]];
};
struct ImageOut {
  float4 position [[position]];
  float2 texCoord;
  float  alpha;
};
vertex ImageOut image_vertex(ImageVertex in [[stage_in]],
                              constant Uniforms &u [[buffer(1)]]) {
  ImageOut out;
  out.position = float4(to_ndc(in.position, u.screenSize), 0.0, 1.0);
  out.texCoord = in.texCoord;
  out.alpha    = in.alpha;
  return out;
}
fragment float4 image_fragment(ImageOut in [[stage_in]],
                                texture2d<float> img [[texture(0)]],
                                sampler smp          [[sampler(0)]]) {
  // Textures hold premultiplied alpha.
  return img.sample(smp, in.texCoord) * in.alpha;
}

// A canvas without smoothing: the texel at the center of the pixel.  An
// interpolated texture coordinate is not accurate enough for a center on
// the border of two texels.
struct CanvasMap {
  float2 origin;  // of the quad, in pixels
  float2 step;    // texels per pixel
  float2 texel;   // at the origin
};
fragment float4 canvas_fragment(ImageOut in [[stage_in]],
                                texture2d<float> img [[texture(0)]],
                                constant CanvasMap &map [[buffer(0)]]) {
  float2 texel = (in.position.xy - map.origin) * map.step + map.texel;
  return img.read(uint2(max(texel, 0.0))) * in.alpha;
}
)MSL";

/* -----------------------------------------------------------------------
   Vertex types
   ----------------------------------------------------------------------- */

typedef struct {
  float x, y, u, v, r, g, b, a;
} MtlGlyphVertex;

typedef struct {
  float x, y, r, g, b, a;
} MtlRectVertex;

typedef struct {
  float screen_width, screen_height;
} MtlUniforms;

/* -----------------------------------------------------------------------
   Global state
   ----------------------------------------------------------------------- */

/* Shared Metal device (one per process) */
static id<MTLDevice>      g_device       = nil;
static id<MTLCommandQueue> g_queue       = nil;
static id<MTLLibrary>     g_library      = nil;
static id<MTLRenderPipelineState> g_glyph_pipeline = nil;
static id<MTLRenderPipelineState> g_rect_pipeline  = nil;
static id<MTLSamplerState>        g_sampler        = nil; /* linear: glyph atlas */
static id<MTLSamplerState>        g_nearest_sampler = nil; /* nearest: blit */
static id<MTLSamplerState>        g_repeat_sampler = nil;  /* nearest, tiled: stipples */

/* Glyph atlas */
static id<MTLTexture>    g_atlas         = nil;
static int               g_atlas_next_x  = 0;
static int               g_atlas_next_y  = 0;
static int               g_atlas_row_h   = 0;
/* Backing scale the atlas glyphs are rasterized at (1.0 on a 1x display, 2.0 on
   Retina).  Glyphs are baked at physical resolution so they stay crisp on the
   physical-pixel static texture; draw sites divide the physical metrics back to
   logical pixels.  Reset the atlas when this changes (e.g. window moves to a
   monitor with a different DPI).  */
static CGFloat           g_atlas_scale   = 1.0;
/* Color-glyph (emoji) cache lives further down; cleared on scale change. */
static void mtl_color_glyph_cache_clear (void);
static NSUInteger mtl_color_glyph_count (void);
static struct gfx_driver mtl_gfx_driver;

/* Unified glyph+rect batch.  Glyph quads and
   solid rects accumulate in one CPU vertex array, in submission order,
   and flush as a single draw call; the rects sample a white block
   reserved in the atlas, so no pipeline switch ever splits the batch.
   Each quad is clipped on the CPU at queue time against the recording
   frame's clip rect, so the batch also survives clip changes and crosses
   glyph strings.  Flushed
   by: a different target frame, any non-batched primitive (image,
   fringe, color glyph), a blit (scroll/shift), the end of the cycle, a
   capture, and an atlas repack.  */
@class MtlFrameData;
static MtlGlyphVertex   *g_batch        = NULL;
static int               g_batch_verts  = 0;
static int               g_batch_cap    = 0;
static MtlFrameData     *g_batch_fd     = nil;  /* unretained owner */
/* Clip rect for the current glyph string (logical px).  Lives here, not
   on MtlFrameData: it is read per QUAD in mtl_batch_append, where an
   objc_msgSend per access would be measurable, and render cycles never
   interleave, so a single global pair is correct.  */
static BOOL              g_clip_on      = NO;
static NSRect            g_clip_rect;
static void mtl_flush_batch (void);
static void mtl_atlas_reset (void);

/* Counters of the glyph atlas and cache, see mtl_get_atlas_stats.  */
static struct mtl_atlas_stats g_atlas_stats;

/* Texture coordinates of the white block's center texel.  */
#define MTL_WHITE_U (2.0f / MTL_ATLAS_WIDTH)
#define MTL_WHITE_V (2.0f / MTL_ATLAS_HEIGHT)

/* Global animation configuration (Lisp-configurable) */
MtlCursorMode   g_mtl_cursor_mode    = MTL_CURSOR_BLOCK;
NSUInteger      g_mtl_trail_len       = 20;
/* Smear mode: seconds the trailing edge takes to (nearly) catch up
   after a move of 100 pixels or more.  */
float           g_mtl_smear_duration  = 0.12f;
/* Opacity of the overlay on the windows other than the selected one,
   0 for none, and its color as 0xRRGGBB, or -1 for the frame's
   background color.  */
float           g_mtl_window_dim      = 0;
long            g_mtl_window_dim_color = -1;
/* Seconds a window flashes when it becomes the selected one, 0 for no
   flash, and the opacity that the flash starts with.  */
float           g_mtl_window_flash    = 0;
float           g_mtl_window_flash_opacity = 0;

/* Seconds a child frame takes to fade in when it is shown, 0 for no
   fade.  */
double          g_mtl_child_fade      = 0;

/* Master switch for the GPU animation layer (cursor effects and
   particles).  When off, the cursor is drawn directly into the static
   texture (like NS) and no cursor overlay is drawn.  Toggle from Lisp
   with (gpu-animations t). */
BOOL            g_mtl_animations_enabled = YES;

/* Per-command gate set from Lisp (pre-command-hook): when YES, the cursor
   effects that imply motion (sonicboom/ripple/pixiedust bursts and the
   torpedo trail) are suppressed for this redisplay, so typing does not
   trigger them.  Cursor MOVEMENT commands leave it NO.  */
BOOL            g_mtl_cursor_suppress_effects = NO;

/* Additional global pipeline state */
static id<MTLRenderPipelineState> g_blit_pipeline     = nil;
static id<MTLRenderPipelineState> g_particle_pipeline = nil;

/* -----------------------------------------------------------------------
   Compositor thread.

   The main thread draws into each frame's static texture and publishes
   a scene.  The compositor thread blits the texture of the scene to a
   drawable, draws the overlays on top (video, cross-fade, window border,
   cursor effects) and presents.  It advances the cursor effects itself,
   so they run while the main thread is busy, and it alone waits for
   drawables.
   ----------------------------------------------------------------------- */

/* Guards what both threads use: the settings named at mtl_comp_lock, the
   animator, video player and shared instance variables of each
   MtlFrameData, and mtl_comp_frames.  Do not take it in a callback from
   Core Animation or Metal: they call with locks of their own held, which
   the compositor thread waits for while it holds this one.  */
static pthread_mutex_t mtl_comp_mutex = PTHREAD_MUTEX_INITIALIZER;

/* Signaled when a frame may have become due for a present.  */
static pthread_cond_t mtl_comp_cond = PTHREAD_COND_INITIALIZER;

/* The frames the compositor thread presents.  */
static NSMutableArray<MtlFrameData *> *mtl_comp_frames;

/* The most presents queued per frame that have not reached the screen
   yet.  One per refresh takes two, as a present shows at the second
   refresh after it.  */
#define MTL_PRESENTS_QUEUED 2

/* A present not reported to have reached the screen after this many
   seconds stops holding back the next one.  */
#define MTL_PRESENT_STALE 0.1

/* Drawing committed without a present stops holding back presents after
   this many seconds.  */
#define MTL_HOLD_STALE 0.25

static void mtl_comp_register (MtlFrameData *fd);

void
mtl_comp_lock (void)
{
  pthread_mutex_lock (&mtl_comp_mutex);
}

void
mtl_comp_unlock (void)
{
  pthread_mutex_unlock (&mtl_comp_mutex);
}

/* Inline image pipeline (RGBA, full texture output) */
static id<MTLRenderPipelineState> g_image_pipeline    = nil;
static id<MTLRenderPipelineState> g_canvas_pipeline   = nil;
static id<MTLRenderPipelineState> g_snapshot_pipeline = nil;

/* -----------------------------------------------------------------------
   Color utilities
   ----------------------------------------------------------------------- */

static inline void
unpack_color (unsigned long c, float *r, float *g, float *b)
{
  *r = ((c >> 16) & 0xFF) / 255.0f;
  *g = ((c >>  8) & 0xFF) / 255.0f;
  *b = ((c      ) & 0xFF) / 255.0f;
}

/* Convert an NSColor * (as returned by FRAME_BACKGROUND_COLOR /
   FRAME_FOREGROUND_COLOR from nsterm.h) to a packed 0xRRGGBB unsigned long
   suitable for our Metal rendering helpers.  */
static inline unsigned long
ns_color_to_pixel (NSColor *c)
{
  if (!c) return 0;
  NSColor *rgb = [c colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]];
  if (!rgb) rgb = c;
  unsigned long r = (unsigned long)([rgb redComponent]   * 255.0 + 0.5) & 0xFF;
  unsigned long g = (unsigned long)([rgb greenComponent] * 255.0 + 0.5) & 0xFF;
  unsigned long b = (unsigned long)([rgb blueComponent]  * 255.0 + 0.5) & 0xFF;
  return (r << 16) | (g << 8) | b;
}

/* -----------------------------------------------------------------------
   Translucent frames (alpha-background)

   The `ns-alpha-elements' frame parameter picks which backgrounds the
   opacity applies to: `ns-alpha-default' (the frame background and
   default-face text), `ns-alpha-glyphs' (other faces' backgrounds),
   `ns-alpha-fringe' (fringes, internal borders), a list of these, or
   t / `ns-alpha-all' / nil for all of them.  `ns-background-blur' is the
   radius of the blur applied to whatever shows through.
   ----------------------------------------------------------------------- */

extern int CGSSetWindowBackgroundBlurRadius (int connection, int window,
                                             int radius);
extern int CGSDefaultConnectionForThread (void);

#define MTL_BG_ALL ((1u << GFX_BG_DEFAULT) | (1u << GFX_BG_GLYPHS) \
                    | (1u << GFX_BG_FRINGE))

static unsigned int
mtl_alpha_element_bit (Lisp_Object sym)
{
  if (EQ (sym, Qt) || EQ (sym, Qns_alpha_all))
    return MTL_BG_ALL;
  if (EQ (sym, Qns_alpha_default))
    return 1u << GFX_BG_DEFAULT;
  if (EQ (sym, Qns_alpha_glyphs))
    return 1u << GFX_BG_GLYPHS;
  if (EQ (sym, Qns_alpha_fringe))
    return 1u << GFX_BG_FRINGE;
  return 0;
}

static unsigned int
mtl_alpha_kinds (struct frame *f)
{
  Lisp_Object el = get_frame_param (f, Qns_alpha_elements);
  if (NILP (el))
    return MTL_BG_ALL;
  if (!CONSP (el))
    return mtl_alpha_element_bit (el);
  unsigned int kinds = 0;
  for (; CONSP (el); el = XCDR (el))
    kinds |= mtl_alpha_element_bit (XCAR (el));
  return kinds;
}

static float
mtl_background_alpha (struct frame *f, enum gfx_bg_kind kind)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !(fd.bgKinds & (1u << kind)))
    return 1.0f;
  return fd.bgAlpha;
}

/* Bring FD's window, layers and blur in line with the frame's
   alpha-background.  Runs at the start of every render cycle, which also
   undoes the NS backend resetting the window to opaque (e.g. when the
   background color changes).  */
static void
mtl_sync_translucency (MtlFrameData *fd)
{
  struct frame *f = fd.emacsFrame;
  if (!f)
    return;

  double alpha = f->alpha_background;
  fd.bgAlpha = alpha < 0 ? 0.0f : alpha < 1 ? (float) alpha : 1.0f;
  fd.bgKinds = fd.bgAlpha < 1.0f ? mtl_alpha_kinds (f) : 0;
  BOOL clear = fd.bgKinds != 0;

  if (fd.metalLayer.opaque == clear)
    fd.metalLayer.opaque = !clear;

  NSView *view = FRAME_NS_VIEW (f);
  NSWindow *win = [view window];
  if (!win)
    return;
  if ([win isOpaque] == clear)
    [win setOpaque:!clear];
  if (clear)
    {
      if ([[win backgroundColor] alphaComponent] > 0)
        [win setBackgroundColor:[NSColor clearColor]];
      /* The NS backend's own layer sits under ours; its last CPU-drawn
         frame would show through.  */
      if (view.layer.contents)
        view.layer.contents = nil;
    }
  else if ([[win backgroundColor] alphaComponent] == 0)
    [win setBackgroundColor:FRAME_BACKGROUND_COLOR (f)];

  int radius = 0;
  if (clear)
    {
      Lisp_Object blur = get_frame_param (f, Qns_background_blur);
      if (FIXNATP (blur))
        radius = XFIXNAT (blur) > 1000 ? 1000 : (int) XFIXNAT (blur);
      else if (FLOATP (blur) && XFLOAT_DATA (blur) > 0)
        radius = XFLOAT_DATA (blur) > 1000 ? 1000 : (int) XFLOAT_DATA (blur);
    }
  if (radius != fd.appliedBlur && [win windowNumber] > 0)
    {
      CGSSetWindowBackgroundBlurRadius (CGSDefaultConnectionForThread (),
                                        (int) [win windowNumber], radius);
      fd.appliedBlur = radius;
    }
}

/* -----------------------------------------------------------------------
   Global Metal setup (called once)
   ----------------------------------------------------------------------- */

id<MTLDevice>
mtl_get_device (void) { return g_device; }

id<MTLCommandQueue>
mtl_get_queue (void) { return g_queue; }

static BOOL
mtl_global_setup (void)
{
  if (g_device) return YES;

  g_device = MTLCreateSystemDefaultDevice ();
  if (!g_device) return NO;

  g_queue = [g_device newCommandQueue];

  /* Compile shaders from embedded source */
  MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
  opts.fastMathEnabled = YES;
  NSError *err = nil;
  g_library = [g_device newLibraryWithSource:MTL_SHADER_SOURCE
                                      options:opts
                                        error:&err];
  if (!g_library)
    {
      NSLog (@"emacs-mtl: shader compile error: %@", err);
      return NO;
    }

  mtl_atlas_reset ();           /* create the glyph atlas */

  /* Linear sampler: for glyph atlas (sub-pixel accuracy) */
  MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
  sd.minFilter = MTLSamplerMinMagFilterLinear;
  sd.magFilter = MTLSamplerMinMagFilterLinear;
  g_sampler = [g_device newSamplerStateWithDescriptor:sd];

  /* Nearest sampler: for screen blit (pixel-perfect, no blur) */
  MTLSamplerDescriptor *nsd = [[MTLSamplerDescriptor alloc] init];
  nsd.minFilter = MTLSamplerMinMagFilterNearest;
  nsd.magFilter = MTLSamplerMinMagFilterNearest;
  g_nearest_sampler = [g_device newSamplerStateWithDescriptor:nsd];

  /* Nearest and repeating: face stipples, tiled across a quad.  */
  MTLSamplerDescriptor *rsd = [[MTLSamplerDescriptor alloc] init];
  rsd.minFilter = MTLSamplerMinMagFilterNearest;
  rsd.magFilter = MTLSamplerMinMagFilterNearest;
  rsd.sAddressMode = MTLSamplerAddressModeRepeat;
  rsd.tAddressMode = MTLSamplerAddressModeRepeat;
  g_repeat_sampler = [g_device newSamplerStateWithDescriptor:rsd];
  [rsd release];

  /* Build glyph pipeline */
  {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction  = [g_library newFunctionWithName:@"glyph_vertex"];
    pd.fragmentFunction = [g_library newFunctionWithName:@"glyph_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor      = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSource1Alpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor    = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSource1Alpha;

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2;
    vd.attributes[0].offset = offsetof (MtlGlyphVertex, x);
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatFloat2;
    vd.attributes[1].offset = offsetof (MtlGlyphVertex, u);
    vd.attributes[1].bufferIndex = 0;
    vd.attributes[2].format = MTLVertexFormatFloat4;
    vd.attributes[2].offset = offsetof (MtlGlyphVertex, r);
    vd.attributes[2].bufferIndex = 0;
    vd.layouts[0].stride = sizeof (MtlGlyphVertex);
    pd.vertexDescriptor = vd;

    g_glyph_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd
                                                                error:&err];
    if (!g_glyph_pipeline)
      NSLog (@"emacs-mtl: glyph pipeline error: %@", err);
  }

  /* Build rect pipeline */
  {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction  = [g_library newFunctionWithName:@"rect_vertex"];
    pd.fragmentFunction = [g_library newFunctionWithName:@"rect_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor      = MTLBlendFactorSourceAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor    = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2;
    vd.attributes[0].offset = offsetof (MtlRectVertex, x);
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatFloat4;
    vd.attributes[1].offset = offsetof (MtlRectVertex, r);
    vd.attributes[1].bufferIndex = 0;
    vd.layouts[0].stride = sizeof (MtlRectVertex);
    pd.vertexDescriptor = vd;

    g_rect_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd
                                                               error:&err];
    if (!g_rect_pipeline)
      NSLog (@"emacs-mtl: rect pipeline error: %@", err);
  }

  /* Blit pipeline (texture → screen) */
  {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction  = [g_library newFunctionWithName:@"blit_vertex"];
    pd.fragmentFunction = [g_library newFunctionWithName:@"blit_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    /* No blending: blit replaces destination */

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2; /* position */
    vd.attributes[0].offset = 0;
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatFloat2; /* texCoord */
    vd.attributes[1].offset = 8;
    vd.attributes[1].bufferIndex = 0;
    vd.layouts[0].stride = 16;
    pd.vertexDescriptor = vd;

    g_blit_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_blit_pipeline) NSLog(@"emacs-mtl: blit pipeline error: %@", err);
  }

  /* Particle pipeline */
  {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction  = [g_library newFunctionWithName:@"particle_vertex"];
    pd.fragmentFunction = [g_library newFunctionWithName:@"particle_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor      = MTLBlendFactorSourceAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor    = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2; /* position */
    vd.attributes[0].offset = 0;
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatFloat4; /* color+alpha */
    vd.attributes[1].offset = 8;
    vd.attributes[1].bufferIndex = 0;
    vd.layouts[0].stride = 24;
    pd.vertexDescriptor = vd;

    g_particle_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_particle_pipeline) NSLog(@"emacs-mtl: particle pipeline error: %@", err);
  }

  /* Image pipeline (RGBA textures, alpha blending) */
  {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction  = [g_library newFunctionWithName:@"image_vertex"];
    pd.fragmentFunction = [g_library newFunctionWithName:@"canvas_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor      = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor    = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format      = MTLVertexFormatFloat2; /* position */
    vd.attributes[0].offset      = 0;
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format      = MTLVertexFormatFloat2; /* texCoord */
    vd.attributes[1].offset      = 8;
    vd.attributes[1].bufferIndex = 0;
    vd.attributes[2].format      = MTLVertexFormatFloat;  /* alpha */
    vd.attributes[2].offset      = 16;
    vd.attributes[2].bufferIndex = 0;
    vd.layouts[0].stride         = 20;
    pd.vertexDescriptor          = vd;

    g_canvas_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_canvas_pipeline) NSLog(@"emacs-mtl: canvas pipeline error: %@", err);

    pd.fragmentFunction = [g_library newFunctionWithName:@"image_fragment"];
    g_image_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_image_pipeline) NSLog(@"emacs-mtl: image pipeline error: %@", err);

    /* The snapshot of a cross-fade also replaces what is below its
       transparent parts, as far as the blend color says.  */
    pd.colorAttachments[0].sourceRGBBlendFactor      = MTLBlendFactorBlendAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusBlendAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor    = MTLBlendFactorBlendAlpha;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusBlendAlpha;
    g_snapshot_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_snapshot_pipeline) NSLog(@"emacs-mtl: snapshot pipeline error: %@", err);
  }

  return YES;
}

/* -----------------------------------------------------------------------
   Glyph cache — open-addressing hash, global (shared across all frames)
   ----------------------------------------------------------------------- */

#define MTL_CACHE_SLOTS 16384

static MtlGlyphCacheEntry g_glyph_cache[MTL_CACHE_SLOTS];

static void
glyph_cache_init (void)
{
  memset (g_glyph_cache, 0, sizeof (g_glyph_cache));
  g_atlas_next_x  = 0;
  g_atlas_next_y  = 0;
  g_atlas_row_h   = 0;
}

/* Fonts with entries in the glyph caches.  The caches key on the CTFont
   address, so each font stays retained while its entries exist; a freed
   font's address could otherwise be reused by a different font, which
   would then hit the old font's glyphs.  Members are compared by
   address: two CTFonts opened with the same name and size are distinct
   objects that are CFEqual.  */
static CFMutableSetRef g_glyph_fonts;

static void
mtl_glyph_font_retain (CTFontRef font)
{
  if (!g_glyph_fonts)
    {
      CFSetCallBacks callbacks = kCFTypeSetCallBacks;
      callbacks.equal = NULL;
      callbacks.hash = NULL;
      g_glyph_fonts = CFSetCreateMutable (kCFAllocatorDefault, 0, &callbacks);
    }
  CFSetAddValue (g_glyph_fonts, font);
}

/* Start a fresh glyph atlas (2048x2048 R8Unorm, grayscale coverage) and
   empty the glyph caches, then reserve the 4x4 white block at (0,0) that
   batched solid rects sample (see g_batch).  Queued quads still reference
   the old layout, so they are flushed first.  The atlas is a new texture
   rather than the old one overwritten: draws already encoded but not yet
   executed keep the old texture alive and must still sample its
   contents.  Used at startup, on overflow, and on a backing scale
   change.  */
static void
mtl_atlas_reset (void)
{
  mtl_flush_batch ();
  glyph_cache_init ();
  mtl_color_glyph_cache_clear ();
  g_atlas_stats.glyphs = 0;
  if (g_glyph_fonts)
    CFSetRemoveAllValues (g_glyph_fonts);

  MTLTextureDescriptor *td =
    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                       width:MTL_ATLAS_WIDTH
                                                      height:MTL_ATLAS_HEIGHT
                                                   mipmapped:NO];
  td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  [g_atlas release];
  g_atlas = [g_device newTextureWithDescriptor:td];
  if (g_atlas)
    {
      static const uint8_t white[16] = {
        255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255,
      };
      [g_atlas replaceRegion:MTLRegionMake2D (0, 0, 4, 4) mipmapLevel:0
                   withBytes:white bytesPerRow:4];
      g_atlas_next_x = 5;
      g_atlas_next_y = 0;
      g_atlas_row_h  = 4;
    }
}

static unsigned int
glyph_cache_slot (uint64_t key)
{
  /* Fibonacci hashing */
  return (unsigned int)((key * 11400714819323198485ULL) >> 50) & (MTL_CACHE_SLOTS - 1);
}

/* See mtl_cache_glyph_id for KEY.  */
static MtlGlyphCacheEntry *
glyph_cache_lookup (uint64_t key)
{
  unsigned int slot = glyph_cache_slot (key);
  for (int i = 0; i < 32; i++)
    {
      MtlGlyphCacheEntry *e = &g_glyph_cache[(slot + i) & (MTL_CACHE_SLOTS - 1)];
      if (!e->valid) return NULL;
      if (e->cache_key == key) return e;
    }
  return NULL;
}

static MtlGlyphCacheEntry *
glyph_cache_insert (uint64_t key)
{
  unsigned int slot = glyph_cache_slot (key);
  for (int i = 0; i < 32; i++)
    {
      MtlGlyphCacheEntry *e = &g_glyph_cache[(slot + i) & (MTL_CACHE_SLOTS - 1)];
      if (!e->valid)
        {
          memset (e, 0, sizeof *e);
          e->cache_key = key;
          e->valid = true;
          return e;
        }
    }
  /* The probe window is full: evict its first slot.  */
  g_atlas_stats.evictions++;
  MtlGlyphCacheEntry *e = &g_glyph_cache[slot];
  memset (e, 0, sizeof *e);
  e->cache_key = key;
  e->valid = true;
  return e;
}

/* Copy the BW x BH coverage bitmap PX into free space of the glyph
   atlas, starting a fresh atlas if it is full, and return a new cache
   entry for KEY with its place and size.  */
static MtlGlyphCacheEntry *
mtl_atlas_add (uint64_t key, const uint8_t *px, int bw, int bh)
{
  if (g_atlas_next_x + bw > MTL_ATLAS_WIDTH)
    {
      g_atlas_next_x  = 0;
      g_atlas_next_y += g_atlas_row_h + 1;
      g_atlas_row_h   = 0;
    }
  if (g_atlas_next_y + bh > MTL_ATLAS_HEIGHT)
    {
      mtl_atlas_reset ();
      g_atlas_stats.overflows++;
    }
  g_atlas_stats.glyphs++;
  g_atlas_stats.rasterized++;

  [g_atlas replaceRegion:MTLRegionMake2D ((NSUInteger) g_atlas_next_x,
                                          (NSUInteger) g_atlas_next_y,
                                          (NSUInteger) bw, (NSUInteger) bh)
             mipmapLevel:0 withBytes:px bytesPerRow:(NSUInteger) bw];

  MtlGlyphCacheEntry *entry = glyph_cache_insert (key);
  entry->atlas_x = g_atlas_next_x;
  entry->atlas_y = g_atlas_next_y;
  entry->width   = bw;
  entry->height  = bh;

  g_atlas_next_x += bw + 1;
  if (bh > g_atlas_row_h) g_atlas_row_h = bh;
  return entry;
}

struct mtl_atlas_stats
mtl_get_atlas_stats (void)
{
  struct mtl_atlas_stats stats = g_atlas_stats;
  stats.used_height = g_atlas_next_y + g_atlas_row_h;
  stats.color_glyphs = (int) mtl_color_glyph_count ();
  return stats;
}

/* -----------------------------------------------------------------------
   Glyph rasterization — CoreText → R8Unorm atlas patch
   ----------------------------------------------------------------------- */

/* Core Graphics smooths glyphs in five levels of boldness, which depend
   on the luminance of the color.  This is a gray of each level.  */
static const CGFloat mtl_smoothing_gray[] = { 0, 0.54, 0.74, 0.88, 1 };

/* The linear value of the sRGB component C.  */
static float
mtl_srgb_to_linear (float c)
{
  return c <= 0.04045f ? c / 12.92f : powf ((c + 0.055f) / 1.055f, 2.4f);
}

/* The smoothing level of COLOR, its luminance in quarters.  */
static int
mtl_smoothing_level (unsigned long color)
{
  static unsigned long last_color;
  static int last_level;

  if (color != last_color)
    {
      float r, g, b;
      unpack_color (color, &r, &g, &b);
      float luminance = (0.2126f * mtl_srgb_to_linear (r)
			 + 0.7152f * mtl_srgb_to_linear (g)
			 + 0.0722f * mtl_srgb_to_linear (b));
      last_color = color;
      last_level = luminance * 4 + 0.5f;
    }
  return last_level;
}

/* Rasterize a glyph into the atlas and return its cache entry for KEY.
   For the macfont backend, glyph_string.char2b holds glyph IDs, not
   character codes.  */
static MtlGlyphCacheEntry *
mtl_rasterize_glyph_id (CTFontRef font, CGGlyph cgGlyph, uint64_t key,
                        CGFloat slant, CGFloat stroke, CGFloat delta,
                        bool antialias, int smoothing)
{
  if (!g_atlas) return NULL;

  MtlGlyphCacheEntry *entry;
  CGFloat s = g_atlas_scale;

  /* Rasterize at physical resolution, with the font at its own size in a
     scaled context: a font with optical sizes has other shapes at twice
     the size.  BBOX is in physical pixels; draw sites divide the stored
     metrics by g_atlas_scale to get back to logical pixels.  */
  CGRect bbox = CTFontGetBoundingRectsForGlyphs (font,
                   kCTFontOrientationDefault, &cgGlyph, NULL, 1);
  bbox = CGRectApplyAffineTransform (bbox, CGAffineTransformMakeScale (s, s));

  /* Synthetic italic and bold (see macfont_get_synthetic): shear the
     glyph around its origin and stroke its outline, like macfont_draw,
     and grow the box by what that adds.  macfont_draw multiplies the
     stroke width by the backing scale factor and draws into a context
     with that scale, so the factor counts twice in device pixels.  */
  CGFloat line_width = stroke * CTFontGetSize (font) * s * s;
  if (slant != 0)
    {
      bbox.origin.x += slant * bbox.origin.y;
      bbox.size.width += slant * bbox.size.height;
    }
  /* The tips of sharp corners reach further than half the stroke.  */
  if (line_width > 0)
    bbox = CGRectInset (bbox, -1.5 * line_width, -1.5 * line_width);

  delta *= s;
  bbox.origin.x += delta;

  bool empty = CGRectIsEmpty (bbox);
  /* Font smoothing reaches up to two pixels beyond the outline.  */
  bbox = CGRectInset (bbox, -2, -2);

  int bw = (int)ceil (bbox.size.width)  + 2;
  int bh = (int)ceil (bbox.size.height) + 2;
  if (empty)
    {
      /* Space or zero-size glyph: cache as empty.  */
      entry = glyph_cache_insert (key);
      if (!entry) return NULL;
      entry->width = entry->height = 0;
      return entry;
    }

  /* Rasterize the coverage of the glyph.  */
  size_t bpr  = (size_t)bw;
  uint8_t *px = (uint8_t *)calloc (1, bpr * (size_t)bh);
  CGContextRef ctx = CGBitmapContextCreate (px, (size_t)bw, (size_t)bh,
                                             8, bpr, NULL,
                                             (CGBitmapInfo)kCGImageAlphaOnly);

  /* Core Graphics makes smoothed glyphs bolder the lighter their color
     is, also in a context without colors.  */
  CGFloat gray = mtl_smoothing_gray[smoothing];
  CGContextSetShouldAntialias (ctx, antialias);
  CGContextSetShouldSmoothFonts (ctx, true);
  CGContextSetGrayFillColor (ctx, gray, 1.0);
  CGPoint origin = CGPointMake (floor (-bbox.origin.x) + 1,
                                 floor (-bbox.origin.y) + 1);
  if (line_width > 0)
    {
      CGContextSetTextDrawingMode (ctx, kCGTextFillStroke);
      CGContextSetGrayStrokeColor (ctx, gray, 1.0);
      CGContextSetLineWidth (ctx, line_width / s);
    }
  origin.x += delta;
  CGContextScaleCTM (ctx, s, s);
  /* The text matrix slants the glyph, but not the pen of the stroke.  */
  CGContextSetTextMatrix (ctx, CGAffineTransformMake (1, 0, slant, 1, 0, 0));
  CGContextSetTextPosition (ctx, origin.x / s, origin.y / s);
  CTFontDrawGlyphs (font, &cgGlyph, &CGPointZero, 1, ctx);
  CGContextRelease (ctx);

  entry = mtl_atlas_add (key, px, bw, bh);
  free (px);

  /* The raster placed the baseline at raster_oy measured from the BOTTOM of the
     bh-tall cell (Core Graphics draws y-up).  All draw sites expect bearing_y to
     be the distance from the cell's TOP edge down to the baseline, so that
     y0 = baseline - bearing_y lands the cell top correctly.  That distance is
     (bh - raster_oy): the row at top-down index r covers CG y in
     [bh-1-r, bh-r), so the baseline CG y = raster_oy lies bh - raster_oy rows
     below the top edge.  */
  int raster_oy = (int)(floor (-bbox.origin.y) + 1);

  entry->bearing_x = (int)(floor (-bbox.origin.x) + 1);
  entry->bearing_y = bh - raster_oy;

  return entry;
}

/* The atlas entry of a glyph, rasterized if it has none.
   char2b[i] in glyph_string is a GLYPH ID (CGGlyph), not a Unicode codepoint.
   We use it directly with CoreText APIs that accept CGGlyph.
   SLANT and STROKE are the font's synthetic italic and bold, see
   macfont_get_synthetic, and DELTA is the glyph's offset from the pen
   position, see macfont_get_advance_delta.  ANTIALIAS says whether to
   antialias the glyph, see macfont_antialias_p.  COLOR is the color that the
   glyph is going to be drawn in. */
static MtlGlyphCacheEntry *
mtl_cache_glyph_id (CTFontRef font, CGGlyph glyphId, CGFloat slant,
                    CGFloat stroke, CGFloat delta, bool antialias,
                    unsigned long color)
{
  if (!font) return NULL;

  /* Cache key = (font_ptr × large_prime) XOR glyphId, with the top two
     bits flipped for a synthetic italic and bold, the next three for
     the font smoothing and one for no antialiasing.  All but the
     smoothing are properties of the Emacs font and not of its CTFont,
     like DELTA.  */
  uint64_t key = ((uint64_t)(uintptr_t)font * 6364136223846793005ULL) ^ (uint64_t)glyphId;
  if (slant != 0) key ^= 1ULL << 62;
  if (stroke != 0) key ^= 1ULL << 63;
  int smoothing = mtl_smoothing_level (color);
  key ^= (uint64_t) smoothing << 59;
  if (!antialias) key ^= 1ULL << 58;
  key ^= (uint64_t) lround (delta * 1024) * 0x9E3779B97F4A7C15ULL;

  MtlGlyphCacheEntry *e = glyph_cache_lookup (key);
  if (e) return e;
  if (!g_atlas) return NULL;

  e = mtl_rasterize_glyph_id (font, glyphId, key, slant, stroke, delta,
                              antialias, smoothing);
  if (e)
    mtl_glyph_font_retain (font);
  return e;
}

/* -----------------------------------------------------------------------
   Per-frame Metal state (stored as ObjC associated object on EmacsView)
   ----------------------------------------------------------------------- */

static const char mtl_frame_key;

MtlFrameData *
mtl_get_frame_data (struct frame *f)
{
  if (!FRAME_NS_P (f)) return NULL;
  NSView *view = FRAME_NS_VIEW (f);
  if (!view) return NULL;
  return (__bridge MtlFrameData *)objc_getAssociatedObject (
    view, &mtl_frame_key);
}

/* Add a CAMetalLayer sublayer to an existing NS frame's EmacsView.
   Returns the frame data object or NULL on failure. */
MtlFrameData *
mtl_setup_frame (struct frame *f)
{
  if (!mtl_global_setup ()) return NULL;

  NSView *view = FRAME_NS_VIEW (f);
  if (!view) return NULL;

  /* Already set up? */
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (fd) return fd;

  view.wantsLayer = YES;

  CAMetalLayer *layer = [CAMetalLayer layer];
  layer.device        = g_device;
  layer.pixelFormat   = MTLPixelFormatBGRA8Unorm;
  layer.framebufferOnly = YES;
  layer.frame         = view.bounds;
  layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;

  /* Retina scaling */
  CGFloat scale = view.window
    ? view.window.backingScaleFactor
    : [[NSScreen mainScreen] backingScaleFactor];
  layer.contentsScale = scale;
  layer.drawableSize  = CGSizeMake (view.bounds.size.width  * scale,
                                     view.bounds.size.height * scale);

  /* Put it below the layers of the subviews: scroll bars and xwidgets
     show above what Metal draws.  */
  [view.layer insertSublayer:layer atIndex:0];

  /* Uniform buffer */
  id<MTLBuffer> ubuf = [g_device newBufferWithLength:sizeof (MtlUniforms)
                                             options:MTLResourceStorageModeShared];

  fd = [[MtlFrameData alloc] init];
  fd.metalLayer   = layer;
  fd.uniformBuffer = ubuf;
  [ubuf release];
  fd.emacsFrame   = f;

  MtlAnimator *anim = [[MtlAnimator alloc] init];
  fd.animator = anim;
  [anim release];

  /* Register the Metal implementation of the gfx driver vtable
     (the neutral policy in gfxterm.c draws through it).  */
  gfx_drv = &mtl_gfx_driver;

  objc_setAssociatedObject (view, &mtl_frame_key,
                             fd, OBJC_ASSOCIATION_RETAIN);
  mtl_comp_register (fd);
  [fd release];
  return fd;
}

/* -----------------------------------------------------------------------
   Spring physics helpers
   ----------------------------------------------------------------------- */

#define SPRING_OMEGA 8.0f  /* sqrt(k/m): settles in ~150ms */

/* How long a torpedo trail sample stays visible before it fully fades.
   The tail dissipates on its own this many seconds after the cursor stops. */
#define MTL_TRAIL_LIFETIME 0.40f

static void
spring_update (MtlSpring1D *s, float target, float dt)
{
  float omega = SPRING_OMEGA;
  float c1 = s->pos - target;
  float c2 = s->vel + omega * c1;
  float e   = expf (-omega * dt);
  s->pos = target + (c1 + c2 * dt) * e;
  s->vel = (c2 - omega * (c1 + c2 * dt)) * e;
}

/* Sequence tracing for present-flow debugging (MTL_LOG_SEQ=1). */
static BOOL
mtl_log_seq_p (void)
{
  static int on = -1;
  if (on < 0) on = getenv ("MTL_LOG_SEQ") != NULL;
  return on > 0;
}

#define MTL_SEQ(fmt, ...)                                               \
  do { if (mtl_log_seq_p ())                                            \
         fprintf (stderr, "[mtlseq %.3f] " fmt "\n",                    \
                  CACurrentMediaTime (), ##__VA_ARGS__); } while (0)

/* -----------------------------------------------------------------------
   Latency log (gpu-latency-log): when each present was asked for and
   when it reached the screen.
   ----------------------------------------------------------------------- */

#define MTL_LATENCY_SAMPLES 4096

/* An input event that no render cycle has shown after this many seconds
   is dropped instead of being charged to a later one.  */
#define MTL_LATENCY_STALE 1.0

static os_unfair_lock mtl_latency_lock = OS_UNFAIR_LOCK_INIT;
static struct mtl_latency_sample mtl_latency_ring[MTL_LATENCY_SAMPLES];
static unsigned mtl_latency_count;      /* samples stored since the last read */
static _Atomic bool mtl_latency_on;
static id mtl_latency_monitor;

/* Time of the oldest input event not yet charged to a render cycle, or
   0.  Main thread only.  */
static double mtl_latency_input;

void
mtl_latency_note_input (double t)
{
  if (atomic_load (&mtl_latency_on)
      && (mtl_latency_input == 0
          || t - mtl_latency_input > MTL_LATENCY_STALE))
    mtl_latency_input = t;
}

/* Return the pending input time, or 0 if there is none, and forget it.  */
static double
mtl_latency_take_input (void)
{
  double t = mtl_latency_input;
  mtl_latency_input = 0;
  return CACurrentMediaTime () - t > MTL_LATENCY_STALE ? 0 : t;
}

/* Callable from any thread.  */
static void
mtl_latency_record (struct mtl_latency_sample s)
{
  os_unfair_lock_lock (&mtl_latency_lock);
  if (atomic_load (&mtl_latency_on))
    mtl_latency_ring[mtl_latency_count++ % MTL_LATENCY_SAMPLES] = s;
  os_unfair_lock_unlock (&mtl_latency_lock);
}

/* A sample that waits for its presented time and its GPU times, which
   two handlers on different threads supply.  */
struct mtl_latency_pending
{
  struct mtl_latency_sample sample;
  atomic_int parts;             /* how many of the two it has */
};

/* One of the two handlers has filled in its part of P.  After the
   second one, store the sample and free P.  */
static void
mtl_latency_finish (struct mtl_latency_pending *p)
{
  if (atomic_fetch_add (&p->parts, 1) == 1)
    {
      mtl_latency_record (p->sample);
      free (p);
    }
}

bool
mtl_latency_log (bool on)
{
  if (on == atomic_load (&mtl_latency_on))
    return on;
  if (on)
    {
      NSEventMask mask = NSEventMaskKeyDown | NSEventMaskScrollWheel;
      mtl_latency_monitor
        = [[NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                 handler:^(NSEvent *e) {
            mtl_latency_note_input (e.timestamp);
            return e;
          }] retain];
    }
  else
    {
      [NSEvent removeMonitor:mtl_latency_monitor];
      [mtl_latency_monitor release];
      mtl_latency_monitor = nil;
    }
  mtl_latency_input = 0;
  os_unfair_lock_lock (&mtl_latency_lock);
  mtl_latency_count = 0;
  atomic_store (&mtl_latency_on, on);
  os_unfair_lock_unlock (&mtl_latency_lock);
  return on;
}

/* Copy the recorded samples, oldest first, into a malloc'd array stored
   in *OUT, clear the log and return their number.  */
unsigned
mtl_latency_take_samples (struct mtl_latency_sample **out)
{
  struct mtl_latency_sample *v = xmalloc (sizeof mtl_latency_ring);
  os_unfair_lock_lock (&mtl_latency_lock);
  unsigned n = MIN (mtl_latency_count, MTL_LATENCY_SAMPLES);
  unsigned first = mtl_latency_count - n;
  for (unsigned i = 0; i < n; i++)
    v[i] = mtl_latency_ring[(first + i) % MTL_LATENCY_SAMPLES];
  mtl_latency_count = 0;
  os_unfair_lock_unlock (&mtl_latency_lock);
  *out = v;
  return n;
}

/* -----------------------------------------------------------------------
   @implementation MtlAnimator
   ----------------------------------------------------------------------- */

@implementation MtlAnimator

- (instancetype)init
{
  self = [super init];
  if (!self) return nil;
  self.cursorMode    = g_mtl_cursor_mode;
  self.nParticles    = 0;
  self.trailHead     = 0;
  self.trailCount    = 0;
  return self;
}

- (void)setCursorX:(int)x y:(int)y width:(int)w height:(int)h
{
  float fx = (float)x, fy = (float)y;

  /* The first placement is not a motion.  */
  if (self.curTargetW == 0)
    {
      self.curTargetX = fx;
      self.curTargetY = fy;
    }
  if (self.curTargetW == 0 || self.cursorMode != MTL_CURSOR_SPRING)
    {
      self.springX = (MtlSpring1D){fx, 0};
      self.springY = (MtlSpring1D){fy, 0};
    }

  /* Spawn particles when cursor jumps significantly, unless this redisplay
     was caused by a typing/editing command (Lisp sets the suppress flag). */
  float dx = fx - self.curTargetX, dy = fy - self.curTargetY;
  if (!self.suppressEffects
      && (fabsf(dx) > (float)w * 1.5f || fabsf(dy) > (float)h * 1.5f)
      && (self.cursorMode == MTL_CURSOR_PIXIEDUST
          || self.cursorMode == MTL_CURSOR_SONICBOOM
          || self.cursorMode == MTL_CURSOR_RIPPLE))
    [self spawnParticlesAtX:self.curTargetX + w/2 y:self.curTargetY + h/2];

  if (self.cursorMode == MTL_CURSOR_SMEAR)
    [self smearToX:fx y:fy width:(float) w height:(float) h];

  /* Add to trail history (skipped while typing). */
  if (!self.suppressEffects
      && self.cursorMode == MTL_CURSOR_TORPEDO
      && (fabsf(dx) > 1 || fabsf(dy) > 1))
    {
      NSUInteger slot = (self.trailHead + self.trailCount) % MTL_TRAIL_LEN;
      trailX[slot]   = self.curTargetX;
      trailY[slot]   = self.curTargetY;
      trailAge[slot] = 0.0f;            /* fresh sample, fully opaque */
      if (self.trailCount < g_mtl_trail_len)
        self.trailCount++;
      else
        self.trailHead = (self.trailHead + 1) % MTL_TRAIL_LEN;
    }

  self.curTargetX = fx;
  self.curTargetY = fy;
  self.curTargetW = (float)w;
  self.curTargetH = (float)h;
}

/* Smear mode: retarget the four corners on the cell at (X, Y, W, H).
   Corners on the leading side of the motion jump there at once, the
   trailing ones follow, so the cursor stretches from where it was and
   then contracts into the new cell.  That takes g_mtl_smear_duration
   for a move of 100 pixels or more; below, it shrinks with the
   logarithm of the distance, to half of it for 10 pixels or less.  */
- (void)smearToX:(float)x y:(float)y width:(float)w height:(float)h
{
  static const float ux[4] = { 0, 1, 1, 0 }, uy[4] = { 0, 0, 1, 1 };
  float ocx = 0, ocy = 0;
  for (int i = 0; i < 4; i++)
    {
      ocx += smearX[i] / 4;
      ocy += smearY[i] / 4;
    }
  float dx = x + w / 2 - ocx, dy = y + h / 2 - ocy;
  float dist = sqrtf (dx * dx + dy * dy);
  /* At rest, the corners are those of the cell last shown, unless the
     cursor has not been in this mode since.  */
  BOOL snap = (!self.smearActive
               && (self.curTargetW == 0
                   || smearX[0] != self.curTargetX
                   || smearY[0] != self.curTargetY))
              || self.suppressEffects
              || g_mtl_smear_duration <= 0
              || dist < 0.5f;
  float duration = (g_mtl_smear_duration
                    * log10f (MIN (MAX (dist, 10.0f), 100.0f)) / 2);
  float tau = duration / 3;   /* ~95% settled after duration */
  for (int i = 0; i < 4; i++)
    {
      float tx = x + ux[i] * w, ty = y + uy[i] * h;
      float dot = 0;
      if (!snap)
        {
          /* Corner direction from the cell center vs. motion direction.  */
          float cx = ux[i] - 0.5f, cy = uy[i] - 0.5f;
          dot = (cx * dx + cy * dy) / (dist * sqrtf (cx * cx + cy * cy));
        }
      if (snap || dot > 0.1f)
        {
          smearX[i] = tx;
          smearY[i] = ty;
          smearTau[i] = 0;
        }
      else
        smearTau[i] = tau * (0.5f + 0.5f * -dot);
    }
  self.smearActive = !snap;
}

- (void)spawnParticlesAtX:(float)px y:(float)py
{
  BOOL dust = self.cursorMode == MTL_CURSOR_PIXIEDUST;
  NSUInteger count = dust ? 12 : self.cursorMode == MTL_CURSOR_RIPPLE ? 3 : 1;
  for (NSUInteger i = 0; i < count && self.nParticles < MTL_MAX_PARTICLES; i++)
    {
      float angle = (float)i * 2.399f; /* golden angle ≈ 137.5° */
      float speed = dust ? 40.0f : 0.0f;
      MtlParticle *p = &particles[self.nParticles++];
      p->x     = px;
      p->y     = py;
      p->vx    = cosf(angle) * speed;
      p->vy    = sinf(angle) * speed;
      p->age   = 0.0f;
      p->size  = dust ? 3.0f : 2.0f;
      p->radius = 0.0f;
      p->growth = dust ? 0.0f : 120.0f * (count - i) / count;
      /* Real cursor color: a hardcoded pale tint was invisible on light
         backgrounds. */
      p->color = self.cursorColor ? self.cursorColor : 0x88C0D0;
    }
}

- (BOOL)stepBy:(float)dt
{
  BOOL active = NO;

  /* Update spring cursor (spring mode only; torpedo snaps instantly) */
  if (self.cursorMode == MTL_CURSOR_SPRING)
    {
      MtlSpring1D sx = self.springX, sy = self.springY;
      spring_update (&sx, self.curTargetX, dt);
      spring_update (&sy, self.curTargetY, dt);
      float dx = fabsf (sx.pos - self.curTargetX);
      float dy = fabsf (sy.pos - self.curTargetY);
      if (dx > 0.5f || dy > 0.5f)
        active = YES;
      else
        {
          sx = (MtlSpring1D){self.curTargetX, 0};
          sy = (MtlSpring1D){self.curTargetY, 0};
        }
      self.springX = sx;
      self.springY = sy;
    }

  if (self.cursorMode == MTL_CURSOR_SMEAR && self.smearActive)
    {
      static const float ux[4] = { 0, 1, 1, 0 }, uy[4] = { 0, 0, 1, 1 };
      BOOL moving = NO;
      for (int i = 0; i < 4; i++)
        {
          float tx = self.curTargetX + ux[i] * self.curTargetW;
          float ty = self.curTargetY + uy[i] * self.curTargetH;
          if (smearTau[i] > 0)
            {
              float k = 1.0f - expf (-dt / smearTau[i]);
              smearX[i] += (tx - smearX[i]) * k;
              smearY[i] += (ty - smearY[i]) * k;
            }
          if (fabsf (tx - smearX[i]) < 0.5f && fabsf (ty - smearY[i]) < 0.5f)
            {
              smearX[i] = tx;
              smearY[i] = ty;
            }
          else
            moving = YES;
        }
      self.smearActive = moving;
      if (moving) active = YES;
    }

  /* Age the torpedo trail so it fades out smoothly on its own.  Samples are
     pushed oldest-first at trailHead, so the head always holds the oldest one;
     retire it once it outlives MTL_TRAIL_LIFETIME. */
  if (self.cursorMode == MTL_CURSOR_TORPEDO && self.trailCount > 0)
    {
      for (NSUInteger i = 0; i < self.trailCount; i++)
        {
          NSUInteger slot = (self.trailHead + i) % MTL_TRAIL_LEN;
          trailAge[slot] += dt;
        }
      while (self.trailCount > 0
             && trailAge[self.trailHead] >= MTL_TRAIL_LIFETIME)
        {
          self.trailHead = (self.trailHead + 1) % MTL_TRAIL_LEN;
          self.trailCount--;
        }
      if (self.trailCount > 0) active = YES;
    }

  /* Update particles */
  if (self.nParticles > 0)
    {
      /* The drag is 0.92 per step at 30 steps a second.  */
      float drag = powf (0.92f, dt * 30.0f);
      NSUInteger alive = 0;
      for (NSUInteger i = 0; i < self.nParticles; i++)
        {
          MtlParticle *p = &particles[i];
          p->age += dt / 0.6f; /* 600ms lifetime */
          if (p->age >= 1.0f) continue;
          p->x  += p->vx * dt;
          p->y  += p->vy * dt;
          p->radius += p->growth * dt;
          p->vx *= drag;
          p->vy *= drag;
          p->growth *= drag;
          particles[alive++] = *p;
        }
      self.nParticles = alive;
      if (alive > 0) active = YES;
    }

  return active;
}

@end

/* -----------------------------------------------------------------------
   @implementation MtlVideoPlayer (inline video)
   ----------------------------------------------------------------------- */

@implementation MtlVideoPlayer

/* NOTE: this file is compiled without ARC; always go through the property
   setters (retain semantics), never raw ivar assignment, or the AVPlayer
   graph gets autoreleased under us. */
- (instancetype)initWithURL:(NSURL *)url rect:(NSRect)rect loop:(BOOL)loop
{
  self = [super init];
  if (!self) return nil;

  AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
  NSDictionary *attrs = @{
    (id) kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
    (id) kCVPixelBufferMetalCompatibilityKey : @YES,
  };
  self.output = [[[AVPlayerItemVideoOutput alloc]
                   initWithPixelBufferAttributes:attrs] autorelease];
  [item addOutput:self.output];

  self.player = [AVPlayer playerWithPlayerItem:item];
  self.player.actionAtItemEnd = loop ? AVPlayerActionAtItemEndNone
                                     : AVPlayerActionAtItemEndPause;
  self.endObserver = [[NSNotificationCenter defaultCenter]
    addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                object:item
                 queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) {
              (void) note;
              if (loop)
                [item seekToTime:kCMTimeZero completionHandler:nil];
              else
                self.playing = NO;
            }];

  CVMetalTextureCacheRef cache = NULL;
  CVMetalTextureCacheCreate (NULL, NULL, g_device, NULL, &cache);
  self.textureCache = cache;
  self.rect = rect;
  self.clipRect = NSZeroRect;
  self.speed = 1.0f;
  self.playing = YES;
  [self.player play];
  return self;
}

- (BOOL)isPlaying
{
  return self.player != nil && self.player.rate != 0.0f;
}

- (BOOL)hasNewFrame
{
  if (!self.output)
    return NO;
  CMTime t = [self.output itemTimeForHostTime:CACurrentMediaTime ()];
  return [self.output hasNewPixelBufferForItemTime:t];
}

/* Wrap the newest decoded pixel buffer as a Metal texture (zero copy via
   CVMetalTextureCache).  Falls back to the previous frame's texture when the
   output has nothing new, so redraws between video frames keep the picture. */
- (id<MTLTexture>)textureForNow
{
  if (!self.output || !self.textureCache) return self.currentTexture;

  CMTime t = [self.output itemTimeForHostTime:CACurrentMediaTime ()];
  if ([self.output hasNewPixelBufferForItemTime:t])
    {
      CVPixelBufferRef pb = [self.output copyPixelBufferForItemTime:t
                                                  itemTimeForDisplay:NULL];
      if (pb)
        {
          size_t w = CVPixelBufferGetWidth (pb);
          size_t h = CVPixelBufferGetHeight (pb);
          CVMetalTextureRef cvtex = NULL;
          if (CVMetalTextureCacheCreateTextureFromImage (
                NULL, self.textureCache, pb, NULL,
                MTLPixelFormatBGRA8Unorm, w, h, 0, &cvtex)
              == kCVReturnSuccess && cvtex)
            {
              /* The MTLTexture is only valid while its CV wrapper lives;
                 release the previous wrapper now that it is replaced. */
              if (self.currentCVTexture)
                CFRelease (self.currentCVTexture);
              self.currentCVTexture = cvtex;
              self.currentTexture = CVMetalTextureGetTexture (cvtex);
            }
          CVPixelBufferRelease (pb);
        }
    }
  return self.currentTexture;
}

- (void)shutdown
{
  [self.player pause];
  if (self.endObserver)
    {
      [[NSNotificationCenter defaultCenter] removeObserver:self.endObserver];
      self.endObserver = nil;
    }
  self.player = nil;
  self.output = nil;
  self.currentTexture = nil;
  if (self.currentCVTexture)
    {
      CFRelease (self.currentCVTexture);
      self.currentCVTexture = NULL;
    }
  if (self.textureCache)
    {
      CVMetalTextureCacheFlush (self.textureCache, 0);
      CFRelease (self.textureCache);
      self.textureCache = NULL;
    }
}

- (void)dealloc
{
  [self shutdown];
  [super dealloc];
}

@end

/* -----------------------------------------------------------------------
   @implementation MtlFrameData
   ----------------------------------------------------------------------- */

/* The cursor of a frame's selected window, as the cursor effects take
   it.  */
struct mtl_cursor
{
  unsigned serial;              /* incremented when the rect changes */
  int x, y, w, h;
  unsigned long color;
  BOOL hidden;                  /* nothing to show, e.g. blinked off */
  BOOL suppress;                /* the last move starts no effects */
};

/* What the compositor thread presents of a frame.  */
struct mtl_scene
{
  id<MTLTexture> staticTexture, transitionTexture;      /* retained */
  NSSize size;                  /* of the layer, in logical pixels */
  double transitionStart, transitionDuration;
  int borderWidth;
  unsigned long borderColor;
  NSRect borderRect;
  float dim;                    /* g_mtl_window_dim */
  unsigned long dimColor;       /* of the overlay */
  NSRect dimRect, litRect;
  NSRect flashRect;             /* see the flashRect property */
  double flashStart, flashDuration;
  float flashOpacity;
  unsigned long flashColor;     /* the frame's foreground color */
  struct mtl_cursor cursor;
  double interval;              /* least time between animation frames */
  double latencyInput, latencyDraw;     /* see struct mtl_latency_sample */
};

@interface MtlFrameData ()
- (void)publish;
- (void)commitAndPublish:(BOOL)publish;
- (void)invalidate;
- (void)noteCursorX:(int)x y:(int)y width:(int)w height:(int)h
              color:(unsigned long)color;
- (BOOL)transitionActive;
- (double)due;
- (BOOL)changedAt:(double)now;
- (void)postponeUntil:(double)time;
- (void)presentOn:(id<CAMetalDrawable>)drawable at:(double)now;
- (void)openRenderEncoderClear:(BOOL)clear;
- (void)scrollRunFrom:(int)fromY to:(int)toY x:(int)x width:(int)w height:(int)h;
- (void)shiftGlyphsX:(int)x y:(int)y width:(int)w height:(int)h by:(int)shift;
- (void)drawFringeBits:(unsigned short *)bits dh:(int)dh bw:(int)bw
                    wd:(int)wd h:(int)h
                   atX:(int)x y:(int)y color:(unsigned long)color;
- (void)drawStipple:(id<MTLTexture>)tex rect:(NSRect)rect
              color:(unsigned long)color;
- (void)applyClipRect:(NSRect)r;
- (void)clearClipRect;
- (void)applyScissorNow;
@end

static void mtl_fill_rect_alpha_enc (id<MTLRenderCommandEncoder>, float,
                                     float, float, float, unsigned long,
                                     float, float, float);
static void mtl_fill_rect_enc (id<MTLRenderCommandEncoder>, float, float,
                               float, float, unsigned long, float, float);

@implementation MtlFrameData
{
  /* Used by the main thread only.  */

  /* Latency log: end of the oldest render cycle not published yet, and
     the input event charged to it.  */
  double latencyDraw, latencyInput;

  /* The cursor as redisplay left it.  */
  struct mtl_cursor cursor;

  /* Guarded by mtl_comp_mutex, like the animator and the video
     player.  */

  struct mtl_scene scene;       /* as published last */
  BOOL dead;                    /* the frame was deleted */
  BOOL dirty;                   /* the scene was not presented yet */
  BOOL effects;                 /* cursor effects are in flight */
  BOOL fading;                  /* the last present showed the cross-fade */
  BOOL flashing;                /* the last present showed a window flash */

  /* The scene was published without new drawing since the last
     present.  */
  BOOL requested;

  /* When the main thread committed drawing without publishing it, or 0.
     The scene does not go with the static texture until the next
     publish.  */
  double held;

  double wake;                  /* no present before this time */
  double stepped;               /* when the animator advanced last */
  unsigned cursorSerial;        /* of the cursor the animator has */

  /* Serial and time of the last present queued, and the serial of the
     last one reported to have reached the screen.  */
  uint64_t presentSerial, presentedSerial;
  double presentTime;
}

/* May run on any thread, after -invalidate.  */
- (void)dealloc
{
  self.uniformBuffer = nil;
  self.staticTexture = nil;
  self.scratchTexture = nil;
  self.transitionTexture = nil;
  self.animator = nil;
  self.videoPlayer = nil;
  [scene.staticTexture release];
  [scene.transitionTexture release];
  [super dealloc];
}

/* The frame is being deleted: stop presenting it, and give up what the
   main thread is to release.  */
- (void)invalidate
{
  if (g_batch_fd == self)
    {
      g_batch_verts = 0;
      g_batch_fd = nil;
    }
  [self.encoder endEncoding];
  self.encoder = nil;
  self.cmdBuf = nil;
  self.emacsFrame = NULL;
  [NSObject cancelPreviousPerformRequestsWithTarget:self];

  pthread_mutex_lock (&mtl_comp_mutex);
  dead = YES;
  [self.videoPlayer shutdown];
  self.videoPlayer = nil;
  self.metalLayer = nil;
  [mtl_comp_frames removeObject:self];
  pthread_mutex_unlock (&mtl_comp_mutex);
}

/* Clip subsequent draws to R (logical pixels), like the NS backend's
   ns_focus clipping with get_glyph_string_clip_rect.  This is what keeps
   a filled-box cursor on a tall row (e.g. an image line) at the size of
   the character cell instead of the whole row, and stops overhangs from
   bleeding outside the window area.  Only records state: batched quads
   are clamped against it on the CPU at queue time (mtl_batch_append),
   and the non-batched primitives apply it as a real scissor right
   before their draw (applyScissorNow).  */
- (void)applyClipRect:(NSRect)r
{
  g_clip_on = YES;
  g_clip_rect = r;
}

- (void)clearClipRect
{
  g_clip_on = NO;
}

/* Apply the recorded clip as the encoder's scissor, in physical pixels.
   Called by the non-batched primitives (images, fringe bitmaps, color
   glyphs) right before they draw.  */
- (void)applyScissorNow
{
  if (!self.encoder || !self.staticTexture) return;
  long tw = (long) self.staticTexture.width;
  long th = (long) self.staticTexture.height;
  if (!g_clip_on)
    {
      MTLScissorRect sc = { 0, 0, (NSUInteger) tw, (NSUInteger) th };
      [self.encoder setScissorRect:sc];
      return;
    }
  NSRect r = g_clip_rect;
  CGSize dsz = self.metalLayer.drawableSize;
  NSSize lsz = self.metalLayer.frame.size;
  double scx = lsz.width  > 0 ? dsz.width  / lsz.width  : 1.0;
  double scy = lsz.height > 0 ? dsz.height / lsz.height : 1.0;
  long x0 = lround (NSMinX (r) * scx), y0 = lround (NSMinY (r) * scy);
  long x1 = lround (NSMaxX (r) * scx), y1 = lround (NSMaxY (r) * scy);
  if (x0 < 0) x0 = 0;
  if (y0 < 0) y0 = 0;
  if (x1 > tw) x1 = tw;
  if (y1 > th) y1 = th;
  if (x1 <= x0 || y1 <= y0)
    { x0 = tw - 1; y0 = th - 1; x1 = tw; y1 = th; }  /* effectively clip out */
  MTLScissorRect sc = { (NSUInteger) x0, (NSUInteger) y0,
                        (NSUInteger) (x1 - x0), (NSUInteger) (y1 - y0) };
  [self.encoder setScissorRect:sc];
}

/* Open a render command encoder targeting the static texture.  CLEAR wipes it to
   the frame background (only for a fresh/resized texture); otherwise LOAD
   preserves the previous content (Emacs redraws just the dirty regions).
   Factored out so beginFrame and scrollRunFrom: can both reopen the encoder. */
- (void)openRenderEncoderClear:(BOOL)clear
{
  struct frame *f = self.emacsFrame;
  unsigned long bg = f ? ns_color_to_pixel (FRAME_BACKGROUND_COLOR (f)) : 0xFFFFFF;
  float r, g, b;
  unpack_color (bg, &r, &g, &b);

  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture     = self.staticTexture;
  rpd.colorAttachments[0].loadAction  = clear ? MTLLoadActionClear : MTLLoadActionLoad;
  double a = f ? mtl_background_alpha (f, GFX_BG_DEFAULT) : 1.0;
  rpd.colorAttachments[0].clearColor  = MTLClearColorMake (r * a, g * a, b * a, a);
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

  self.encoder = [self.cmdBuf renderCommandEncoderWithDescriptor:rpd];
  [self.encoder setVertexBuffer:self.uniformBuffer offset:0 atIndex:1];
  [self.encoder setFragmentBuffer:self.uniformBuffer offset:0 atIndex:1];
}

/* RIF scroll_run: move a block of already-rendered pixels inside the static
   texture (from y -> to y, full width of the run).  Coordinates come in as
   Emacs logical pixels; the texture is physical, so scale by the backing factor.
   Bounce the region through scratchTexture: a copy within one texture is only
   safe if source and destination share no 8-pixel row block, because the GPU
   rewrites whole blocks.  */
- (void)scrollRunFrom:(int)fromY to:(int)toY x:(int)x width:(int)w height:(int)h
{
  if (!self.staticTexture || !self.scratchTexture || w <= 0 || h <= 0) return;

  CGSize dsz = self.metalLayer.drawableSize;
  NSSize lsz = self.metalLayer.frame.size;
  double scx = lsz.width  > 0 ? dsz.width  / lsz.width  : 1.0;
  double scy = lsz.height > 0 ? dsz.height / lsz.height : 1.0;

  long px = lround (x * scx), pw = lround (w * scx);
  long pfrom = lround (fromY * scy), pto = lround (toY * scy), ph = lround (h * scy);
  long tw = (long) self.staticTexture.width, tht = (long) self.staticTexture.height;

  if (px < 0) px = 0;
  if (pfrom < 0 || pto < 0) return;
  if (px >= tw || pfrom >= tht || pto >= tht) return;
  if (px + pw > tw)  pw = tw - px;
  if (pfrom + ph > tht) ph = tht - pfrom;
  if (pto + ph > tht)   ph = tht - pto;
  if (pw <= 0 || ph <= 0) return;

  /* The copy must run after the draws already recorded this frame.  Flush
     the queued quads, end the render encoder, do the blit on the same
     command buffer (Metal's hazard tracking orders it after the render
     writes), then reopen the encoder with LOAD so subsequent
     draw_glyph_string calls land on top of the moved pixels. */
  mtl_flush_batch ();
  BOOL hadEncoder = (self.encoder != nil);
  if (self.encoder) { [self.encoder endEncoding]; self.encoder = nil; }
  if (!self.cmdBuf) self.cmdBuf = [g_queue commandBuffer];

  id<MTLBlitCommandEncoder> blit = [self.cmdBuf blitCommandEncoder];
  [blit copyFromTexture:self.staticTexture sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake ((NSUInteger) px, (NSUInteger) pfrom, 0)
             sourceSize:MTLSizeMake ((NSUInteger) pw, (NSUInteger) ph, 1)
              toTexture:self.scratchTexture destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake (0, 0, 0)];
  [blit copyFromTexture:self.scratchTexture sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake (0, 0, 0)
             sourceSize:MTLSizeMake ((NSUInteger) pw, (NSUInteger) ph, 1)
              toTexture:self.staticTexture destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake ((NSUInteger) px, (NSUInteger) pto, 0)];
  [blit endEncoding];

  if (hadEncoder)
    [self openRenderEncoderClear:NO];
  else
    [self commitAndPublish:NO];
}

/* shift_glyphs_for_insert: move an area horizontally by SHIFT logical
   pixels (insert/delete-char optimization: shift the rest of the line instead
   of redrawing it).  Mirrors ns_shift_glyphs_for_insert; same scratch-texture
   bounce and encoder handling as scrollRunFrom: since src and dst overlap. */
- (void)shiftGlyphsX:(int)x y:(int)y width:(int)w height:(int)h by:(int)shift
{
  if (!self.staticTexture || !self.scratchTexture
      || w <= 0 || h <= 0 || shift == 0)
    return;

  CGSize dsz = self.metalLayer.drawableSize;
  NSSize lsz = self.metalLayer.frame.size;
  double scx = lsz.width  > 0 ? dsz.width  / lsz.width  : 1.0;
  double scy = lsz.height > 0 ? dsz.height / lsz.height : 1.0;

  long px  = lround (x * scx), pw = lround (w * scx);
  long py  = lround (y * scy), ph = lround (h * scy);
  long pto = lround ((x + shift) * scx);
  long tw  = (long) self.staticTexture.width;
  long tht = (long) self.staticTexture.height;

  if (px < 0 || py < 0 || pto < 0) return;
  if (px >= tw || py >= tht || pto >= tw) return;
  if (px + pw > tw)  pw = tw - px;
  if (pto + pw > tw) pw = tw - pto;
  if (py + ph > tht) ph = tht - py;
  if (pw <= 0 || ph <= 0) return;

  mtl_flush_batch ();          /* queued quads draw before the move */
  BOOL hadEncoder = (self.encoder != nil);
  if (self.encoder) { [self.encoder endEncoding]; self.encoder = nil; }
  if (!self.cmdBuf) self.cmdBuf = [g_queue commandBuffer];

  id<MTLBlitCommandEncoder> blit = [self.cmdBuf blitCommandEncoder];
  [blit copyFromTexture:self.staticTexture sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake ((NSUInteger) px, (NSUInteger) py, 0)
             sourceSize:MTLSizeMake ((NSUInteger) pw, (NSUInteger) ph, 1)
              toTexture:self.scratchTexture destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake (0, 0, 0)];
  [blit copyFromTexture:self.scratchTexture sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake (0, 0, 0)
             sourceSize:MTLSizeMake ((NSUInteger) pw, (NSUInteger) ph, 1)
              toTexture:self.staticTexture destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake ((NSUInteger) pto, (NSUInteger) py, 0)];
  [blit endEncoding];

  if (hadEncoder)
    [self openRenderEncoderClear:NO];
  else
    [self commitAndPublish:NO];
}

- (void)beginFrame
{
  CGSize dsz = self.metalLayer.drawableSize;

  /* Start the cycle with an empty batch; endFrame drains it.  */
  g_batch_verts = 0;
  g_batch_fd = nil;
  g_clip_on = NO;

  /* Track the backing scale so the glyph atlas is baked at physical resolution.
     If it changes (window moved to a different-DPI monitor), drop the atlas so
     glyphs re-rasterize at the new scale. */
  NSSize fsz = self.metalLayer.frame.size;
  CGFloat scale = fsz.width > 0 ? dsz.width / fsz.width : 1.0;
  if (scale > 0 && fabs (scale - g_atlas_scale) > 0.01)
    {
      g_atlas_scale  = scale;
      if (g_atlas_stats.rasterized > 0)
        g_atlas_stats.rescales++;
      mtl_atlas_reset ();
    }

  /* Ensure staticTexture exists and matches drawable size.
     A redisplay pass can have several update_begin/end cycles, each of
     which draws only what changed, so clear the texture only when it is
     (re)created.  */
  NSUInteger tw = (NSUInteger)dsz.width, th = (NSUInteger)dsz.height;
  BOOL needsClear = NO;
  if (!self.staticTexture
      || self.staticTexture.width != tw
      || self.staticTexture.height != th)
    {
      MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:tw height:th mipmapped:NO];
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      td.storageMode = MTLStorageModePrivate;
      id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
      self.staticTexture = tex;
      [tex release];
      tex = [g_device newTextureWithDescriptor:td];
      self.scratchTexture = tex;
      [tex release];
      needsClear = YES;  /* New or resized texture: clear to background color */
    }

  NSSize sz = self.metalLayer.frame.size;
  MtlUniforms *u = (MtlUniforms *)[self.uniformBuffer contents];
  u->screen_width  = (float)sz.width;
  u->screen_height = (float)sz.height;

  mtl_sync_translucency (self);

  self.cmdBuf = [g_queue commandBuffer];
  [self openRenderEncoderClear:needsClear];
}

/* Emit the queued quads (see g_batch) as a single draw call.  The quads
   were clipped on the CPU when queued, so the draw runs under a
   full-frame scissor; the non-batched primitives re-apply the recorded
   clip themselves (applyScissorNow).  Small batches ride in the command
   buffer via setVertexBytes; larger ones get a one-shot shared buffer
   the encoder keeps alive until execution.  */
static void
mtl_flush_batch (void)
{
  MtlFrameData *fd = g_batch_fd;
  if (g_batch_verts == 0 || !fd) return;
  if (!fd.encoder || !g_glyph_pipeline) { g_batch_verts = 0; return; }
  MTLScissorRect sc = { 0, 0, fd.staticTexture.width,
                        fd.staticTexture.height };
  [fd.encoder setScissorRect:sc];
  [fd.encoder setRenderPipelineState:g_glyph_pipeline];
  NSUInteger len = (NSUInteger) g_batch_verts * sizeof (MtlGlyphVertex);
  if (len <= 4096)              /* Metal's setVertexBytes ceiling */
    [fd.encoder setVertexBytes:g_batch length:len atIndex:0];
  else
    {
      id<MTLBuffer> vb =
        [g_device newBufferWithBytes:g_batch length:len
                             options:MTLResourceStorageModeShared];
      [fd.encoder setVertexBuffer:vb offset:0 atIndex:0];
      [vb release];             /* the encoder retains it until execution */
    }
  [fd.encoder setVertexBuffer:fd.uniformBuffer offset:0 atIndex:1];
  [fd.encoder setFragmentTexture:g_atlas atIndex:0];
  [fd.encoder setFragmentSamplerState:g_sampler atIndex:0];
  [fd.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0
                 vertexCount:(NSUInteger) g_batch_verts];
  g_batch_verts = 0;
}

/* Queue one textured quad (logical pixel coords) into the shared batch,
   clamping it on the CPU against FD's recorded clip rect (the same
   logical bounds the scissor would have used) with the texture
   coordinates adjusted proportionally.  Clipping at queue time is what
   lets the batch survive clip changes and cross glyph strings.  */
static void
mtl_batch_append (MtlFrameData *fd, float x0, float y0, float x1, float y1,
                  float u0, float v0, float u1, float v1,
                  float r, float g, float b, float a)
{
  if (x0 >= x1 || y0 >= y1)
    return;                     /* degenerate quad: nothing to draw */

  if (g_batch_fd && g_batch_fd != fd)
    mtl_flush_batch ();
  g_batch_fd = fd;

  if (g_clip_on)
    {
      NSRect c = g_clip_rect;
      float cx0 = (float) NSMinX (c), cy0 = (float) NSMinY (c);
      float cx1 = (float) NSMaxX (c), cy1 = (float) NSMaxY (c);
      if (cx1 <= cx0 || cy1 <= cy0)
        return;                 /* clipped out entirely */
      if (x0 >= cx1 || x1 <= cx0 || y0 >= cy1 || y1 <= cy0)
        return;
      float du = (u1 - u0) / (x1 - x0), dv = (v1 - v0) / (y1 - y0);
      if (x0 < cx0) { u0 += du * (cx0 - x0); x0 = cx0; }
      if (x1 > cx1) { u1 -= du * (x1 - cx1); x1 = cx1; }
      if (y0 < cy0) { v0 += dv * (cy0 - y0); y0 = cy0; }
      if (y1 > cy1) { v1 -= dv * (y1 - cy1); y1 = cy1; }
    }

  if (g_batch_verts + 6 > g_batch_cap)
    {
      int cap = g_batch_cap ? g_batch_cap * 2 : 4096;
      MtlGlyphVertex *p =
        realloc (g_batch, (size_t) cap * sizeof (MtlGlyphVertex));
      if (!p) { mtl_flush_batch (); return; }
      g_batch = p;
      g_batch_cap = cap;
    }

  MtlGlyphVertex quad[6] = {
    {x0,y0, u0,v0, r,g,b,a}, {x1,y0, u1,v0, r,g,b,a},
    {x0,y1, u0,v1, r,g,b,a}, {x1,y0, u1,v0, r,g,b,a},
    {x1,y1, u1,v1, r,g,b,a}, {x0,y1, u0,v1, r,g,b,a},
  };
  memcpy (g_batch + g_batch_verts, quad, sizeof quad);
  g_batch_verts += 6;
}

- (void)fillRect:(NSRect)rect color:(unsigned long)color
{
  if (!self.encoder || !g_glyph_pipeline) return;
  /* A solid rect is a quad sampling the atlas' white block, so it joins
     the glyph batch with no pipeline switch and no flush.  */
  float r, g, b;
  unpack_color (color, &r, &g, &b);
  mtl_batch_append (self,
                    (float) NSMinX (rect), (float) NSMinY (rect),
                    (float) NSMaxX (rect), (float) NSMaxY (rect),
                    MTL_WHITE_U, MTL_WHITE_V, MTL_WHITE_U, MTL_WHITE_V,
                    r, g, b, GFX_COLOR_OPACITY (color));
}

- (void)drawGlyph:(MtlGlyphCacheEntry *)ge
               at:(CGPoint)origin
            color:(unsigned long)fgcolor
{
  if (!self.encoder || !g_glyph_pipeline || !ge || ge->width == 0) return;

  float fr, fg, fb;
  unpack_color (fgcolor, &fr, &fg, &fb);

  /* The atlas glyph is baked at physical resolution (g_atlas_scale); the draw
     site works in logical pixels, so divide the physical metrics back down.  The
     quad ends up logical-sized but textured from a high-res glyph, which maps
     ~1:1 onto the physical static texture and stays crisp on Retina. */
  CGFloat s = g_atlas_scale;
  float x0 = (float)(origin.x - ge->bearing_x / s);
  float y0 = (float)(origin.y - ge->bearing_y / s);

  mtl_batch_append (self, x0, y0,
                    (float) (x0 + ge->width / s),
                    (float) (y0 + ge->height / s),
                    (float) ge->atlas_x / MTL_ATLAS_WIDTH,
                    (float) ge->atlas_y / MTL_ATLAS_HEIGHT,
                    (float) (ge->atlas_x + ge->width) / MTL_ATLAS_WIDTH,
                    (float) (ge->atlas_y + ge->height) / MTL_ATLAS_HEIGHT,
                    fr, fg, fb, 1);
}

/* Rasterize a fringe bitmap (rows of bits, MSB-first like the X backend's
   XCreatePixmapFromBitmapData) into an R8 coverage texture and draw it as
   a colored quad.  Reuses the glyph pipeline (coverage * color).
   bits[dh+r] is row r; the visible window is [dh, dh+h).  The textures
   are cached by an FNV-1a hash of the visible rows plus the box size: a
   fringe indicator redraws with the same handful of patterns over and
   over, the coverage is color-independent (the color rides on the
   vertices), and a cached texture is immutable after creation so reusing
   it across queued draws is safe (only mutation would be a hazard).  */
- (void)drawFringeBits:(unsigned short *)bits dh:(int)dh bw:(int)bw
                    wd:(int)wd h:(int)h
                   atX:(int)x y:(int)y color:(unsigned long)color
{
  if (!self.encoder || !g_glyph_pipeline || !bits || wd <= 0 || h <= 0) return;
  if (wd > 32) wd = 32;
  if (bw < wd) bw = wd;

  mtl_flush_batch ();          /* binds its own texture; drain quads first */
  [self applyScissorNow];      /* non-batched: needs the real scissor */

  unsigned long long hash = 1469598103934665603ULL;
  for (int r = 0; r < h; r++)
    {
      hash ^= (unsigned long long) bits[dh + r];
      hash *= 1099511628211ULL;
    }
  hash ^= ((unsigned long long) bw << 40)
    ^ ((unsigned long long) wd << 20) ^ (unsigned long long) h;

#define MTL_BITMAP_CAP 64
  static struct { unsigned long long hash; id<MTLTexture> tex; }
    cache[MTL_BITMAP_CAP];
  static int cache_next;
  id<MTLTexture> tex = nil;
  for (int i = 0; i < MTL_BITMAP_CAP; i++)
    if (cache[i].tex && cache[i].hash == hash)
      { tex = cache[i].tex; break; }
  if (!tex)
    {
      MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                           width:(NSUInteger) wd
                                                          height:(NSUInteger) h mipmapped:NO];
      td.usage = MTLTextureUsageShaderRead;
      td.storageMode = MTLStorageModeShared;
      tex = [g_device newTextureWithDescriptor:td];

      uint8_t *buf = (uint8_t *) calloc ((size_t) wd * (size_t) h, 1);
      for (int r = 0; r < h; r++)
        {
          unsigned short row = bits[dh + r];
          for (int c = 0; c < wd; c++)
            /* MSB-first within the bitmap's TRUE width: when the fringe is
               narrower than the bitmap, this shows its left-aligned part
               (the native backends clip the full bitmap the same way). */
            if ((row >> (bw - 1 - c)) & 1)
              buf[r * wd + c] = 0xFF;
        }
      [tex replaceRegion:MTLRegionMake2D (0, 0, (NSUInteger) wd, (NSUInteger) h)
             mipmapLevel:0 withBytes:buf bytesPerRow:(NSUInteger) wd];
      free (buf);

      /* MRC: the cache owns one reference (from newTexture...); evicting
         releases it (any in-flight command buffer holds its own).  */
      if (cache[cache_next].tex)
        [cache[cache_next].tex release];
      cache[cache_next].hash = hash;
      cache[cache_next].tex = tex;
      cache_next = (cache_next + 1) % MTL_BITMAP_CAP;
    }

  float fr, fg, fb;
  unpack_color (color, &fr, &fg, &fb);
  float x0 = x, y0 = y, x1 = x + wd, y1 = y + h;
  MtlGlyphVertex v[6] = {
    {x0,y0, 0,0, fr,fg,fb,1}, {x1,y0, 1,0, fr,fg,fb,1}, {x0,y1, 0,1, fr,fg,fb,1},
    {x1,y0, 1,0, fr,fg,fb,1}, {x1,y1, 1,1, fr,fg,fb,1}, {x0,y1, 0,1, fr,fg,fb,1},
  };
  [self.encoder setRenderPipelineState:g_glyph_pipeline];
  [self.encoder setVertexBytes:v length:sizeof(v) atIndex:0];
  [self.encoder setVertexBuffer:self.uniformBuffer offset:0 atIndex:1];
  [self.encoder setFragmentTexture:tex atIndex:0];
  [self.encoder setFragmentSamplerState:g_nearest_sampler atIndex:0];
  [self.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

/* Tile TEX, the R8 coverage of a face stipple (mtl_stipple_texture),
   over RECT in COLOR.  The texture coordinates are frame pixels divided
   by the tile size, so with the repeating nearest sampler each bit
   covers one logical pixel with sharp edges (NS smooths them at a
   backing scale above 1), and the pattern is anchored to the frame's
   origin, as on X and NS.  */
- (void)drawStipple:(id<MTLTexture>)tex rect:(NSRect)rect
              color:(unsigned long)color
{
  if (!self.encoder || !g_glyph_pipeline || !tex
      || NSWidth (rect) <= 0 || NSHeight (rect) <= 0)
    return;

  mtl_flush_batch ();          /* keep it above the queued background */
  [self applyScissorNow];      /* non-batched: needs the real scissor */

  float tw = (float) tex.width, th = (float) tex.height;
  float x0 = (float) NSMinX (rect), y0 = (float) NSMinY (rect);
  float x1 = (float) NSMaxX (rect), y1 = (float) NSMaxY (rect);
  float u0 = x0 / tw, v0 = y0 / th, u1 = x1 / tw, v1 = y1 / th;
  float fr, fg, fb;
  unpack_color (color, &fr, &fg, &fb);
  MtlGlyphVertex v[6] = {
    {x0,y0, u0,v0, fr,fg,fb,1}, {x1,y0, u1,v0, fr,fg,fb,1}, {x0,y1, u0,v1, fr,fg,fb,1},
    {x1,y0, u1,v0, fr,fg,fb,1}, {x1,y1, u1,v1, fr,fg,fb,1}, {x0,y1, u0,v1, fr,fg,fb,1},
  };
  [self.encoder setRenderPipelineState:g_glyph_pipeline];
  [self.encoder setVertexBytes:v length:sizeof(v) atIndex:0];
  [self.encoder setVertexBuffer:self.uniformBuffer offset:0 atIndex:1];
  [self.encoder setFragmentTexture:tex atIndex:0];
  [self.encoder setFragmentSamplerState:g_repeat_sampler atIndex:0];
  [self.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

- (void)endFrame
{
  [self endFramePresent:YES];
}

/* End the render cycle.  With PRESENT, show its drawing; else keep it
   back (needsPresent), so that a sequence of immediate draws
   (clear_mouse_face + show_mouse_face) shows in one present made by
   flush_display or -presentHeld instead of flickering through each
   step.  */
- (void)endFramePresent:(BOOL)present
{
  if (!self.encoder) return;
  mtl_flush_batch ();          /* drain any quads left from the last string */
  g_batch_fd = nil;            /* the batch no longer targets this frame */
  [self.encoder endEncoding];
  self.encoder = nil;

  if (atomic_load (&mtl_latency_on))
    {
      if (latencyDraw == 0)
        latencyDraw = CACurrentMediaTime ();
      if (latencyInput == 0)
        latencyInput = mtl_latency_take_input ();
    }

  [self commitAndPublish:present];
}

/* Commit the drawing recorded in cmdBuf, and publish the result if
   PUBLISH.  Both happen under the compositor lock, so that a present
   shows either the previous scene with the previous drawing or the new
   scene with the new one.  */
- (void)commitAndPublish:(BOOL)publish
{
  pthread_mutex_lock (&mtl_comp_mutex);
  [self.cmdBuf commit];
  self.cmdBuf = nil;
  if (publish)
    [self publish];
  else
    {
      if (held == 0)
        held = CACurrentMediaTime ();
      self.needsPresent = YES;
    }
  pthread_mutex_unlock (&mtl_comp_mutex);
}

static void
mtl_set_texture (id<MTLTexture> *slot, id<MTLTexture> texture)
{
  if (*slot == texture)
    return;
  [*slot release];
  *slot = [texture retain];
}

/* Hand the frame as it is now to the compositor thread to present.
   Main thread, with the compositor lock held and all drawing
   committed.  */
- (void)publish
{
  if (self.transitionTexture
      && (CACurrentMediaTime ()
          >= self.transitionStart + self.transitionDuration))
    self.transitionTexture = nil;

  mtl_set_texture (&scene.staticTexture, self.staticTexture);
  mtl_set_texture (&scene.transitionTexture, self.transitionTexture);
  scene.size = self.metalLayer.frame.size;
  scene.transitionStart = self.transitionStart;
  scene.transitionDuration = self.transitionDuration;
  scene.borderWidth = self.borderWidth;
  scene.borderColor = self.borderColor;
  scene.borderRect = self.borderRect;
  scene.dim = g_mtl_window_dim;
  scene.dimColor = (g_mtl_window_dim_color >= 0
                    ? (unsigned long) g_mtl_window_dim_color
                    : self.emacsFrame
                    ? ns_color_to_pixel (FRAME_BACKGROUND_COLOR
                                         (self.emacsFrame))
                    : 0);
  scene.dimRect = self.dimRect;
  scene.litRect = self.litRect;
  scene.flashRect = self.flashRect;
  scene.flashStart = self.flashStart;
  scene.flashDuration = self.flashDuration;
  scene.flashOpacity = self.flashOpacity;
  scene.flashColor = (self.flashDuration > 0 && self.emacsFrame
                      ? ns_color_to_pixel (FRAME_FOREGROUND_COLOR
                                           (self.emacsFrame))
                      : 0);
  scene.cursor = cursor;

  NSInteger fps = 0;
  if (self.emacsFrame)
    if (@available (macOS 12.0, *))
      fps = FRAME_NS_VIEW (self.emacsFrame).window.screen
              .maximumFramesPerSecond;
  scene.interval = 1.0 / (fps > 0 ? fps : 60);

  if (scene.latencyDraw == 0)
    scene.latencyDraw = latencyDraw;
  if (scene.latencyInput == 0)
    scene.latencyInput = latencyInput;
  latencyDraw = latencyInput = 0;

  self.needsPresent = NO;
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector (presentHeld)
                                             object:nil];
  held = 0;
  dirty = YES;
  wake = 0;
  pthread_cond_signal (&mtl_comp_cond);
}

- (void)requestPresent
{
  if (self.encoder)
    return;
  pthread_mutex_lock (&mtl_comp_mutex);
  if (!self.needsPresent)
    requested = YES;
  [self publish];
  pthread_mutex_unlock (&mtl_comp_mutex);
}

/* Present drawing that was kept back.  Events can be read in the middle
   of redisplay, when the frame may be half drawn.  */
- (void)presentHeld
{
  if (redisplaying_p)
    [self performSelector:_cmd withObject:nil afterDelay:0.01];
  else
    gfx_present_held (self.emacsFrame);
}

/* Take the cursor of the selected window to be the W x H rect at X, Y in
   COLOR, or to show nothing if W or H is not positive.  */
- (void)noteCursorX:(int)x y:(int)y width:(int)w height:(int)h
              color:(unsigned long)color
{
  struct mtl_cursor c = cursor;
  if (w <= 0 || h <= 0)
    c.hidden = YES;
  else
    {
      /* Blinked off, the cursor can still have a rect: the one of the
         window's blink-off cursor type.  */
      struct frame *f = self.emacsFrame;
      c.hidden = f && XWINDOW (f->selected_window)->cursor_off_p;
      /* The top byte marks the color as set, so that black (0) is not
         taken for no color.  */
      c.color = color | 0xFF000000;
      if (x != c.x || y != c.y || w != c.w || h != c.h)
        {
          c.x = x;
          c.y = y;
          c.w = w;
          c.h = h;
          c.suppress = g_mtl_cursor_suppress_effects;
          c.serial++;
        }
    }
  if (c.serial == cursor.serial && c.hidden == cursor.hidden
      && c.color == cursor.color)
    return;
  cursor = c;
  /* Outside a render cycle, as when a focus change redraws the
     cursor, nothing else publishes the change.  */
  [self requestPresent];
}

/* Return whether the cross-fade is running or its last present has not
   been replaced by one without it.  */
- (BOOL)transitionActive
{
  pthread_mutex_lock (&mtl_comp_mutex);
  BOOL active = fading
    || (self.transitionTexture
        && (CACurrentMediaTime ()
            < self.transitionStart + self.transitionDuration));
  pthread_mutex_unlock (&mtl_comp_mutex);
  return active;
}

/* The methods below run on the compositor thread, with the compositor
   lock held.  */

/* Return when the frame wants its next present, INFINITY for not before
   something changes.  */
- (double)due
{
  if (dead || !scene.staticTexture
      || !(dirty || effects || fading || flashing
           || self.videoPlayer.playing
           || wake < self.videoPlayer.settleUntil))
    return INFINITY;
  double t = wake;
  if (held > 0)
    t = MAX (t, held + MTL_HOLD_STALE);
  if (presentSerial - presentedSerial >= MTL_PRESENTS_QUEUED)
    t = MAX (t, presentTime + MTL_PRESENT_STALE);
  return t;
}

/* Return whether a present at NOW would differ from the last one.  If
   not, look again one animation frame later.  */
- (BOOL)changedAt:(double)now
{
  if (dirty || effects || fading || flashing
      || [self.videoPlayer hasNewFrame])
    return YES;
  wake = now + scene.interval;
  return NO;
}

- (void)postponeUntil:(double)time
{
  wake = time;
}

/* Advance the cursor effects to NOW, draw the scene with its overlays to
   DRAWABLE and present it.  */
- (void)presentOn:(id<CAMetalDrawable>)drawable at:(double)now
{
  NSSize sz = scene.size;

  /* What made the frame due, for the latency log.  */
  unsigned why = ((requested ? MTL_PRESENT_REQUEST : 0)
                  | (effects ? MTL_PRESENT_EFFECT : 0)
                  | (fading || flashing ? MTL_PRESENT_FADE : 0)
                  | ([self.videoPlayer hasNewFrame] ? MTL_PRESENT_VIDEO : 0));
  requested = NO;

  MTL_SEQ ("PRESENT layer=%.0fx%.0f drawable=%lux%lu static=%lux%lu",
           sz.width, sz.height,
           (unsigned long) drawable.texture.width,
           (unsigned long) drawable.texture.height,
           (unsigned long) scene.staticTexture.width,
           (unsigned long) scene.staticTexture.height);

  /* Without the animation overlay (cursor effects, trail, particles),
     the cursor lives in the static texture (drawn by
     gfx_draw_window_cursor).  */
  MtlAnimator *anim = g_mtl_animations_enabled ? self.animator : nil;
  if (anim)
    {
      anim.cursorHidden = scene.cursor.hidden;
      anim.cursorColor = scene.cursor.color;
      if (cursorSerial != scene.cursor.serial)
        {
          cursorSerial = scene.cursor.serial;
          anim.suppressEffects = scene.cursor.suppress;
          [anim setCursorX:scene.cursor.x y:scene.cursor.y
                     width:scene.cursor.w height:scene.cursor.h];
        }
      /* Effects that start with this present show their first step.  */
      float dt = effects ? (float) MIN (now - stepped, 0.1) : 0;
      effects = [anim stepBy:dt];
    }
  else
    effects = NO;
  stepped = now;

  id<MTLCommandBuffer> cmd = [g_queue commandBuffer];

  uint64_t serial = ++presentSerial;
  presentTime = now;
  struct mtl_latency_sample sample
    = { scene.latencyInput, scene.latencyDraw, now, 0, why };
  scene.latencyInput = scene.latencyDraw = 0;
  if (@available (macOS 10.15.4, *))
    {
      /* With the latency log on, the sample is stored once the
         drawable was presented and the command buffer has completed,
         in whichever order.  */
      struct mtl_latency_pending *pending
        = atomic_load (&mtl_latency_on) ? calloc (1, sizeof *pending) : NULL;
      if (pending)
        {
          pending->sample = sample;
          [cmd addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            if (buffer.status == MTLCommandBufferStatusCompleted)
              {
                pending->sample.gpu_start = buffer.GPUStartTime;
                pending->sample.gpu_end = buffer.GPUEndTime;
              }
            mtl_latency_finish (pending);
          }];
        }
      [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        if (pending)
          {
            pending->sample.presented = d.presentedTime;
            mtl_latency_finish (pending);
          }
        dispatch_async (dispatch_get_global_queue
                        (QOS_CLASS_USER_INTERACTIVE, 0), ^{
          pthread_mutex_lock (&mtl_comp_mutex);
          if (presentedSerial < serial)
            presentedSerial = serial;
          pthread_cond_signal (&mtl_comp_cond);
          pthread_mutex_unlock (&mtl_comp_mutex);
        });
      }];
    }
  else
    presentedSerial = serial;

  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture    = drawable.texture;
  rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

  id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
  MtlUniforms uniforms = { (float) sz.width, (float) sz.height };
  [enc setVertexBytes:&uniforms length:sizeof uniforms atIndex:1];
  [enc setFragmentBytes:&uniforms length:sizeof uniforms atIndex:1];

  /* 1. Blit static Emacs content */
  {
    typedef struct { float x, y, u, v; } BlitVert;
    BlitVert verts[6] = {
      {-1,-1,0,1},{1,-1,1,1},{-1,1,0,0},
      {1,-1,1,1},{1,1,1,0},{-1,1,0,0},
    };
    /* Use nearest sampler for pixel-perfect blit (no blur on text) */
    [enc setRenderPipelineState:g_blit_pipeline];
    [enc setVertexBytes:verts length:sizeof(verts) atIndex:0];
    [enc setFragmentTexture:scene.staticTexture atIndex:0];
    [enc setFragmentSamplerState:g_nearest_sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
  }

  /* Inline video overlay.  Drawn over the static texture so the
     redisplay engine can keep treating the placeholder area as ordinary
     buffer background. */
  MtlVideoPlayer *vp = self.videoPlayer;
  if (vp)
    {
      id<MTLTexture> vtex = [vp textureForNow];
      if (vtex && g_image_pipeline)
        {
          /* The player releases the wrapper of VTEX when it takes the
             next video frame, which can be before the GPU has read this
             one.  The wrapper in turn needs its cache when it is freed,
             and the player can be gone by then.  */
          CVMetalTextureRef cvtex = vp.currentCVTexture;
          CVMetalTextureCacheRef cache = vp.textureCache;
          CFRetain (cvtex);
          CFRetain (cache);
          [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
              (void) cb;
              CFRelease (cvtex);
              CFRelease (cache);
            }];

          /* Clip to the window interior so a half-scrolled video does not
             bleed over the mode line or a neighboring window. */
          NSRect cr = vp.clipRect;
          BOOL clipped = !NSIsEmptyRect (cr);
          if (clipped)
            {
              long tw = (long) drawable.texture.width;
              long th = (long) drawable.texture.height;
              double scx = sz.width  > 0 ? tw / sz.width  : 1.0;
              double scy = sz.height > 0 ? th / sz.height : 1.0;
              long cx0 = lround (NSMinX (cr) * scx);
              long cy0 = lround (NSMinY (cr) * scy);
              long cx1 = lround (NSMaxX (cr) * scx);
              long cy1 = lround (NSMaxY (cr) * scy);
              cx0 = MAX (0, MIN (cx0, tw)); cy0 = MAX (0, MIN (cy0, th));
              cx1 = MAX (cx0, MIN (cx1, tw)); cy1 = MAX (cy0, MIN (cy1, th));
              MTLScissorRect sc = { (NSUInteger) cx0, (NSUInteger) cy0,
                                    (NSUInteger) (cx1 - cx0),
                                    (NSUInteger) (cy1 - cy0) };
              if (sc.width == 0 || sc.height == 0)
                sc = (MTLScissorRect) {0, 0, 1, 1};
              [enc setScissorRect:sc];
            }

          typedef struct { float x, y, u, v, a; } ImgVert;
          NSRect vr = vp.rect;
          float x0 = NSMinX (vr), y0 = NSMinY (vr);
          float x1 = NSMaxX (vr), y1 = NSMaxY (vr);
          ImgVert verts[6] = {
            {x0,y0, 0,0,1}, {x1,y0, 1,0,1}, {x0,y1, 0,1,1},
            {x1,y0, 1,0,1}, {x1,y1, 1,1,1}, {x0,y1, 0,1,1},
          };
          [enc setRenderPipelineState:g_image_pipeline];
          [enc setVertexBytes:verts length:sizeof (verts) atIndex:0];
          [enc setFragmentTexture:vtex atIndex:0];
          [enc setFragmentSamplerState:g_sampler atIndex:0];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle
                  vertexStart:0 vertexCount:6];

          if (clipped)
            {
              MTLScissorRect full = { 0, 0, drawable.texture.width,
                                      drawable.texture.height };
              [enc setScissorRect:full];
            }
        }
    }

  /* Buffer-switch crossfade: the old content fades out over the new.  */
  fading = NO;
  if (scene.transitionTexture && scene.transitionDuration > 0)
    {
      float p = (float) ((now - scene.transitionStart)
                         / scene.transitionDuration);
      if (p < 1.0f)
        {
          fading = YES;
          float a = 1.0f - p;
          a = a * a * (3.0f - 2.0f * a);   /* smoothstep del fade-out */
          typedef struct { float x, y, u, v, al; } ImgVert;
          float x1 = (float) sz.width, y1 = (float) sz.height;
          ImgVert verts[6] = {
            {0,0, 0,0,1}, {x1,0, 1,0,1}, {0,y1, 0,1,1},
            {x1,0, 1,0,1}, {x1,y1, 1,1,1}, {0,y1, 0,1,1},
          };
          [enc setRenderPipelineState:g_snapshot_pipeline];
          [enc setBlendColorRed:0 green:0 blue:0 alpha:a];
          [enc setVertexBytes:verts length:sizeof (verts) atIndex:0];
          [enc setFragmentTexture:scene.transitionTexture atIndex:0];
          [enc setFragmentSamplerState:g_nearest_sampler atIndex:0];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle
                  vertexStart:0 vertexCount:6];
        }
    }

  /* Dim the root window's area around the selected window.  */
  NSRect lit = NSIntersectionRect (scene.litRect, scene.dimRect);
  if (scene.dim > 0 && !NSIsEmptyRect (lit))
    {
      NSRect d = scene.dimRect;
      float x0 = NSMinX (d), y0 = NSMinY (d), x1 = NSMaxX (d), y1 = NSMaxY (d);
      float lx0 = NSMinX (lit), ly0 = NSMinY (lit);
      float lx1 = NSMaxX (lit), ly1 = NSMaxY (lit);
      float a = scene.dim, sw = sz.width, sh = sz.height;
      unsigned long c = scene.dimColor;
      mtl_fill_rect_alpha_enc (enc, x0, y0, x1 - x0, ly0 - y0, c, a, sw, sh);
      mtl_fill_rect_alpha_enc (enc, x0, ly1, x1 - x0, y1 - ly1, c, a, sw, sh);
      mtl_fill_rect_alpha_enc (enc, x0, ly0, lx0 - x0, ly1 - ly0, c, a,
                               sw, sh);
      mtl_fill_rect_alpha_enc (enc, lx1, ly0, x1 - lx1, ly1 - ly0, c, a,
                               sw, sh);
    }

  /* Flash of the window that became the selected one: an overlay that
     fades out, fast at first.  */
  flashing = NO;
  if (scene.flashDuration > 0 && !NSIsEmptyRect (scene.flashRect))
    {
      float p = (float) ((now - scene.flashStart) / scene.flashDuration);
      if (p < 1.0f)
        {
          NSRect r = scene.flashRect;
          float a = scene.flashOpacity * (1.0f - p) * (1.0f - p);
          mtl_fill_rect_alpha_enc (enc, NSMinX (r), NSMinY (r), NSWidth (r),
                                   NSHeight (r), scene.flashColor, a,
                                   sz.width, sz.height);
          flashing = YES;
        }
    }

  /* Selected-window border.  */
  if (scene.borderWidth > 0 && !NSIsEmptyRect (scene.borderRect))
    {
      NSRect b = scene.borderRect;
      float x = NSMinX (b), y = NSMinY (b), w = NSWidth (b), h = NSHeight (b);
      float t = MIN (scene.borderWidth, MIN (w, h) / 2);
      unsigned long c = scene.borderColor;
      float sw = sz.width, sh = sz.height;
      mtl_fill_rect_enc (enc, x, y, w, t, c, sw, sh);
      mtl_fill_rect_enc (enc, x, y + h - t, w, t, c, sw, sh);
      mtl_fill_rect_enc (enc, x, y + t, t, h - 2 * t, c, sw, sh);
      mtl_fill_rect_enc (enc, x + w - t, y + t, t, h - 2 * t, c, sw, sh);
    }

  if (anim)
    {
      float cx = anim.cursorMode == MTL_CURSOR_SPRING ? anim.springX.pos : anim.curTargetX;
      float cy = anim.cursorMode == MTL_CURSOR_SPRING ? anim.springY.pos : anim.curTargetY;
      float cw = anim.curTargetW, ch = anim.curTargetH;

      float ccr, ccg, ccb;
      unpack_color (anim.cursorColor, &ccr, &ccg, &ccb);

      /* 2. Torpedo trail (hidden together with the cursor body) */
      if (anim.cursorMode == MTL_CURSOR_TORPEDO && anim.trailCount > 0
          && !anim.cursorHidden)
        {
          NSUInteger tlen = MIN(anim.trailCount, g_mtl_trail_len);
          for (NSUInteger i = 0; i < tlen; i++)
            {
              NSUInteger slot = (anim.trailHead + i) % MTL_TRAIL_LEN;
              /* Two combined falloffs so the head stays a sharp instant cursor
                 and the rest reads as a temporary comet tail:
                 - spatial: samples nearer the cursor (higher i) are brighter,
                   so even while moving the tail tapers instead of forming a
                   uniform bright bar that looks like the cursor sliding;
                 - temporal: every sample fades with age, so the whole tail
                   dissipates on its own shortly after the cursor stops. */
              float pos  = (float)(i + 1) / (float)tlen;        /* 0=tail .. 1=head */
              float frac = anim->trailAge[slot] / MTL_TRAIL_LIFETIME;
              if (frac > 1.0f) frac = 1.0f;
              float life  = 1.0f - frac;
              float alpha = pos * life * life * 0.5f;  /* spatial x temporal */
              float scale = 0.35f + 0.55f * pos;       /* narrow toward the tail */
              float tx = anim->trailX[slot], ty = anim->trailY[slot];
              float iw = cw * scale, ih = ch * scale;
              float ox = tx + (cw - iw) * 0.5f, oy = ty + (ch - ih) * 0.5f;
              float x0=ox, y0=oy, x1=ox+iw, y1=oy+ih;
              typedef struct { float x,y,r,g,b,a; } RV;
              float r2=ccr,g2=ccg,b2=ccb;
              RV v[6] = {
                {x0,y0,r2,g2,b2,alpha},{x1,y0,r2,g2,b2,alpha},{x0,y1,r2,g2,b2,alpha},
                {x1,y0,r2,g2,b2,alpha},{x1,y1,r2,g2,b2,alpha},{x0,y1,r2,g2,b2,alpha},
              };
              [enc setRenderPipelineState:g_particle_pipeline];
              [enc setVertexBytes:v length:sizeof(v) atIndex:0];
              [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
        }

      /* 3. Cursor (spring-interpolated position).  Hidden during the
         blink-off phase; effects in flight keep animating.  Only the
         body-animated modes draw it here: the burst modes rely on the
         static (inverted glyph) cursor in the texture.  */
      if (!anim.cursorHidden
          && (anim.cursorMode == MTL_CURSOR_SPRING
              || anim.cursorMode == MTL_CURSOR_TORPEDO
              || anim.cursorMode == MTL_CURSOR_HOLLOW
              || anim.cursorMode == MTL_CURSOR_BEAM))
      {
        unsigned long c = anim.cursorColor;
        float W = sz.width, H = sz.height;
        if (anim.cursorMode == MTL_CURSOR_HOLLOW && cw > 2 && ch > 2)
          {
            mtl_fill_rect_enc (enc, cx, cy, cw, 1, c, W, H);
            mtl_fill_rect_enc (enc, cx, cy + ch - 1, cw, 1, c, W, H);
            mtl_fill_rect_enc (enc, cx, cy + 1, 1, ch - 2, c, W, H);
            mtl_fill_rect_enc (enc, cx + cw - 1, cy + 1, 1, ch - 2, c, W, H);
          }
        else
          mtl_fill_rect_enc (enc, cx, cy,
                             (anim.cursorMode == MTL_CURSOR_BEAM
                              ? MIN (cw, 2) : cw),
                             ch, c, W, H);
      }

      /* Smear: the stretched quad in the cursor color, then the cursor
         cell itself re-blitted from the static texture on top, so the
         real (inverted-glyph) cursor stays crisp inside it.  */
      if (anim.cursorMode == MTL_CURSOR_SMEAR && anim.smearActive
          && !anim.cursorHidden && cw > 0 && ch > 0)
        {
          typedef struct { float x,y,r,g,b,a; } RV;
          float *sx = anim->smearX, *sy = anim->smearY;
          RV v[6] = {
            {sx[0],sy[0],ccr,ccg,ccb,1},{sx[1],sy[1],ccr,ccg,ccb,1},
            {sx[2],sy[2],ccr,ccg,ccb,1},{sx[0],sy[0],ccr,ccg,ccb,1},
            {sx[2],sy[2],ccr,ccg,ccb,1},{sx[3],sy[3],ccr,ccg,ccb,1},
          };
          [enc setRenderPipelineState:g_particle_pipeline];
          [enc setVertexBytes:v length:sizeof(v) atIndex:0];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

          float W = (float) sz.width, H = (float) sz.height;
          float u0 = cx / W, v0 = cy / H, u1 = (cx + cw) / W, v1 = (cy + ch) / H;
          float nx0 = u0 * 2 - 1, nx1 = u1 * 2 - 1;
          float ny0 = 1 - v0 * 2, ny1 = 1 - v1 * 2;
          typedef struct { float x, y, u, v; } BlitVert;
          BlitVert bv[6] = {
            {nx0,ny1,u0,v1},{nx1,ny1,u1,v1},{nx0,ny0,u0,v0},
            {nx1,ny1,u1,v1},{nx1,ny0,u1,v0},{nx0,ny0,u0,v0},
          };
          [enc setRenderPipelineState:g_blit_pipeline];
          [enc setVertexBytes:bv length:sizeof(bv) atIndex:0];
          [enc setFragmentTexture:scene.staticTexture atIndex:0];
          [enc setFragmentSamplerState:g_nearest_sampler atIndex:0];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        }

      /* 4. Particles (pixiedust / sonicboom / ripple) */
      if (anim.nParticles > 0)
        {
          typedef struct { float x, y, r, g, b, a; } PV;
          for (NSUInteger i = 0; i < anim.nParticles; i++)
            {
              MtlParticle *p = &anim->particles[i];
              float a = (1.0f - p->age) * (1.0f - p->age);
              float s = p->size * (1.0f - p->age * 0.5f);
              float pr, pg, pb;
              unpack_color (p->color, &pr, &pg, &pb);
              [enc setRenderPipelineState:g_particle_pipeline];
              if (p->growth > 0)
                {
                  enum { SEGMENTS = 48 };
                  PV ring[2 * (SEGMENTS + 1)];
                  float inner = MAX (p->radius - p->size, 0);
                  for (int k = 0; k <= SEGMENTS; k++)
                    {
                      float t = 2 * (float) M_PI * k / SEGMENTS;
                      float ux = cosf (t), uy = sinf (t);
                      ring[2 * k] = (PV) { p->x + ux * p->radius,
                                           p->y + uy * p->radius,
                                           pr, pg, pb, a };
                      ring[2 * k + 1] = (PV) { p->x + ux * inner,
                                               p->y + uy * inner,
                                               pr, pg, pb, a };
                    }
                  [enc setVertexBytes:ring length:sizeof ring atIndex:0];
                  [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                          vertexStart:0 vertexCount:2 * (SEGMENTS + 1)];
                  continue;
                }
              PV v[6];
              float x0=p->x-s/2, y0=p->y-s/2, x1=x0+s, y1=y0+s;
              v[0]=(PV){x0,y0,pr,pg,pb,a}; v[1]=(PV){x1,y0,pr,pg,pb,a};
              v[2]=(PV){x0,y1,pr,pg,pb,a}; v[3]=(PV){x1,y0,pr,pg,pb,a};
              v[4]=(PV){x1,y1,pr,pg,pb,a}; v[5]=(PV){x0,y1,pr,pg,pb,a};
              [enc setVertexBytes:v length:sizeof(v) atIndex:0];
              [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
        }
    }

  [enc endEncoding];
  [cmd presentDrawable:drawable];
  [cmd commit];

  dirty = NO;
  wake = now + scene.interval;
}

@end

/* Wait for mtl_comp_cond, for at most SECS seconds.  */
static void
mtl_comp_wait (double secs)
{
  if (isinf (secs))
    pthread_cond_wait (&mtl_comp_cond, &mtl_comp_mutex);
  else if (secs > 0)
    {
      struct timespec ts;
      ts.tv_sec = (time_t) secs;
      ts.tv_nsec = (long) ((secs - (double) ts.tv_sec) * 1e9);
      pthread_cond_timedwait_relative_np (&mtl_comp_cond, &mtl_comp_mutex,
                                          &ts);
    }
}

static void *
mtl_comp_run (void *arg)
{
  (void) arg;
  pthread_setname_np ("gpu-compositor");
  pthread_set_qos_class_self_np (QOS_CLASS_USER_INTERACTIVE, 0);

  for (;;)
    @autoreleasepool
      {
        pthread_mutex_lock (&mtl_comp_mutex);
        double now = CACurrentMediaTime (), next = INFINITY;
        MtlFrameData *fd = nil;
        for (MtlFrameData *c in mtl_comp_frames)
          {
            double t = [c due];
            if (t <= now)
              {
                fd = c;
                break;
              }
            next = MIN (next, t);
          }

        if (!fd)
          mtl_comp_wait (next - now);
        else if ([fd changedAt:now])
          {
            /* Waiting for a drawable can take until the display's next
               refresh: do it without the lock, and see what became of
               the frame meanwhile.  */
            [fd retain];
            CAMetalLayer *layer = [fd.metalLayer retain];
            pthread_mutex_unlock (&mtl_comp_mutex);
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            pthread_mutex_lock (&mtl_comp_mutex);
            now = CACurrentMediaTime ();
            if (!drawable)
              [fd postponeUntil:now + MTL_PRESENT_STALE];
            else if ([fd due] <= now)
              [fd presentOn:drawable at:now];
            /* The layer of a frame deleted meanwhile may have no other
               owner left.  */
            if ([mtl_comp_frames containsObject:fd])
              [layer release];
            else
              dispatch_async (dispatch_get_main_queue (), ^{
                [layer release];
              });
            [fd release];
          }
        pthread_mutex_unlock (&mtl_comp_mutex);
      }
  return NULL;
}

/* Have the compositor thread present FD from now on.  */
static void
mtl_comp_register (MtlFrameData *fd)
{
  pthread_mutex_lock (&mtl_comp_mutex);
  if (!mtl_comp_frames)
    {
      mtl_comp_frames = [[NSMutableArray alloc] init];
      pthread_t thread;
      if (pthread_create (&thread, NULL, mtl_comp_run, NULL) != 0)
        emacs_abort ();
      pthread_detach (thread);
    }
  [mtl_comp_frames addObject:fd];
  pthread_mutex_unlock (&mtl_comp_mutex);
}

/* -----------------------------------------------------------------------
   Inline image support — NSImage (EmacsImage) → MTLTexture
   ----------------------------------------------------------------------- */

/* Key of the texture associated with an NSImage.  The texture is released
   together with the image, which must not change after it was first
   drawn.  */
static const char mtl_image_texture_key;

/* Key of a value associated with a texture that g_canvas_pipeline
   draws.  */
static const char mtl_canvas_texture_key;

/* The largest width and height of a texture on every GPU that Emacs
   runs on.  */
#define MTL_MAX_TEXTURE_SIZE 16384

/* The bitmap of IMG if IMG is a canvas that the GPU can draw from its own
   pixels at a size of W x H pixels, else nil.  A canvas that needs
   smoothing is scaled by CoreGraphics, whose filter is better than that
   of a sampler.  */
static NSBitmapImageRep *
mtl_canvas_bitmap (struct image *img, NSUInteger w, NSUInteger h)
{
  /* Only canvas images have a refresh counter.  Before its first refresh
     a canvas has a planar bitmap.  */
  if (!img->refresh)
    return nil;
  EmacsImage *eimg = img->pixmap;
  NSBitmapImageRep *rep
    = (NSBitmapImageRep *) eimg.representations.firstObject;
  if (rep.isPlanar
      || ![rep.colorSpaceName isEqualToString:NSDeviceRGBColorSpace]
      || MAX (rep.pixelsWide, rep.pixelsHigh) > MTL_MAX_TEXTURE_SIZE
      || (eimg->smoothing && (rep.pixelsWide != w || rep.pixelsHigh != h)))
    return nil;

  if (eimg->transform)
    {
      NSAffineTransformStruct m = eimg->transform.transformStruct;
      if (m.m12 != 0 || m.m21 != 0 || m.m11 <= 0 || m.m22 <= 0
          || m.tX != 0 || m.tY != 0)
        return nil;
    }
  return rep;
}

/* A new texture of W x H pixels with the BYTES_PER_ROW bytes of each row
   at PIXELS.  */
static id<MTLTexture>
mtl_new_image_texture (NSUInteger w, NSUInteger h, MTLPixelFormat format,
                       const void *pixels, NSUInteger bytes_per_row)
{
  MTLTextureDescriptor *td =
    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                       width:w height:h
                                                   mipmapped:NO];
  td.usage       = MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
  [tex replaceRegion:MTLRegionMake2D (0, 0, w, h)
         mipmapLevel:0
           withBytes:pixels bytesPerRow:bytes_per_row];
  return tex;
}

/* The texture of IMG for frame F.  *W and *H receive the size of the
   image in logical pixels.  The texture has the resolution of the
   display, or less along a side that is too long, or that of the bitmap
   from mtl_canvas_bitmap.  */
static id<MTLTexture>
mtl_texture_for_image (struct frame *f, struct image *img, int *w, int *h)
{
  if (!img || !g_device) return nil;

  /* Get NSImage from Emacs image (NS backend stores EmacsImage* in pixmap) */
  if (!img->pixmap) return nil;
  NSImage *nsimg = (__bridge NSImage *)img->pixmap;
  if (![nsimg isKindOfClass:[NSImage class]]) return nil;

  NSSize sz = [nsimg size];
  if (sz.width < 1 || sz.height < 1) return nil;

  /* The engine's display size (img->width/height) accounts for
     :scale / :rotation transforms; fall back to the natural size. */
  *w = img->width  > 0 ? img->width  : (int) ceil (sz.width);
  *h = img->height > 0 ? img->height : (int) ceil (sz.height);

  CGFloat scale = ns_frame_scale_factor (f);
  NSUInteger tw = max (1, min (*w * scale, MTL_MAX_TEXTURE_SIZE));
  NSUInteger th = max (1, min (*h * scale, MTL_MAX_TEXTURE_SIZE));

  NSBitmapImageRep *rep = mtl_canvas_bitmap (img, tw, th);
  if (rep)
    {
      tw = rep.pixelsWide;
      th = rep.pixelsHigh;
    }

  /* Frames on displays with different scales share the larger one.  */
  id<MTLTexture> tex = objc_getAssociatedObject (nsimg, &mtl_image_texture_key);
  if (tex && tex.width >= tw && tex.height >= th)
    return tex;

  if (rep)
    {
      tex = mtl_new_image_texture (tw, th, MTLPixelFormatRGBA8Unorm,
                                   rep.bitmapData, rep.bytesPerRow);
      if (tex && !((EmacsImage *) nsimg)->smoothing)
        objc_setAssociatedObject (tex, &mtl_canvas_texture_key, @YES,
                                  OBJC_ASSOCIATION_RETAIN);
      objc_setAssociatedObject (nsimg, &mtl_image_texture_key, tex,
                                OBJC_ASSOCIATION_RETAIN);
      [tex release];
      return tex;
    }

  /* Render NSImage to a BGRA8 bitmap via CGContext */
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB ();
  size_t bpr    = tw * 4;
  /* Not malloc, which keeps large blocks after they are freed.  */
  uint8_t *px   = mmap (NULL, bpr * th, PROT_READ | PROT_WRITE,
                        MAP_ANON | MAP_PRIVATE, -1, 0);
  if (px == MAP_FAILED) { CGColorSpaceRelease (cs); return nil; }
  CGContextRef ctx = CGBitmapContextCreate (px, tw, th, 8, bpr, cs,
    (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little));
  CGColorSpaceRelease (cs);
  if (!ctx) { munmap (px, bpr * th); return nil; }

  /* Mirror ns_dumpglyphs_image: EmacsImage carries an NSAffineTransform
     (rotation/scale from image.c) meant for the flipped EmacsView coordinate
     system, plus a smoothing flag.  Reproduce that environment: flip the CTM
     and use a flipped NSGraphicsContext, concat the transform, then draw with
     respectFlipped:YES.  The two flips cancel for the memory layout, so row 0
     of the bitmap is still the visual top (what Metal's V=0 expects). */
  BOOL is_emacs_image = [nsimg isKindOfClass:[EmacsImage class]];
  NSAffineTransform *xform =
    is_emacs_image ? ((EmacsImage *)nsimg)->transform : nil;
  BOOL smoothing = is_emacs_image ? ((EmacsImage *)nsimg)->smoothing : YES;

  CGContextTranslateCTM (ctx, 0, (CGFloat) th);
  CGContextScaleCTM (ctx, (CGFloat) tw / *w, - (CGFloat) th / *h);
  NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx
                                                                  flipped:YES];
  [NSGraphicsContext saveGraphicsState];
  [NSGraphicsContext setCurrentContext:gc];
  if (xform)
    [xform concat];
  if (!smoothing)
    [gc setImageInterpolation:NSImageInterpolationNone];
  NSRect ir = NSMakeRect (0, 0, sz.width, sz.height);
  if (xform)
    [nsimg drawInRect:ir fromRect:ir
            operation:NSCompositingOperationSourceOver
             fraction:1.0 respectFlipped:YES hints:nil];
  else
    /* No transform: scale the natural image to the display size. */
    [nsimg drawInRect:NSMakeRect (0, 0, *w, *h) fromRect:ir
            operation:NSCompositingOperationSourceOver
             fraction:1.0 respectFlipped:YES hints:nil];
  [NSGraphicsContext restoreGraphicsState];
  CGContextRelease (ctx);

  /* Upload pixels to MTLTexture (BGRA8Unorm — byte order already correct) */
  tex = mtl_new_image_texture (tw, th, MTLPixelFormatBGRA8Unorm, px, bpr);
  munmap (px, bpr * th);

  objc_setAssociatedObject (nsimg, &mtl_image_texture_key, tex,
                            OBJC_ASSOCIATION_RETAIN);
  [tex release];
  return tex;
}

/* Render the (U0,V0)-(U1,V1) subrect of a Metal RGBA texture as a quad at
   (x,y,w,h) into fd.encoder.  Used for image slices (insert-sliced-image). */
static void
mtl_draw_image_texture_uv (MtlFrameData *fd, id<MTLTexture> tex,
                           float x, float y, float w, float h,
                           float u0, float v0, float u1, float v1, float alpha)
{
  if (!fd.encoder || !tex) return;
  bool canvas = objc_getAssociatedObject (tex, &mtl_canvas_texture_key) != nil;
  id<MTLRenderPipelineState> pipeline
    = canvas ? g_canvas_pipeline : g_image_pipeline;
  if (!pipeline) return;
  mtl_flush_batch ();          /* keep submission order vs queued quads */
  [fd applyScissorNow];        /* non-batched: needs the real scissor */

  typedef struct { float x, y, u, v, a; } ImgVert;
  float x1 = x+w, y1 = y+h;
  ImgVert verts[6] = {
    {x, y,  u0,v0,alpha}, {x1,y,  u1,v0,alpha}, {x, y1, u0,v1,alpha},
    {x1,y,  u1,v0,alpha}, {x1,y1, u1,v1,alpha}, {x, y1, u0,v1,alpha},
  };
  [fd.encoder setRenderPipelineState:pipeline];
  [fd.encoder setVertexBytes:verts length:sizeof(verts) atIndex:0];
  [fd.encoder setVertexBuffer:fd.uniformBuffer offset:0 atIndex:1];
  [fd.encoder setFragmentTexture:tex atIndex:0];
  if (canvas)
    {
      /* Device pixels per logical pixel.  */
      const MtlUniforms *un = fd.uniformBuffer.contents;
      float sx = fd.staticTexture.width / un->screen_width;
      float sy = fd.staticTexture.height / un->screen_height;
      /* On the border of two texels, take the left or upper one like
         CoreGraphics.  The offset is larger than the rounding errors.  */
      const float d = 5e-7f;
      /* A CanvasMap of the shader.  */
      float map[6] = { x * sx, y * sy,
                       (u1 - u0) * tex.width / (w * sx),
                       (v1 - v0) * tex.height / (h * sy),
                       (u0 - d) * tex.width, (v0 - d) * tex.height };
      [fd.encoder setFragmentBytes:map length:sizeof map atIndex:0];
    }
  else
    [fd.encoder setFragmentSamplerState:g_sampler atIndex:0];
  [fd.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

/* Render a full Metal RGBA texture as a quad at (x,y,w,h) into fd.encoder */
static void
mtl_draw_image_texture (MtlFrameData *fd, id<MTLTexture> tex,
                         float x, float y, float w, float h, float alpha)
{
  mtl_draw_image_texture_uv (fd, tex, x, y, w, h, 0, 0, 1, 1, alpha);
}

/* -----------------------------------------------------------------------
   Color glyphs (Apple Color Emoji).  The main atlas is R8 grayscale
   coverage, which renders emoji as dark silhouettes; color-font glyphs are
   rasterized into small BGRA textures instead and drawn with the image
   pipeline.  Cached per (font, glyph) like the grayscale atlas.
   ----------------------------------------------------------------------- */

@interface MtlColorGlyph : NSObject
@property (nonatomic, strong) id<MTLTexture> tex;
@property (nonatomic, assign) int w, h;          /* physical pixels */
@property (nonatomic, assign) int bearing_x, bearing_y;
@end
@implementation MtlColorGlyph
- (void)dealloc
{
  self.tex = nil;
  [super dealloc];
}
@end

static NSMutableDictionary<NSNumber *, MtlColorGlyph *> *g_color_glyph_cache;

/* Called from mtl_atlas_reset: color glyphs are baked at physical
   resolution and keyed on the font address like the atlas entries.  */
static void
mtl_color_glyph_cache_clear (void)
{
  [g_color_glyph_cache removeAllObjects];
}

static NSUInteger
mtl_color_glyph_count (void)
{
  return g_color_glyph_cache.count;
}

/* The cached texture of color glyph G of FONT.  SLANT is the font's
   synthetic italic, see macfont_get_synthetic.  */
static MtlColorGlyph *
mtl_color_glyph (CTFontRef font, CGGlyph g, CGFloat slant)
{
  if (!g_device || !font || g == 0) return nil;
  uint64_t key = ((uint64_t)(uintptr_t)font * 6364136223846793005ULL) ^ (uint64_t)g;
  if (slant != 0) key ^= 1ULL << 62;
  if (!g_color_glyph_cache)
    g_color_glyph_cache = [NSMutableDictionary new];
  NSNumber *k = @(key);
  MtlColorGlyph *cg = g_color_glyph_cache[k];
  if (cg) return cg;

  /* Same conventions as mtl_rasterize_glyph_id: origin at
     floor(-bbox)+1, bearing_y = bh - raster_oy, and the font at its own
     size in a scaled context.  Apple Color Emoji does not scale linearly
     with its size, and redisplay lays the glyph out with the metrics of
     FONT.  */
  CGFloat s = g_atlas_scale;
  CGRect bbox = CTFontGetBoundingRectsForGlyphs (font,
                  kCTFontOrientationDefault, &g, NULL, 1);
  if (slant != 0)
    {
      bbox.origin.x += slant * bbox.origin.y;
      bbox.size.width += slant * bbox.size.height;
    }
  bbox = CGRectApplyAffineTransform (bbox, CGAffineTransformMakeScale (s, s));
  int bw = (int)ceil (bbox.size.width)  + 2;
  int bh = (int)ceil (bbox.size.height) + 2;
  if (bw <= 2 || bh <= 2) return nil;

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB ();
  size_t bpr  = (size_t)bw * 4;
  uint8_t *px = (uint8_t *)calloc (1, bpr * (size_t)bh);
  CGContextRef ctx = CGBitmapContextCreate (px, (size_t)bw, (size_t)bh, 8, bpr, cs,
    (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little));
  CGColorSpaceRelease (cs);
  if (!ctx) { free (px); return nil; }

  CGPoint origin = CGPointZero;
  CGContextTranslateCTM (ctx, floor (-bbox.origin.x) + 1,
                         floor (-bbox.origin.y) + 1);
  CGContextScaleCTM (ctx, s, s);
  if (slant != 0)
    CGContextConcatCTM (ctx, CGAffineTransformMake (1, 0, slant, 1, 0, 0));
  CTFontDrawGlyphs (font, &g, &origin, 1, ctx);   /* renders color for sbix fonts */
  CGContextRelease (ctx);

  MTLTextureDescriptor *td =
    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                       width:(NSUInteger)bw
                                                      height:(NSUInteger)bh
                                                   mipmapped:NO];
  td.usage = MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
  [tex replaceRegion:MTLRegionMake2D (0, 0, (NSUInteger)bw, (NSUInteger)bh)
         mipmapLevel:0 withBytes:px bytesPerRow:bpr];
  free (px);

  int raster_oy = (int)(floor (-bbox.origin.y) + 1);
  cg = [MtlColorGlyph new];
  cg.tex       = tex;
  [tex release];
  cg.w         = bw;
  cg.h         = bh;
  cg.bearing_x = (int)(floor (-bbox.origin.x) + 1);
  cg.bearing_y = bh - raster_oy;
  g_color_glyph_cache[k] = cg;
  [cg release];
  mtl_glyph_font_retain (font);
  return cg;
}

/* Draw color glyph G of FONT with its origin (pen) at X and baseline at Y,
   exactly like drawGlyph: does for grayscale atlas entries. */
static void
mtl_draw_color_glyph (MtlFrameData *fd, CTFontRef font, CGGlyph g,
                      CGFloat slant, float x, float y)
{
  MtlColorGlyph *cg = mtl_color_glyph (font, g, slant);
  if (!cg) return;
  CGFloat s = g_atlas_scale;
  mtl_draw_image_texture (fd, cg.tex,
                          x - cg.bearing_x / s, y - cg.bearing_y / s,
                          cg.w / s, cg.h / s, 1.0f);
}

/* -----------------------------------------------------------------------
   gfx driver: the small vtable the platform-neutral drawing
   policy in gfxterm.c renders through.  Each op is a thin wrapper over
   MtlFrameData / the atlas; the policy never touches ObjC.
   ----------------------------------------------------------------------- */

static bool
mtl_drv_frame_ready (struct frame *f)
{
  return mtl_get_frame_data (f) != nil;
}

static void
mtl_drv_begin_frame (struct frame *f)
{
  [mtl_get_frame_data (f) beginFrame];
}

static void
mtl_drv_end_frame (struct frame *f, bool present_p)
{
  [mtl_get_frame_data (f) endFramePresent:present_p];
}

static void
mtl_drv_present (struct frame *f)
{
  [mtl_get_frame_data (f) requestPresent];
}

static void
mtl_drv_present_later (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  [NSObject cancelPreviousPerformRequestsWithTarget:fd
                                           selector:@selector (presentHeld)
                                             object:nil];
  [fd performSelector:@selector (presentHeld) withObject:nil afterDelay:0];
}

static bool
mtl_drv_in_cycle (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  return fd && fd.encoder != nil;
}

static bool
mtl_drv_pending_present (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  return fd && fd.needsPresent;
}

static void
mtl_drv_clip_to_glyph_string (struct glyph_string *s)
{
  MtlFrameData *fd = mtl_get_frame_data (s->f);
  if (!fd) return;
  NSRect clip;
  get_glyph_string_clip_rect (s, &clip);
  [fd applyClipRect:clip];
}

static void
mtl_drv_clip_to_columns (struct frame *f, int x, int w)
{
  (void) f;
  CGFloat x0 = max (NSMinX (g_clip_rect), x);
  CGFloat x1 = min (NSMaxX (g_clip_rect), x + w);
  g_clip_rect.origin.x = x0;
  g_clip_rect.size.width = max (x1 - x0, 0);
}

static void
mtl_drv_clear_clip (struct frame *f)
{
  [mtl_get_frame_data (f) clearClipRect];
}

static void
mtl_drv_fill_rect (struct frame *f, int x, int y, int w, int h,
                   unsigned long color)
{
  [mtl_get_frame_data (f) fillRect:NSMakeRect (x, y, w, h) color:color];
}

static void
mtl_drv_copy_region (struct frame *f, int x, int y, int w, int h,
                     int dst_x, int dst_y)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd) return;
  /* Vertical move (scroll_run) and horizontal move (shift-for-insert) map
     to the two scratch-bounced blits MtlFrameData implements.  */
  if (dst_x == x)
    [fd scrollRunFrom:y to:dst_y x:x width:w height:h];
  else if (dst_y == y)
    [fd shiftGlyphsX:x y:y width:w height:h by:dst_x - x];
  else
    [fd scrollRunFrom:y to:dst_y x:x width:w height:h];
}

static CTFontRef
mtl_drv_ctfont (struct font *font)
{
  return font ? (CTFontRef) macfont_get_nsctfont (font) : NULL;
}

static bool
mtl_drv_font_ready_p (struct font *font)
{
  return mtl_drv_ctfont (font) != NULL;
}

static struct gfx_glyph *
mtl_drv_get_glyph (struct font *font, unsigned int glyph_id,
                   unsigned long color)
{
  CTFontRef ct = mtl_drv_ctfont (font);
  if (!ct) return NULL;
  CGFloat slant, stroke;
  macfont_get_synthetic (font, &slant, &stroke);
  return mtl_cache_glyph_id (ct, (CGGlyph) glyph_id, slant, stroke,
                             macfont_get_advance_delta (font, glyph_id),
                             macfont_antialias_p (font), color);
}

/* Driver op: pre-rasterize printable ASCII of F's default face (atlas
   warm-up; kills the rasterization burst on the first full redraw).  */
void
mtl_warm_glyph_cache (struct frame *f)
{
  struct face *face = FACE_FROM_ID_OR_NULL (f, DEFAULT_FACE_ID);
  if (!face || !face->font) return;
  for (int c = 32; c < 127; c++)
    {
      unsigned int code = face->font->driver->encode_char (face->font, c);
      if (code != FONT_INVALID_CODE)
        mtl_drv_get_glyph (face->font, code, face->foreground);
    }
}

static void
mtl_drv_draw_glyph (struct frame *f, struct gfx_glyph *g,
                    float x, float ybase, unsigned long color)
{
  [mtl_get_frame_data (f) drawGlyph:(MtlGlyphCacheEntry *) g
                                 at:CGPointMake (x, ybase)
                              color:color];
}

/* Sprites are cached with the glyphs.  A side longer than this many
   device pixels is refused, so that one sprite never takes more than a
   small part of the atlas.  */
#define MTL_SPRITE_MAX (MTL_ATLAS_WIDTH / 4)

static bool
mtl_drv_draw_sprite (struct frame *f, int c, int x, int y, int w, int h,
                     unsigned long color)
{
  int dw = lround (w * g_atlas_scale), dh = lround (h * g_atlas_scale);
  if (!g_atlas || dw <= 0 || dh <= 0
      || dw > MTL_SPRITE_MAX || dh > MTL_SPRITE_MAX)
    return false;

  /* The cache key is the character and its size in device pixels,
     scrambled like the font address in a glyph's key (see
     mtl_cache_glyph_id).  */
  uint64_t key = (((uint64_t) c << 32 | (uint64_t) dw << 16 | (uint64_t) dh)
                  * 6364136223846793005ULL);
  MtlGlyphCacheEntry *e = glyph_cache_lookup (key);
  if (!e)
    {
      uint8_t *px = malloc ((size_t) dw * dh);
      if (!px)
        return false;
      gfx_sprite_render (c, dw, dh, px);
      e = mtl_atlas_add (key, px, dw, dh);
      free (px);
    }

  [mtl_get_frame_data (f) drawGlyph:e at:CGPointMake (x, y) color:color];
  return true;
}

static bool
mtl_drv_color_font_p (struct font *font)
{
  CTFontRef ct = mtl_drv_ctfont (font);
  return ct && (CTFontGetSymbolicTraits (ct) & kCTFontTraitColorGlyphs) != 0;
}

static void
mtl_drv_draw_color_glyph (struct frame *f, struct font *font,
                          unsigned int glyph_id, float x, float ybase,
                          unsigned long color)
{
  CTFontRef ct = mtl_drv_ctfont (font);
  if (!ct) return;
  CGFloat slant, stroke;
  macfont_get_synthetic (font, &slant, &stroke);
  mtl_draw_color_glyph (mtl_get_frame_data (f), ct, (CGGlyph) glyph_id,
                        slant, x, ybase);
}

static void *
mtl_drv_image_texture (struct frame *f, struct image *img, int *w, int *h)
{
  return (void *) mtl_texture_for_image (f, img, w, h);
}

static void
mtl_drv_draw_texture (struct frame *f, void *texture,
                      float x, float y, float w, float h,
                      float u0, float v0, float u1, float v1, float alpha)
{
  mtl_draw_image_texture_uv (mtl_get_frame_data (f),
                             (id<MTLTexture>) texture,
                             x, y, w, h, u0, v0, u1, v1, alpha);
}

static void
mtl_drv_draw_bitmap (struct frame *f, unsigned short *bits, int dh,
                     int bw, int wd, int h, int x, int y,
                     unsigned long color)
{
  [mtl_get_frame_data (f) drawFringeBits:bits dh:dh bw:bw wd:wd h:h
                                     atX:x y:y color:color];
}

static const char mtl_stipple_texture_key;

/* The R8 coverage texture of the face stipple STIPPLE on F's display,
   0xFF where the foreground is painted, or nil.  It is kept as an
   associated object of the bitmap's EmacsImage, so that it goes away
   with the bitmap.  It is the mask that ns_maybe_dumpglyphs_background
   tiles, painted once in white into a grey bitmap.  */
static id<MTLTexture>
mtl_stipple_texture (struct frame *f, ptrdiff_t stipple)
{
  struct ns_display_info *dpyinfo = FRAME_DISPLAY_INFO (f);
  if (!g_device || stipple <= 0 || stipple > dpyinfo->bitmaps_last)
    return nil;
  EmacsImage *img = dpyinfo->bitmaps[stipple - 1].img;
  if (!img)
    return nil;
  id<MTLTexture> tex = objc_getAssociatedObject (img, &mtl_stipple_texture_key);
  if (tex)
    return tex;

  CGImageRef mask = [img stippleMask];
  if (!mask)
    return nil;
  size_t w = CGImageGetWidth (mask), h = CGImageGetHeight (mask);
  if (w == 0 || h == 0)
    return nil;
  uint8_t *buf = xzalloc (w * h);
  CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray ();
  CGContextRef ctx = CGBitmapContextCreate (buf, w, h, 8, w, gray,
                                            (CGBitmapInfo) kCGImageAlphaNone);
  CGColorSpaceRelease (gray);
  if (!ctx)
    {
      xfree (buf);
      return nil;
    }
  CGContextSetInterpolationQuality (ctx, kCGInterpolationNone);
  CGContextSetGrayFillColor (ctx, 1.0, 1.0);
  CGContextDrawImage (ctx, CGRectMake (0, 0, w, h), mask);
  CGContextRelease (ctx);

  MTLTextureDescriptor *td =
    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                       width:w height:h
                                                   mipmapped:NO];
  td.usage = MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  tex = [g_device newTextureWithDescriptor:td];
  [tex replaceRegion:MTLRegionMake2D (0, 0, w, h)
         mipmapLevel:0 withBytes:buf bytesPerRow:w];
  xfree (buf);

  objc_setAssociatedObject (img, &mtl_stipple_texture_key, tex,
                            OBJC_ASSOCIATION_RETAIN);
  [tex release];
  return tex;
}

static void
mtl_drv_draw_stipple (struct frame *f, ptrdiff_t stipple,
                      int x, int y, int w, int h, unsigned long color)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (fd)
    [fd drawStipple:mtl_stipple_texture (f, stipple)
               rect:NSMakeRect (x, y, w, h) color:color];
}

/* Fallback shade if NSColor refuses (grayscale-less colorspaces).  */
static unsigned long
mtl_shade_color (unsigned long c, double level, bool lighten)
{
  double r = (c >> 16) & 0xff, g = (c >> 8) & 0xff, b = c & 0xff;
  if (lighten) { r += (255 - r) * level; g += (255 - g) * level; b += (255 - b) * level; }
  else         { r *= (1.0 - level);     g *= (1.0 - level);     b *= (1.0 - level); }
  return ((unsigned long) r << 16) | ((unsigned long) g << 8) | (unsigned long) b;
}

/* Relief colors via NSColor highlightWithLevel:/shadowWithLevel:, the same
   colors ns_setup_relief_colors uses.  They are appearance-dynamic (dark
   mode shifts the highlight), so a plain blend toward pure white/black
   does not match what NS renders (e.g. the mode-line top edge: NS ~177 vs
   blend-to-white 211).  */
static void
mtl_drv_relief_colors (struct glyph_string *s, unsigned long *light,
                       unsigned long *dark)
{
  struct face *face = s->face;
  unsigned long base = face->use_box_color_for_shadows_p
                       ? face->box_color : face->background;
  if (s->hl == DRAW_CURSOR)
    base = ns_color_to_pixel (FRAME_CURSOR_COLOR (s->f));
  NSColor *bc = [NSColor colorWithUnsignedLong:base];
  NSColor *lc = [bc highlightWithLevel:0.4];
  NSColor *dc = [bc shadowWithLevel:0.4];
  *light = lc ? ns_color_to_pixel (lc) : mtl_shade_color (base, 0.4, true);
  *dark  = dc ? ns_color_to_pixel (dc) : mtl_shade_color (base, 0.4, false);
}

static unsigned long
mtl_drv_frame_foreground (struct frame *f)
{
  return ns_color_to_pixel (FRAME_FOREGROUND_COLOR (f));
}

static unsigned long
mtl_drv_frame_background (struct frame *f)
{
  return ns_color_to_pixel (FRAME_BACKGROUND_COLOR (f));
}

static unsigned long
mtl_drv_cursor_color (struct frame *f)
{
  return ns_color_to_pixel (FRAME_CURSOR_COLOR (f));
}

/* Note the cursor for the cursor effects; report whether an animated
   overlay draws it (the policy then skips the static one to avoid
   doubling).  W or H <= 0 stands for no cursor to show.  */
static bool
mtl_drv_note_cursor (struct frame *f, int x, int y, int w, int h,
                     unsigned long color)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !g_mtl_animations_enabled)
    return false;
  [fd noteCursorX:x y:y width:w height:h color:color];
  /* Only the modes that ANIMATE the cursor body draw it in the overlay;
     for the burst modes (sonicboom/ripple/pixiedust) the policy keeps
     drawing the proper static cursor (inverted glyph) and the overlay
     adds just the effects -- a solid overlay body would hide the
     character under the cursor.  */
  MtlCursorMode mode = g_mtl_cursor_mode;
  return (mode == MTL_CURSOR_SPRING || mode == MTL_CURSOR_TORPEDO
          || mode == MTL_CURSOR_HOLLOW || mode == MTL_CURSOR_BEAM);
}

static struct gfx_driver mtl_gfx_driver =
{
  .name                 = "metal",
  .frame_ready          = mtl_drv_frame_ready,
  .begin_frame          = mtl_drv_begin_frame,
  .end_frame            = mtl_drv_end_frame,
  .present              = mtl_drv_present,
  .present_later        = mtl_drv_present_later,
  .in_cycle             = mtl_drv_in_cycle,
  .pending_present      = mtl_drv_pending_present,
  .clip_to_glyph_string = mtl_drv_clip_to_glyph_string,
  .clip_to_columns      = mtl_drv_clip_to_columns,
  .clear_clip           = mtl_drv_clear_clip,
  .fill_rect            = mtl_drv_fill_rect,
  .copy_region          = mtl_drv_copy_region,
  .font_ready_p         = mtl_drv_font_ready_p,
  .get_glyph            = mtl_drv_get_glyph,
  .draw_glyph           = mtl_drv_draw_glyph,
  .color_font_p         = mtl_drv_color_font_p,
  .draw_color_glyph     = mtl_drv_draw_color_glyph,
  .warm_glyph_cache     = mtl_warm_glyph_cache,
  .draw_sprite          = mtl_drv_draw_sprite,
  .image_texture        = mtl_drv_image_texture,
  .draw_texture         = mtl_drv_draw_texture,
  .draw_bitmap          = mtl_drv_draw_bitmap,
  .draw_stipple         = mtl_drv_draw_stipple,
  .relief_colors        = mtl_drv_relief_colors,
  .frame_foreground     = mtl_drv_frame_foreground,
  .frame_background     = mtl_drv_frame_background,
  .cursor_color         = mtl_drv_cursor_color,
  .note_cursor          = mtl_drv_note_cursor,
  .background_alpha     = mtl_background_alpha,
};

/* -----------------------------------------------------------------------
   Terminal hooks
   ----------------------------------------------------------------------- */

static void (*mtl_orig_delete_frame_hook) (struct frame *) = NULL;
static void mtl_detach_resize_observer (NSView *view);

/* Tear down F's Metal state before the platform destroys the frame, so
   that the compositor thread stops presenting it.  */
static void
mtl_delete_frame (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (fd)
    {
      [fd invalidate];
      mtl_detach_resize_observer (FRAME_NS_VIEW (f));
      gfx_free_frame_state (f);
      objc_setAssociatedObject (FRAME_NS_VIEW (f), &mtl_frame_key, nil,
                                OBJC_ASSOCIATION_RETAIN);
    }
  if (mtl_orig_delete_frame_hook)
    mtl_orig_delete_frame_hook (f);
}

static void (*mtl_orig_frame_visible_invisible_hook) (struct frame *, bool)
  = NULL;

/* The opacity that NS gives the window of F: the one that
   ns_set_frame_alpha computes from F's `alpha' parameter, or 1 for a
   frame without that parameter.  */
static CGFloat
mtl_frame_alpha (struct frame *f)
{
  bool highlighted = FRAME_DISPLAY_INFO (f)->highlight_frame == f;
  double alpha = f->alpha[highlighted ? 0 : 1];
  double alpha_min = 1.0;

  if (FLOATP (Vframe_alpha_lower_limit))
    alpha_min = XFLOAT_DATA (Vframe_alpha_lower_limit);
  else if (FIXNUMP (Vframe_alpha_lower_limit))
    alpha_min = XFIXNUM (Vframe_alpha_lower_limit) / 100.0;

  if (alpha < 0.0 || alpha > 1.0)
    return 1;
  if (alpha < alpha_min && alpha_min <= 1.0)
    return alpha_min;
  return alpha;
}

/* Show or hide F as NS does.  A child frame that becomes visible gets
   the backend if its root frame has it: Lisp enables the backend from
   `after-make-frame-functions', which does not run for a child frame
   that is created with that hook bound to nil.  The child frame fades
   in over g_mtl_child_fade seconds, from transparent to the opacity
   that its `alpha' parameter gives it.  */
static void
mtl_frame_visible_invisible (struct frame *f, bool visible)
{
  NSWindow *window = nil;

  if (visible && FRAME_PARENT_FRAME (f) && !mtl_get_frame_data (f)
      && mtl_get_frame_data (root_frame (f)))
    mtl_enable_frame (f);

  if (visible && g_mtl_child_fade > 0 && FRAME_PARENT_FRAME (f)
      && !FRAME_VISIBLE_P (f))
    {
      block_input ();
      window = [FRAME_NS_VIEW (f) window];
      /* End a fade that is still running.  */
      [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0;
        [[window animator] setAlphaValue:0];
      }];
      window.alphaValue = 0;
      unblock_input ();
    }

  if (mtl_orig_frame_visible_invisible_hook)
    mtl_orig_frame_visible_invisible_hook (f, visible);

  if (window)
    {
      CGFloat alpha = mtl_frame_alpha (f);

      block_input ();
      /* The original hook sets the opacity of a frame that takes the
         focus; the fade starts from 0.  */
      window.alphaValue = 0;
      [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = g_mtl_child_fade;
        [[window animator] setAlphaValue:alpha];
      }];
      unblock_input ();
    }
}

/* The NS scroll bars are transparent NSScroller overlays, so the gutter
   behind them shows whatever is in the static texture.  ns_set_*_scroll_bar
   clears that area with ns_clear_frame_area, which targets CoreGraphics, not the
   Metal texture, so on a window split the old text in the new gutter column
   bleeds through until the next full redraw.  Wrap the hooks to queue the scroll
   bar area for clearing.  The hooks run in redisplay's layout phase, before
   update_begin, so there is no active render encoder yet: we record the rect and
   flush it to background at the start of the next cycle (gfx_begin_frame).  Then
   delegate to NS to position the scroller.  Mirrors ns_set_*_scroll_bar. */
static void (*mtl_orig_set_vsb_hook) (struct window *, int, int, int) = NULL;
static void (*mtl_orig_set_hsb_hook) (struct window *, int, int, int) = NULL;

static void
mtl_set_vertical_scroll_bar (struct window *window,
                             int portion, int whole, int position)
{
  struct frame *f = XFRAME (WINDOW_FRAME (window));
  int window_y, window_height;
  window_box (window, ANY_AREA, 0, &window_y, 0, &window_height);
  gfx_queue_clear (f, WINDOW_SCROLL_BAR_AREA_X (window), window_y,
                   WINDOW_SCROLL_BAR_AREA_WIDTH (window), window_height);

  if (mtl_orig_set_vsb_hook)
    mtl_orig_set_vsb_hook (window, portion, whole, position);
}

static void
mtl_set_horizontal_scroll_bar (struct window *window,
                               int portion, int whole, int position)
{
  struct frame *f = XFRAME (WINDOW_FRAME (window));
  int window_x, window_width;
  window_box (window, ANY_AREA, &window_x, 0, &window_width, 0);
  gfx_queue_clear (f, window_x, WINDOW_SCROLL_BAR_AREA_Y (window),
                   window_width, WINDOW_SCROLL_BAR_AREA_HEIGHT (window));

  if (mtl_orig_set_hsb_hook)
    mtl_orig_set_hsb_hook (window, portion, whole, position);
}

/* ---------------------------------------------------------------------------
   Inline video API (called from mtlfns.m).
   --------------------------------------------------------------------------- */

/* Make VP, which may be nil, the video player of FD.  */
static void
mtl_set_video (MtlFrameData *fd, MtlVideoPlayer *vp)
{
  pthread_mutex_lock (&mtl_comp_mutex);
  [fd.videoPlayer shutdown];
  fd.videoPlayer = vp;
  pthread_mutex_unlock (&mtl_comp_mutex);
  [fd requestPresent];
}

bool
mtl_video_open (struct frame *f, const char *path, int x, int y,
                int w, int h, bool loop)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd) return false;

  if (fd.videoPlayer)
    mtl_set_video (fd, nil);

  NSString *ns_path = [NSString stringWithUTF8String:path];
  if (!ns_path) return false;
  NSURL *video_url;
  if ([ns_path hasPrefix:@"https://"] || [ns_path hasPrefix:@"http://"])
    video_url = [NSURL URLWithString:ns_path];
  else
    {
      if (![[NSFileManager defaultManager] fileExistsAtPath:ns_path])
        return false;
      video_url = [NSURL fileURLWithPath:ns_path];
    }

  MtlVideoPlayer *vp =
    [[MtlVideoPlayer alloc] initWithURL:video_url
                                   rect:NSMakeRect (x, y, w, h)
                                   loop:loop];
  if (!vp) return false;
  mtl_set_video (fd, vp);
  [vp release];
  return true;
}

bool
mtl_video_close (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  mtl_set_video (fd, nil);
  return true;
}

bool
mtl_video_set_paused (struct frame *f, bool paused)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  if (paused)
    [fd.videoPlayer.player pause];
  else
    fd.videoPlayer.player.rate = fd.videoPlayer.speed;
  fd.videoPlayer.playing = !paused;
  /* Have the compositor thread notice.  */
  [fd requestPresent];
  return true;
}

bool
mtl_video_set_rect (struct frame *f, int x, int y, int w, int h)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  NSRect r = NSMakeRect (x, y, w, h);
  if (!NSEqualRects (r, fd.videoPlayer.rect))
    {
      pthread_mutex_lock (&mtl_comp_mutex);
      fd.videoPlayer.rect = r;
      pthread_mutex_unlock (&mtl_comp_mutex);
      [fd requestPresent];
    }
  return true;
}

bool
mtl_video_set_clip (struct frame *f, int x, int y, int w, int h)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  NSRect r = NSMakeRect (x, y, w, h);
  if (!NSEqualRects (r, fd.videoPlayer.clipRect))
    {
      pthread_mutex_lock (&mtl_comp_mutex);
      fd.videoPlayer.clipRect = r;
      pthread_mutex_unlock (&mtl_comp_mutex);
      [fd requestPresent];
    }
  return true;
}

/* Total duration of the inline video in seconds, or -1 if there is no
   video or its duration is not known yet (the item is still loading). */
double
mtl_video_duration (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return -1.0;
  AVPlayerItem *item = fd.videoPlayer.player.currentItem;
  if (!item) return -1.0;
  CMTime d = item.duration;
  if (!CMTIME_IS_NUMERIC (d)) return -1.0;
  return CMTimeGetSeconds (d);
}

/* Current playback position of the inline video in seconds, or -1 if
   there is no video. */
double
mtl_video_position (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return -1.0;
  CMTime t = fd.videoPlayer.player.currentTime;
  if (!CMTIME_IS_NUMERIC (t)) return -1.0;
  return CMTimeGetSeconds (t);
}

/* Have the compositor show FD's next video frame as soon as it is
   decoded, also while the video is paused.  AVFoundation seeks and steps
   asynchronously, so look for the frame during the next quarter second.  */
static void
mtl_video_settle (MtlFrameData *fd)
{
  pthread_mutex_lock (&mtl_comp_mutex);
  fd.videoPlayer.settleUntil = CACurrentMediaTime () + 0.25;
  pthread_mutex_unlock (&mtl_comp_mutex);
  [fd requestPresent];
}

/* Seek the inline video to SECS seconds.  The new frame shows even while
   the video is paused.  Returns false if no video. */
bool
mtl_video_seek (struct frame *f, double secs)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  if (secs < 0) secs = 0;
  CMTime t = CMTimeMakeWithSeconds (secs, NSEC_PER_SEC);
  /* Half-frame tolerance: responsive scrubbing without forcing an exact
     (and expensive) frame-accurate seek on every drag step. */
  CMTime tol = CMTimeMakeWithSeconds (0.05, NSEC_PER_SEC);
  [fd.videoPlayer.player seekToTime:t toleranceBefore:tol toleranceAfter:tol];
  mtl_video_settle (fd);
  return true;
}

/* 1 if the inline video is playing, 0 if paused, -1 if there is none. */
int
mtl_video_playing (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return -1;
  return [fd.videoPlayer isPlaying] ? 1 : 0;
}

/* Set the playback rate of the inline video to RATE, which applies at
   once if it is playing and on the next resume if it is paused.  */
bool
mtl_video_set_speed (struct frame *f, double rate)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  fd.videoPlayer.speed = rate;
  if (fd.videoPlayer.playing)
    fd.videoPlayer.player.rate = rate;
  return true;
}

/* Set the audio volume of the inline video, 0.0 to 1.0.  */
bool
mtl_video_set_volume (struct frame *f, double volume)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  fd.videoPlayer.player.volume = volume;
  return true;
}

/* Mute (MUTED true) or unmute the audio of the inline video.  */
bool
mtl_video_set_muted (struct frame *f, bool muted)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  fd.videoPlayer.player.muted = muted;
  return true;
}

/* Pause the inline video and move it COUNT frames forward, or backward
   if COUNT is negative.  Returns false if there is no video or it does
   not support stepping in that direction.  */
bool
mtl_video_step (struct frame *f, int count)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  AVPlayerItem *item = fd.videoPlayer.player.currentItem;
  if (!item || count == 0
      || (count > 0 ? !item.canStepForward : !item.canStepBackward))
    return false;
  [fd.videoPlayer.player pause];
  fd.videoPlayer.playing = NO;
  [item stepByCount:count];
  mtl_video_settle (fd);
  return true;
}

/* Natural (presentation) size of the inline video in pixels.  Returns
   false if there is no video or its size is not known yet. */
bool
mtl_video_size (struct frame *f, double *w, double *h)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.videoPlayer) return false;
  AVPlayerItem *item = fd.videoPlayer.player.currentItem;
  if (!item) return false;
  CGSize sz = item.presentationSize;
  if (sz.width <= 0 || sz.height <= 0) return false;
  *w = sz.width;
  *h = sz.height;
  return true;
}

/* Buffer-switch crossfade: copy the CURRENT static texture into the
   transition snapshot and arm the fade.  Called from Lisp just before
   redisplay paints the new buffer (pre-redisplay-functions), so the
   snapshot still holds the old content. */
bool
mtl_transition_start (struct frame *f, float duration)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.staticTexture || fd.encoder || duration <= 0
      || gfx_blank_p (f))
    return false;

  id<MTLTexture> src = fd.staticTexture;
  id<MTLTexture> snap = fd.transitionTexture;
  if (!snap || snap.width != src.width || snap.height != src.height)
    {
      MTLTextureDescriptor *td = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:src.pixelFormat
                                     width:src.width
                                    height:src.height
                                 mipmapped:NO];
      td.usage = MTLTextureUsageShaderRead;
      td.storageMode = MTLStorageModePrivate;
      snap = [g_device newTextureWithDescriptor:td];
      fd.transitionTexture = snap;
      [snap release];
    }

  id<MTLCommandBuffer> cmd = [g_queue commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
  [blit copyFromTexture:src sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake (0, 0, 0)
             sourceSize:MTLSizeMake (src.width, src.height, 1)
              toTexture:snap destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake (0, 0, 0)];
  [blit endEncoding];
  [cmd commit];

  fd.transitionStart = CACurrentMediaTime ();
  fd.transitionDuration = duration;
  return true;
}

bool
mtl_transition_active_p (struct frame *f)
{
  return [mtl_get_frame_data (f) transitionActive];
}

/* -----------------------------------------------------------------------
   Patch terminal rif — replace NS rendering with Metal for a frame's terminal.
   Called from gpu-enable-for-frame.
   ----------------------------------------------------------------------- */

/* Resize handler: updates CAMetalLayer drawableSize when the
   EmacsView is resized, or when its window comes to a display with
   another scale factor.  Stored as an associated object on the
   EmacsView. */

static const char mtl_resize_obs_key;

@interface MtlResizeObserver : NSObject
@property (nonatomic, assign) CAMetalLayer *layer;   /* not weak: layer owned by MtlFrameData */
@property (nonatomic, assign) struct frame *emacsFrame;
@property (nonatomic, assign) NSView *view;   /* the observed EmacsView */
@end

@implementation MtlResizeObserver

/* Some window's backing properties changed, among them its scale
   factor.  A window that moves to another display keeps its size, so
   the view's frame does not change.  */
- (void)backingChanged:(NSNotification *)notification
{
  if (self.view && notification.object == self.view.window)
    [self observeValueForKeyPath:@"frame" ofObject:self.view
                          change:nil context:NULL];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)ctx
{
  (void)change; (void)ctx;
  NSView *view = (NSView *)object;
  NSSize sz = view.bounds.size;

  /* The view moved to another NSWindow: re-read backing scale factor */
  if ([keyPath isEqualToString:@"window"])
    {
      NSWindow *win = view.window;
      if (win && self.layer)
        {
          CGFloat scale = win.backingScaleFactor;
          self.layer.contentsScale = scale;
          self.layer.drawableSize  = CGSizeMake (sz.width * scale, sz.height * scale);
          self.layer.frame = view.bounds;
          if (self.emacsFrame) SET_FRAME_GARBAGED (self.emacsFrame);
        }
      return;
    }

  if (self.layer)
    {
      CGFloat scale = view.window
        ? view.window.backingScaleFactor
        : [[NSScreen mainScreen] backingScaleFactor];
      self.layer.contentsScale = scale;
      self.layer.drawableSize  = CGSizeMake (sz.width  * scale,
                                              sz.height * scale);
      self.layer.frame = view.bounds;
    }

  /* Only the layer geometry is ours to manage: the EmacsView's own
     resize path already drives Emacs's change_frame_size machinery.
     Writing FRAME_PIXEL_* here would bypass it.  */
  if (self.emacsFrame)
    SET_FRAME_GARBAGED (self.emacsFrame);
}

@end

/* The window of F to mark as the selected one, or NULL if F should not
   mark any: only the frame with the input focus does (or the root of
   the focused child frame).  While the minibuffer is selected, that is
   the window it was entered from.  */
static struct window *
mtl_marked_window (struct frame *f)
{
  struct frame *focus = FRAME_DISPLAY_INFO (f)->ns_focus_frame;
  if (!focus || root_frame (focus) != f)
    return NULL;

  Lisp_Object window = f->selected_window;
  if (MINI_WINDOW_P (XWINDOW (window)))
    window = minibuf_selected_window;
  if (!WINDOW_LIVE_P (window) || WINDOW_XFRAME (XWINDOW (window)) != f)
    return NULL;
  return XWINDOW (window);
}

/* The rect of window W of F in frame pixels, without W's dividers.
   Where W touches the frame's internal border, the rect extends up to
   OUTSET pixels into it.  */
static NSRect
mtl_window_rect (struct frame *f, struct window *w, int outset)
{
  int ib = FRAME_INTERNAL_BORDER_WIDTH (f);
  int x0 = WINDOW_LEFT_EDGE_X (w), y0 = WINDOW_TOP_EDGE_Y (w);
  int x1 = WINDOW_RIGHT_EDGE_X (w), y1 = WINDOW_BOTTOM_EDGE_Y (w);

  outset = MIN (ib, outset);
  bool right = x1 == FRAME_PIXEL_WIDTH (f) - ib;
  bool bottom = y1 == FRAME_PIXEL_HEIGHT (f) - ib;
  x1 += right ? outset : - WINDOW_RIGHT_DIVIDER_WIDTH (w);
  y1 += bottom ? outset : - WINDOW_BOTTOM_DIVIDER_WIDTH (w);
  if (x0 == ib) x0 -= outset;
  if (y0 == ib + FRAME_TOP_MARGIN_HEIGHT (f)) y0 -= outset;
  return NSMakeRect (x0, y0, x1 - x0, y1 - y0);
}

/* The window that mtl_marked_window returned last for any frame, NULL
   results aside.  To compare with only: it may have been deleted.  */
static struct window *mtl_marked_last;

void
mtl_update_window_border (struct frame *f, bool force)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd) return;

  bool dim = g_mtl_window_dim > 0;
  struct window *w = mtl_marked_window (f);
  NSRect r = NSZeroRect, d = NSZeroRect, lit = NSZeroRect;
  /* The border uses the frame's internal border where the window touches
     it, so that less of the window is covered.  */
  if (w && fd.borderWidth > 0)
    r = mtl_window_rect (f, w, fd.borderWidth);
  if (w && dim)
    {
      d = mtl_window_rect (f, XWINDOW (FRAME_ROOT_WINDOW (f)), INT_MAX);
      lit = mtl_window_rect (f, w, INT_MAX);
    }
  /* A window flashes when it is marked instead of another one, and the
     flash follows a change of the window's position or size.  */
  bool flash = false;
  double now = CACurrentMediaTime ();
  if (w && w != mtl_marked_last)
    {
      if (g_mtl_window_flash > 0 && g_mtl_window_flash_opacity > 0
          && mtl_marked_last)
        {
          fd.flashRect = mtl_window_rect (f, w, INT_MAX);
          fd.flashStart = now;
          fd.flashDuration = g_mtl_window_flash;
          fd.flashOpacity = g_mtl_window_flash_opacity;
          flash = true;
        }
      else if (now < fd.flashStart + fd.flashDuration)
        {
          /* End the flash of the window that was marked before.  */
          fd.flashDuration = 0;
          flash = true;
        }
      mtl_marked_last = w;
    }
  else if (w && now < fd.flashStart + fd.flashDuration)
    {
      NSRect fr = mtl_window_rect (f, w, INT_MAX);
      flash = !NSEqualRects (fr, fd.flashRect);
      fd.flashRect = fr;
    }
  if (NSEqualRects (r, fd.borderRect) && NSEqualRects (d, fd.dimRect)
      && NSEqualRects (lit, fd.litRect)
      && (!force || !(w && (fd.borderWidth > 0 || dim))) && !flash)
    return;
  fd.borderRect = r;
  fd.dimRect = d;
  fd.litRect = lit;
  if (FRAME_VISIBLE_P (f))
    [fd requestPresent];
}

/* Echo area updates also run outside of redisplay, where the selected
   window can be a temporary one.  */
static void
mtl_update_end (struct frame *f)
{
  if (redisplaying_p)
    mtl_update_window_border (f, false);
  gfx_update_end (f);
}

/* One copy of the NS rif, patched with our Metal drawing functions.
   Allocated once when mtl_patch_terminal_rif is first called.
   Only the drawing functions are replaced.  */
static struct redisplay_interface *mtl_ns_rif_copy = NULL;

void
mtl_patch_terminal_rif (struct frame *f)
{
  struct terminal *term = FRAME_TERMINAL (f);
  if (!term || !term->rif) return;

  /* Build a patched copy of the NS rif (once per process lifetime).
     All NS management/frame functions are preserved; only pixel-drawing
     functions are replaced with Metal equivalents. */
  if (!mtl_ns_rif_copy)
    {
      /* Capture the ORIGINAL NS implementations first: the policy
         delegates to them for frames the GPU backend is not enabled on
         (tooltips, frames without gpu-enable-for-frame and their child frames).  */
      gfx_fallback.rif = term->rif;

      mtl_ns_rif_copy = xmalloc (sizeof (struct redisplay_interface));
      *mtl_ns_rif_copy = *term->rif;  /* copy all NS functions as baseline */

      /* Override only the functions that perform pixel drawing.
         Everything else (frame_parm_handlers, produce_glyphs, etc.)
         stays as the NS implementation — frame management must work. */
      mtl_ns_rif_copy->write_glyphs                  = gfx_write_glyphs;
      mtl_ns_rif_copy->scroll_run_hook               = gfx_scroll_run;
      mtl_ns_rif_copy->after_update_window_line_hook  = gfx_after_update_window_line;
      mtl_ns_rif_copy->flush_display                 = gfx_flush_display;
      mtl_ns_rif_copy->draw_fringe_bitmap            = gfx_draw_fringe_bitmap;
      mtl_ns_rif_copy->define_fringe_bitmap          = gfx_define_fringe_bitmap;
      mtl_ns_rif_copy->destroy_fringe_bitmap         = gfx_destroy_fringe_bitmap;
      mtl_ns_rif_copy->compute_glyph_string_overhangs= gfx_compute_glyph_string_overhangs;
      mtl_ns_rif_copy->draw_glyph_string             = gfx_draw_glyph_string;
      mtl_ns_rif_copy->clear_frame_area              = gfx_clear_frame_area;
      mtl_ns_rif_copy->clear_under_internal_border   = gfx_clear_under_internal_border;
      mtl_ns_rif_copy->draw_window_cursor            = gfx_draw_window_cursor;
      mtl_ns_rif_copy->draw_vertical_window_border   = gfx_draw_vertical_window_border;
      mtl_ns_rif_copy->draw_window_divider           = gfx_draw_window_divider;
      mtl_ns_rif_copy->shift_glyphs_for_insert       = gfx_shift_glyphs_for_insert;
      /* show_hourglass, hide_hourglass, default_font_parameter: keep NS versions */
    }

  term->rif = mtl_ns_rif_copy;

  /* Patch render cycle hooks so Metal manages the frame pixel lifecycle.
     The NS backend's update_begin calls [view lockFocus] for CoreGraphics;
     we bypass that entirely and use Metal command buffers instead. */
  if (term->update_begin_hook != gfx_update_begin)
    {
      /* Same for the terminal hooks (guarded: this function runs again
         on every gpu-enable-for-frame).  */
      gfx_fallback.update_begin     = term->update_begin_hook;
      gfx_fallback.update_end       = term->update_end_hook;
      gfx_fallback.clear_frame      = term->clear_frame_hook;
      gfx_fallback.frame_up_to_date = term->frame_up_to_date_hook;
    }
  term->update_begin_hook     = gfx_update_begin;
  term->update_end_hook       = mtl_update_end;
  term->clear_frame_hook      = gfx_clear_frame;
  term->frame_up_to_date_hook = gfx_frame_up_to_date;

  if (term->delete_frame_hook != mtl_delete_frame)
    {
      mtl_orig_delete_frame_hook = term->delete_frame_hook;
      term->delete_frame_hook = mtl_delete_frame;
    }

  if (term->frame_visible_invisible_hook != mtl_frame_visible_invisible)
    {
      mtl_orig_frame_visible_invisible_hook
        = term->frame_visible_invisible_hook;
      term->frame_visible_invisible_hook = mtl_frame_visible_invisible;
    }

  /* Wrap the scroll bar hooks so the gutter is cleared in the Metal static
     texture (not just CoreGraphics) when windows are split or re-laid out. */
  if (term->set_vertical_scroll_bar_hook != mtl_set_vertical_scroll_bar)
    {
      mtl_orig_set_vsb_hook = term->set_vertical_scroll_bar_hook;
      term->set_vertical_scroll_bar_hook = mtl_set_vertical_scroll_bar;
    }
  if (term->set_horizontal_scroll_bar_hook != mtl_set_horizontal_scroll_bar)
    {
      mtl_orig_set_hsb_hook = term->set_horizontal_scroll_bar_hook;
      term->set_horizontal_scroll_bar_hook = mtl_set_horizontal_scroll_bar;
    }

  /* Install a KVO observer so the Metal layer tracks EmacsView size changes.
     When the user resizes the window, the CAMetalLayer drawableSize updates
     automatically without requiring an explicit Emacs resize event. */
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (fd)
    {
      NSView *view = FRAME_NS_VIEW (f);
      mtl_detach_resize_observer (view);
      MtlResizeObserver *obs = [[MtlResizeObserver alloc] init];
      obs.layer      = fd.metalLayer;
      obs.emacsFrame = f;

      /* Observe 'frame' changes on the view (triggers on resize) */
      [view addObserver:obs forKeyPath:@"frame"
                 options:NSKeyValueObservingOptionNew context:NULL];

      /* Store the observer as associated object to keep it alive;
         mtl_detach_resize_observer removes it.  */
      objc_setAssociatedObject (view, &mtl_resize_obs_key,
                                 obs, OBJC_ASSOCIATION_RETAIN);
      [obs release];

      /* The view moves to another NSWindow, as non-native fullscreen
         does.  */
      [view addObserver:obs forKeyPath:@"window"
                 options:NSKeyValueObservingOptionNew context:NULL];

      /* The backing properties of the view's window, whichever window
         that is when the notification arrives.  The observer has a
         selector: one with a block returns a token that must be kept,
         and dropping it has crashed on macOS 26.5.  */
      obs.view = view;
      [[NSNotificationCenter defaultCenter]
        addObserver:obs selector:@selector (backingChanged:)
               name:NSWindowDidChangeBackingPropertiesNotification
             object:nil];
    }
}

/* Make F draw with Metal.  Return false if the Metal layer cannot be
   set up.  */
bool
mtl_enable_frame (struct frame *f)
{
  block_input ();
  MtlFrameData *fd = mtl_setup_frame (f);
  unblock_input ();
  if (!fd)
    return false;

  /* Redirect the drawing of F's terminal (draw_glyph_string,
     draw_window_cursor and so on) from NS to the Metal driver.  The NS
     terminal still handles events, menus and scroll bars.  */
  mtl_patch_terminal_rif (f);

  [fd beginFrame];
  [fd endFrame];

  /* Warm the glyph atlas with printable ASCII for the default face, so
     that the first big redraw does not rasterize everything at once.
     This follows the first beginFrame, which sets the scale the glyphs
     are rasterized at.  */
  mtl_warm_glyph_cache (f);

  SET_FRAME_GARBAGED (f);
  return true;
}

static void
mtl_detach_resize_observer (NSView *view)
{
  MtlResizeObserver *obs = objc_getAssociatedObject (view, &mtl_resize_obs_key);
  if (!obs)
    return;
  [view removeObserver:obs forKeyPath:@"frame"];
  [view removeObserver:obs forKeyPath:@"window"];
  [[NSNotificationCenter defaultCenter] removeObserver:obs];
  obs.view = nil;
  obs.layer = nil;
  obs.emacsFrame = NULL;
  objc_setAssociatedObject (view, &mtl_resize_obs_key, nil,
                            OBJC_ASSOCIATION_RETAIN);
}

static void
mtl_fill_rect_enc (id<MTLRenderCommandEncoder> enc,
                    float x, float y, float w, float h,
                    unsigned long color, float sw, float sh)
{
  mtl_fill_rect_alpha_enc (enc, x, y, w, h, color, 1, sw, sh);
}

static void
mtl_fill_rect_alpha_enc (id<MTLRenderCommandEncoder> enc,
                          float x, float y, float w, float h,
                          unsigned long color, float a, float sw, float sh)
{
  if (!g_rect_pipeline || w <= 0 || h <= 0) return;
  float r, g, b;
  unpack_color (color, &r, &g, &b);
  MtlUniforms u = { sw, sh };
  [enc setVertexBytes:&u length:sizeof(u) atIndex:1];
  float x1=x+w, y1=y+h;
  MtlRectVertex v[6] = {
    {x,y,r,g,b,a},{x1,y,r,g,b,a},{x,y1,r,g,b,a},
    {x1,y,r,g,b,a},{x1,y1,r,g,b,a},{x,y1,r,g,b,a},
  };
  [enc setRenderPipelineState:g_rect_pipeline];
  [enc setVertexBytes:v length:sizeof(v) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

#endif /* HAVE_MTL */
