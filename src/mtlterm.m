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
#include "gfxcanvas.h"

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
/* The shader of GFX_CURSOR_SHADER.  Guarded by the compositor lock.  */
static id<MTLRenderPipelineState> g_shader_pipeline = nil;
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

/* Additional global pipeline state */
static id<MTLRenderPipelineState> g_blit_pipeline     = nil;

/* -----------------------------------------------------------------------
   Compositor thread.

   The main thread draws into each frame's static texture and publishes
   a scene.  The compositor thread blits the texture of the scene to a
   drawable, draws the video and the overlays of gfxcomp.c on top and
   presents.  It advances the cursor effects itself, so they run while
   the main thread is busy, and it alone waits for drawables.

   The compositor lock guards the video player and the shared instance
   variables of each MtlFrameData, and mtl_comp_frames.  Callbacks from
   Core Animation and Metal must not take it, see gfx_comp_mutex.
   ----------------------------------------------------------------------- */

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

static void mtl_comp_register (MtlFrameData *fd);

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

/* The input of blit_vertex.  */
static MTLVertexDescriptor *
mtl_blit_vertices (void)
{
  MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
  vd.attributes[0].format = MTLVertexFormatFloat2; /* position */
  vd.attributes[0].offset = 0;
  vd.attributes[0].bufferIndex = 0;
  vd.attributes[1].format = MTLVertexFormatFloat2; /* texCoord */
  vd.attributes[1].offset = 8;
  vd.attributes[1].bufferIndex = 0;
  vd.layouts[0].stride = 16;
  return vd;
}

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
    pd.vertexDescriptor = mtl_blit_vertices ();

    g_blit_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_blit_pipeline) NSLog(@"emacs-mtl: blit pipeline error: %@", err);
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

  /* Register the Metal implementation of the gfx driver vtable
     (the neutral policy in gfxterm.c draws through it).  */
  if (!gfx_drv && gfx_latency_on_p ())
    mtl_gfx_driver.watch_input (true);
  gfx_drv = &mtl_gfx_driver;

  objc_setAssociatedObject (view, &mtl_frame_key,
                             fd, OBJC_ASSOCIATION_RETAIN);
  mtl_comp_register (fd);
  [fd release];
  return fd;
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
   Latency log (gpu-latency-log), see gfxcomp.h.
   ----------------------------------------------------------------------- */

static id mtl_latency_monitor;

static void
mtl_drv_watch_input (bool on)
{
  if (on)
    {
      NSEventMask mask = NSEventMaskKeyDown | NSEventMaskScrollWheel;
      mtl_latency_monitor
        = [[NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                 handler:^(NSEvent *e) {
            gfx_latency_note_input (e.timestamp);
            return e;
          }] retain];
    }
  else
    {
      [NSEvent removeMonitor:mtl_latency_monitor];
      [mtl_latency_monitor release];
      mtl_latency_monitor = nil;
    }
}

/* A sample that waits for its presented time and its GPU times, which
   two handlers on different threads supply.  */
struct mtl_latency_pending
{
  struct gfx_latency_sample sample;
  atomic_int parts;             /* how many of the two it has */
};

/* One of the two handlers has filled in its part of P.  After the
   second one, store the sample and free P.  */
static void
mtl_latency_finish (struct mtl_latency_pending *p)
{
  if (atomic_fetch_add (&p->parts, 1) == 1)
    {
      gfx_latency_record (&p->sample);
      free (p);
    }
}

/* -----------------------------------------------------------------------
   @implementation MtlVideoPlayer (inline video)
   ----------------------------------------------------------------------- */

/* Return the value of the property `orientation' of a player of TRACK,
   which can be nil.  The pictures of a phone that was held upright, for
   example, are stored lying on their side.  */
static CGAffineTransform
mtl_video_orientation (AVAssetTrack *track)
{
  CGSize size = track.naturalSize;
  if (!(size.width > 0 && size.height > 0))
    return CGAffineTransformIdentity;
  CGAffineTransform turn = track.preferredTransform;
  CGRect r = CGRectApplyAffineTransform ((CGRect) { .size = size }, turn);
  CGAffineTransform t
    = CGAffineTransformMake (r.size.width, 0, 0, r.size.height,
                             r.origin.x, r.origin.y);
  t = CGAffineTransformConcat (t, CGAffineTransformInvert (turn));
  return CGAffineTransformConcat
    (t, CGAffineTransformMakeScale (1 / size.width, 1 / size.height));
}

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

  if (@available (macOS 12.0, *))
    [item.asset loadTracksWithMediaType:AVMediaTypeVideo
                      completionHandler:^(NSArray<AVAssetTrack *> *tracks,
                                          NSError *error) {
        (void) error;
        self.orientation = mtl_video_orientation (tracks.firstObject);
      }];
  else
    self.orientation = CGAffineTransformIdentity;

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
  CGAffineTransform o = self.orientation;
  if (!self.output || (o.a == 0 && o.b == 0))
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
  if ([self hasNewFrame])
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

@interface MtlFrameData ()
- (void)publish;
- (void)commitAndPublish:(BOOL)publish;
- (void)invalidate;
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

/* The overlays of a present on their way to the encoder.  */
struct mtl_overlays
{
  id<MTLRenderCommandEncoder> enc;
  NSSize size;                  /* of the layer, in logical pixels */
  id<MTLTexture> target, snapshot;
  /* Quads of a single color that were not encoded yet.  Metal takes up
     to 4 KB of vertices this way.  */
  MtlRectVertex vertices[28 * 6];
  int count;
};

static void
mtl_flush_overlays (struct mtl_overlays *o)
{
  if (o->count == 0)
    return;
  [o->enc setRenderPipelineState:g_rect_pipeline];
  [o->enc setVertexBytes:o->vertices
                  length:o->count * sizeof *o->vertices
                 atIndex:0];
  [o->enc drawPrimitives:MTLPrimitiveTypeTriangle
             vertexStart:0 vertexCount:o->count];
  o->count = 0;
}

/* The callback of gfx_comp_draw.  */
static void
mtl_draw_overlay (void *data, const struct gfx_quad *q)
{
  static const int corners[6] = { 0, 1, 2, 0, 2, 3 };
  struct mtl_overlays *o = data;

  if (q->kind == GFX_QUAD_COLOR)
    {
      if (o->count == countof (o->vertices))
        mtl_flush_overlays (o);
      for (int i = 0; i < 6; i++)
        o->vertices[o->count++]
          = (MtlRectVertex) { q->x[corners[i]], q->y[corners[i]],
                              q->r, q->g, q->b, q->a };
      return;
    }

  mtl_flush_overlays (o);
  float w = o->size.width, h = o->size.height;
  if (q->kind == GFX_QUAD_SNAPSHOT)
    {
      struct { float x, y, u, v, a; } vertices[6];
      for (int i = 0; i < 6; i++)
        {
          float x = q->x[corners[i]], y = q->y[corners[i]];
          vertices[i].x = x;
          vertices[i].y = y;
          vertices[i].u = x / w;
          vertices[i].v = y / h;
          vertices[i].a = 1;
        }
      [o->enc setRenderPipelineState:g_snapshot_pipeline];
      [o->enc setBlendColorRed:0 green:0 blue:0 alpha:q->a];
      [o->enc setVertexBytes:vertices length:sizeof vertices atIndex:0];
      [o->enc setFragmentTexture:o->snapshot atIndex:0];
    }
  else
    {
      struct { float x, y, u, v; } vertices[6];
      for (int i = 0; i < 6; i++)
        {
          float u = q->x[corners[i]] / w, v = q->y[corners[i]] / h;
          vertices[i].x = u * 2 - 1;
          vertices[i].y = 1 - v * 2;
          vertices[i].u = u;
          vertices[i].v = v;
        }
      [o->enc setRenderPipelineState:g_blit_pipeline];
      [o->enc setVertexBytes:vertices length:sizeof vertices atIndex:0];
      [o->enc setFragmentTexture:o->target atIndex:0];
    }
  [o->enc setFragmentSamplerState:g_nearest_sampler atIndex:0];
  [o->enc drawPrimitives:MTLPrimitiveTypeTriangle
             vertexStart:0 vertexCount:6];
}

/* RECT, in the logical pixels of a frame of SIZE, as a scissor rectangle
   for TARGET, which shows all of the frame.  */
static MTLScissorRect
mtl_scissor (NSRect rect, NSSize size, id<MTLTexture> target)
{
  long tw = (long) target.width, th = (long) target.height;
  double sx = size.width  > 0 ? tw / size.width  : 1.0;
  double sy = size.height > 0 ? th / size.height : 1.0;
  long x0 = MAX (0, MIN (lround (NSMinX (rect) * sx), tw));
  long y0 = MAX (0, MIN (lround (NSMinY (rect) * sy), th));
  long x1 = MAX (x0, MIN (lround (NSMaxX (rect) * sx), tw));
  long y1 = MAX (y0, MIN (lround (NSMaxY (rect) * sy), th));
  if (x0 == x1 || y0 == y1)
    return (MTLScissorRect) { 0, 0, 1, 1 };
  return (MTLScissorRect) { x0, y0, x1 - x0, y1 - y0 };
}

/* A texture of PICTURE of S, which reads the memory of the source.  */
static id<MTLTexture>
mtl_picture_texture (struct gfx_source *s,
                     const struct emacs_canvas_picture *picture)
{
  if (!s->driver_data)
    s->driver_data
      = [g_device newBufferWithBytesNoCopy:s->src->memory
                                    length:s->src->memory_size
                                   options:MTLResourceStorageModeShared
                               deallocator:nil];
  MTLTextureDescriptor *td = [MTLTextureDescriptor
    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                 width:picture->width
                                height:picture->height
                             mipmapped:NO];
  td.usage = MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  return [[(id<MTLBuffer>) s->driver_data
            newTextureWithDescriptor:td
                              offset:((const char *) picture->pixels
                                      - (const char *) s->src->memory)
                         bytesPerRow:picture->stride] autorelease];
}

/* Draw the newest pictures of the canvases in C with ENC, an encoder of
   CMD, to TARGET, which shows a frame of SIZE.  The compositor lock is
   held.  */
static void
mtl_draw_canvases (struct gfx_comp *c, id<MTLRenderCommandEncoder> enc,
                   id<MTLCommandBuffer> cmd, NSSize size,
                   id<MTLTexture> target, double now)
{
  if (c->place_count == 0 || !g_image_pipeline)
    return;

  [enc setRenderPipelineState:g_image_pipeline];
  for (int i = 0; i < c->place_count; i++)
    {
      struct gfx_canvas_place *place = &c->places[i];
      struct gfx_canvas_picture *p = gfx_canvas_take (place, now);
      if (!p)
        continue;
      [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
          (void) cb;
          dispatch_async (dispatch_get_global_queue
                          (QOS_CLASS_USER_INTERACTIVE, 0), ^{
            gfx_comp_lock ();
            gfx_canvas_release (p);
            gfx_comp_unlock ();
          });
        }];

      typedef struct { float x, y, u, v, a; } ImgVert;
      float x0 = place->rect.x, x1 = x0 + place->rect.width;
      float y0 = place->rect.y, y1 = y0 + place->rect.height;
      ImgVert verts[6] = {
        {x0,y0, 0,0,1}, {x1,y0, 1,0,1}, {x0,y1, 0,1,1},
        {x1,y0, 1,0,1}, {x1,y1, 1,1,1}, {x0,y1, 0,1,1},
      };
      /* Pixel by pixel if the sizes are the same.  */
      double scale = size.width > 0 ? target.width / size.width : 1.0;
      BOOL same = (fabs (place->rect.width * scale - p->picture.width) < 1
                   && fabs (place->rect.height * scale
                            - p->picture.height) < 1);
      NSRect clip = NSMakeRect (place->clip.x, place->clip.y,
                                place->clip.width, place->clip.height);
      [enc setScissorRect:mtl_scissor (clip, size, target)];
      [enc setVertexBytes:verts length:sizeof verts atIndex:0];
      [enc setFragmentTexture:mtl_picture_texture (place->source, &p->picture)
                      atIndex:0];
      [enc setFragmentSamplerState:same ? g_nearest_sampler : g_sampler
                           atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle
              vertexStart:0 vertexCount:6];
    }
  [enc setScissorRect:(MTLScissorRect) { 0, 0, target.width, target.height }];
}

@implementation MtlFrameData
{
  /* The overlays.  */
  struct gfx_comp comp;

  /* What follows is guarded by the compositor lock, like the video
     player.  */

  /* The textures that go with comp.scene, retained.  */
  id<MTLTexture> sceneTexture, sceneSnapshot;
  BOOL dead;                    /* the frame was deleted */

  /* Serial and time of the last present queued, and the serial of the
     last one reported to have reached the screen.  */
  uint64_t presentSerial, presentedSerial;
  double presentTime;
}

- (struct gfx_comp *)comp
{
  return &comp;
}

/* May run on any thread, after -invalidate.  */
- (void)dealloc
{
  self.uniformBuffer = nil;
  self.staticTexture = nil;
  self.scratchTexture = nil;
  self.snapshotTexture = nil;
  self.videoPlayer = nil;
  [sceneTexture release];
  [sceneSnapshot release];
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

  gfx_comp_lock ();
  dead = YES;
  gfx_forget_canvases (&comp);
  [self.videoPlayer shutdown];
  self.videoPlayer = nil;
  self.metalLayer = nil;
  [mtl_comp_frames removeObject:self];
  gfx_comp_unlock ();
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

  gfx_comp_drawn (&comp);
  [self commitAndPublish:present];
}

/* Commit the drawing recorded in cmdBuf, and publish the result if
   PUBLISH.  Both happen under the compositor lock, so that a present
   shows either the previous scene with the previous drawing or the new
   scene with the new one.  */
- (void)commitAndPublish:(BOOL)publish
{
  gfx_comp_lock ();
  [self.cmdBuf commit];
  self.cmdBuf = nil;
  if (publish)
    [self publish];
  else
    {
      gfx_comp_hold (&comp);
      self.needsPresent = YES;
    }
  gfx_comp_unlock ();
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
  NSSize size = self.metalLayer.frame.size;
  comp.next.width = size.width;
  comp.next.height = size.height;

  NSInteger fps = 0;
  if (@available (macOS 12.0, *))
    fps = FRAME_NS_VIEW (self.emacsFrame).window.screen
            .maximumFramesPerSecond;
  comp.next.interval = 1.0 / (fps > 0 ? fps : 60);

  gfx_comp_publish (&comp, self.emacsFrame);
  if (comp.next.fade_duration == 0)
    self.snapshotTexture = nil;
  mtl_set_texture (&sceneTexture, self.staticTexture);
  mtl_set_texture (&sceneSnapshot, self.snapshotTexture);

  self.needsPresent = NO;
  [NSObject cancelPreviousPerformRequestsWithTarget:self
                                           selector:@selector (presentHeld)
                                             object:nil];
  pthread_cond_signal (&mtl_comp_cond);
}

- (void)requestPresent
{
  if (self.encoder)
    return;
  gfx_comp_lock ();
  if (!self.needsPresent)
    comp.requested = YES;
  [self publish];
  gfx_comp_unlock ();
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

/* The methods below run on the compositor thread, with the compositor
   lock held.  */

/* Return when the frame wants its next present, INFINITY for not before
   something changes.  */
- (double)due
{
  if (dead || !sceneTexture
      || !(gfx_comp_changed_p (&comp)
           || comp.wake < gfx_canvas_active (&comp)
           || self.videoPlayer.playing
           || comp.wake < self.videoPlayer.settleUntil))
    return INFINITY;
  double t = gfx_comp_due (&comp);
  if (presentSerial - presentedSerial >= MTL_PRESENTS_QUEUED)
    t = MAX (t, presentTime + MTL_PRESENT_STALE);
  return t;
}

/* Return whether a present at NOW would differ from the last one.  If
   not, look again one animation frame later, or sooner for a canvas,
   whose pictures do not come in step with the display.  */
- (BOOL)changedAt:(double)now
{
  if (gfx_comp_changed_p (&comp) || [self.videoPlayer hasNewFrame])
    return YES;
  comp.wake = now + (now < gfx_canvas_active (&comp)
                     ? comp.scene.interval / 8 : comp.scene.interval);
  return NO;
}

- (void)postponeUntil:(double)time
{
  comp.wake = time;
}

/* Advance the cursor effects to NOW, draw the scene with its overlays to
   DRAWABLE and present it.  */
- (void)presentOn:(id<CAMetalDrawable>)drawable at:(double)now
{
  NSSize sz = NSMakeSize (comp.scene.width, comp.scene.height);
  unsigned why = gfx_comp_step (&comp, now);
  if ([self.videoPlayer hasNewFrame])
    why |= GFX_DUE_VIDEO;

  MTL_SEQ ("PRESENT layer=%.0fx%.0f drawable=%lux%lu static=%lux%lu",
           sz.width, sz.height,
           (unsigned long) drawable.texture.width,
           (unsigned long) drawable.texture.height,
           (unsigned long) sceneTexture.width,
           (unsigned long) sceneTexture.height);

  id<MTLCommandBuffer> cmd = [g_queue commandBuffer];

  uint64_t serial = ++presentSerial;
  presentTime = now;
  if (@available (macOS 10.15.4, *))
    {
      /* With the latency log on, the sample is stored once the
         drawable was presented and the command buffer has completed,
         in whichever order.  */
      struct mtl_latency_pending *pending
        = gfx_latency_on_p () ? calloc (1, sizeof *pending) : NULL;
      if (pending)
        {
          pending->sample = (struct gfx_latency_sample)
            { .input = comp.scene.latency_input,
              .draw = comp.scene.latency_draw,
              .queued = now, .reasons = why };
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
          gfx_comp_lock ();
          if (presentedSerial < serial)
            presentedSerial = serial;
          pthread_cond_signal (&mtl_comp_cond);
          gfx_comp_unlock ();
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

  /* Blit static Emacs content */
  {
    typedef struct { float x, y, u, v; } BlitVert;
    BlitVert verts[6] = {
      {-1,-1,0,1},{1,-1,1,1},{-1,1,0,0},
      {1,-1,1,1},{1,1,1,0},{-1,1,0,0},
    };
    /* Use nearest sampler for pixel-perfect blit (no blur on text) */
    [enc setRenderPipelineState:g_blit_pipeline];
    [enc setVertexBytes:verts length:sizeof(verts) atIndex:0];
    [enc setFragmentTexture:sceneTexture atIndex:0];
    [enc setFragmentSamplerState:g_nearest_sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
  }

  struct gfx_shader_uniforms shader;
  struct gfx_rect area;
  if (g_shader_pipeline
      && gfx_comp_shader (&comp, now, drawable.texture.width,
                          drawable.texture.height, &shader, &area))
    {
      /* The triangles, texture and coordinates of the blit are still
         set.  */
      shader.min_alpha = self.metalLayer.opaque;
      [enc setScissorRect:(MTLScissorRect) { area.x, area.y,
                                             area.width, area.height }];
      [enc setRenderPipelineState:g_shader_pipeline];
      [enc setFragmentBytes:&shader length:sizeof shader atIndex:1];
      [enc setFragmentSamplerState:g_sampler atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
      [enc setFragmentBytes:&uniforms length:sizeof uniforms atIndex:1];
      [enc setScissorRect:(MTLScissorRect) { 0, 0, drawable.texture.width,
                                             drawable.texture.height }];
    }

  mtl_draw_canvases (&comp, enc, cmd, sz, drawable.texture, now);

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
            [enc setScissorRect:mtl_scissor (cr, sz, drawable.texture)];

          typedef struct { float x, y, u, v, a; } ImgVert;
          NSRect vr = vp.rect;
          float x0 = NSMinX (vr), y0 = NSMinY (vr);
          float x1 = NSMaxX (vr), y1 = NSMaxY (vr);
          ImgVert verts[6] = {
            {x0,y0, 0,0,1}, {x1,y0, 1,0,1}, {x0,y1, 0,1,1},
            {x1,y0, 1,0,1}, {x1,y1, 1,1,1}, {x0,y1, 0,1,1},
          };
          CGAffineTransform turn = vp.orientation;
          for (int i = 0; i < 6; i++)
            {
              CGPoint p = CGPointApplyAffineTransform
                (CGPointMake (verts[i].u, verts[i].v), turn);
              verts[i].u = p.x;
              verts[i].v = p.y;
            }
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

  struct mtl_overlays overlays = { .enc = enc, .size = sz,
                                   .target = sceneTexture,
                                   .snapshot = sceneSnapshot };
  gfx_comp_draw (&comp, now, mtl_draw_overlay, &overlays);
  mtl_flush_overlays (&overlays);

  [enc endEncoding];
  [cmd presentDrawable:drawable];
  [cmd commit];
  gfx_comp_presented (&comp, now);
}

@end

/* Wait for mtl_comp_cond, for at most SECS seconds.  */
static void
mtl_comp_wait (double secs)
{
  if (isinf (secs))
    pthread_cond_wait (&mtl_comp_cond, &gfx_comp_mutex);
  else if (secs > 0)
    {
      struct timespec ts;
      ts.tv_sec = (time_t) secs;
      ts.tv_nsec = (long) ((secs - (double) ts.tv_sec) * 1e9);
      pthread_cond_timedwait_relative_np (&mtl_comp_cond, &gfx_comp_mutex,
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
        gfx_comp_lock ();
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
            gfx_comp_unlock ();
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            gfx_comp_lock ();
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
        gfx_comp_unlock ();
      }
  return NULL;
}

/* Have the compositor thread present FD from now on.  */
static void
mtl_comp_register (MtlFrameData *fd)
{
  gfx_comp_lock ();
  if (!mtl_comp_frames)
    {
      mtl_comp_frames = [[NSMutableArray alloc] init];
      pthread_t thread;
      if (pthread_create (&thread, NULL, mtl_comp_run, NULL) != 0)
        emacs_abort ();
      pthread_detach (thread);
    }
  [mtl_comp_frames addObject:fd];
  gfx_comp_unlock ();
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

static struct gfx_comp *
mtl_drv_comp (struct frame *f)
{
  return [mtl_get_frame_data (f) comp];
}

static double
mtl_drv_now (void)
{
  return CACurrentMediaTime ();
}

static struct frame *
mtl_drv_focus_frame (struct frame *f)
{
  return FRAME_DISPLAY_INFO (f)->ns_focus_frame;
}

/* Draw the canvases of FD over TEXTURE, a copy of its static texture, with
   CMD.  The compositor lock is held.  */
static void
mtl_draw_canvases_over (MtlFrameData *fd, id<MTLCommandBuffer> cmd,
                        id<MTLTexture> texture)
{
  struct gfx_comp *c = [fd comp];
  if (c->place_count == 0)
    return;
  NSSize size = NSMakeSize (c->scene.width, c->scene.height);
  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture     = texture;
  rpd.colorAttachments[0].loadAction  = MTLLoadActionLoad;
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
  MtlUniforms uniforms = { (float) size.width, (float) size.height };
  [enc setVertexBytes:&uniforms length:sizeof uniforms atIndex:1];
  mtl_draw_canvases (c, enc, cmd, size, texture, CACurrentMediaTime ());
  [enc endEncoding];
  /* These pictures are not on the screen yet.  */
  for (int i = 0; i < c->place_count; i++)
    c->places[i].shown = 0;
}

/* Copy the static texture into the snapshot of the cross-fade.  Called
   from Lisp just before redisplay paints another buffer
   (pre-redisplay-functions), so it still holds the old content.  */
static bool
mtl_drv_take_snapshot (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.staticTexture || fd.encoder)
    return false;

  id<MTLTexture> src = fd.staticTexture;
  id<MTLTexture> snap = fd.snapshotTexture;
  if (!snap || snap.width != src.width || snap.height != src.height)
    {
      MTLTextureDescriptor *td = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:src.pixelFormat
                                     width:src.width
                                    height:src.height
                                 mipmapped:NO];
      td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      td.storageMode = MTLStorageModePrivate;
      snap = [g_device newTextureWithDescriptor:td];
      fd.snapshotTexture = snap;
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
  gfx_comp_lock ();
  mtl_draw_canvases_over (fd, cmd, snap);
  [cmd commit];
  gfx_comp_unlock ();

  return true;
}

/* Return a pipeline that draws with the fragment shader SOURCE, or nil
   and the reason in *ERR.  */
static id<MTLRenderPipelineState>
mtl_shader_pipeline (const char *source, NSError **err)
{
  id<MTLLibrary> library
    = [[g_device newLibraryWithSource:[NSString stringWithUTF8String:source]
                              options:nil error:err] autorelease];
  if (!library)
    return nil;
  MTLRenderPipelineDescriptor *pd
    = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
  pd.vertexFunction
    = [[g_library newFunctionWithName:@"blit_vertex"] autorelease];
  /* This is what SPIRV-Cross calls the function main.  */
  pd.fragmentFunction
    = [[library newFunctionWithName:@"main0"] autorelease];
  pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  pd.vertexDescriptor = mtl_blit_vertices ();
  return [g_device newRenderPipelineStateWithDescriptor:pd error:err];
}

static char *
mtl_drv_set_shader (const char *source)
{
  char *message = NULL;
  @autoreleasepool
    {
      NSError *err = nil;
      id<MTLRenderPipelineState> pipeline
        = source ? mtl_shader_pipeline (source, &err) : nil;
      if (source && !pipeline)
        message = xstrdup (err ? [[err localizedDescription] UTF8String]
                           : "Unknown error");
      gfx_comp_lock ();
      id<MTLRenderPipelineState> old = g_shader_pipeline;
      g_shader_pipeline = pipeline;
      gfx_comp_unlock ();
      [old release];
    }
  return message;
}

static void
mtl_drv_wake (void)
{
  pthread_cond_signal (&mtl_comp_cond);
}

static void
mtl_drv_free_source_memory (void *data)
{
  [(id<MTLBuffer>) data release];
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
  .comp                 = mtl_drv_comp,
  .now                  = mtl_drv_now,
  .focus_frame          = mtl_drv_focus_frame,
  .take_snapshot        = mtl_drv_take_snapshot,
  .set_shader           = mtl_drv_set_shader,
  .watch_input          = mtl_drv_watch_input,
  .background_alpha     = mtl_background_alpha,
  .wake                 = mtl_drv_wake,
  .free_source_memory   = mtl_drv_free_source_memory,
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
   in over gfx_settings.child_fade seconds, from transparent to the opacity
   that its `alpha' parameter gives it.  */
static void
mtl_frame_visible_invisible (struct frame *f, bool visible)
{
  NSWindow *window = nil;

  if (visible && FRAME_PARENT_FRAME (f) && !mtl_get_frame_data (f)
      && mtl_get_frame_data (root_frame (f)))
    mtl_enable_frame (f);

  if (visible && gfx_settings.child_fade > 0 && FRAME_PARENT_FRAME (f)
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
        context.duration = gfx_settings.child_fade;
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
  gfx_comp_lock ();
  [fd.videoPlayer shutdown];
  fd.videoPlayer = vp;
  gfx_comp_unlock ();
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

/* Why the inline video cannot be played, or nil if there is no video or
   nothing is known to be wrong with it.  */
NSString *
mtl_video_error (struct frame *f)
{
  MtlFrameData *fd = mtl_get_frame_data (f);
  AVPlayerItem *item = fd.videoPlayer.player.currentItem;
  if (item.status != AVPlayerItemStatusFailed) return nil;
  return item.error.localizedDescription ?: @"unknown error";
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
      gfx_comp_lock ();
      fd.videoPlayer.rect = r;
      gfx_comp_unlock ();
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
      gfx_comp_lock ();
      fd.videoPlayer.clipRect = r;
      gfx_comp_unlock ();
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
  gfx_comp_lock ();
  fd.videoPlayer.settleUntil = CACurrentMediaTime () + 0.25;
  gfx_comp_unlock ();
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
      mtl_ns_rif_copy->clear_end_of_line             = gfx_clear_end_of_line;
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
  term->update_end_hook       = gfx_update_end;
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

#endif /* HAVE_MTL */
