/* glterm.c --- OpenGL drawing driver for GNU Emacs.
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


   This file implements `struct gfx_driver' (gfxdrv.h) with OpenGL ES 3
   on EGL, for the GTK 3 build on X11 and for the PGTK build on
   Wayland.

   A frame is drawn into a texture that has the size of the frame in
   device pixels and keeps its content from one cycle to the next.  The
   compositor thread copies that texture to an EGL window surface.  On
   X11 the surface is that of the frame's own window.  On Wayland it
   belongs to a subsurface below the surface that GTK draws the toplevel
   window on, and the widget of the frame is transparent, so that scroll
   bars, which are GTK widgets inside of it, stay visible.

   A child frame has a texture of its own.  On X11 it also has a window,
   and is presented like any other frame.  On Wayland the compositor
   thread draws its texture on top of that of its toplevel frame, and
   the widget of the child frame is transparent as well.

   Everything is drawn as quads whose edges lie on device pixels.  A
   quad takes its pixels one to one from a texture: glyphs, fringe
   bitmaps, stipples and sprites from the coverage atlas, color glyphs
   from the color atlas, and an image from its own texture.  Cairo
   rasterizes the glyphs and the images, with the fonts and patterns
   that Emacs draws with elsewhere, so that they look the same.  All
   colors have premultiplied alpha.

   The compositor thread draws the overlays of gfxcomp.h on top of the
   copy in the window, as triangles whose edges can lie anywhere.  */

#include <config.h>

#ifdef HAVE_GFX_GL

#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <cairo-ft.h>
#ifndef HAVE_PGTK
# include <cairo-xlib.h>
# include <xcb/present.h>
# include <xcb/xcb.h>
#endif
#include <glib.h>

#include "lisp.h"
#include "dispextern.h"
#include "frame.h"
#include "blockinput.h"
#include "termhooks.h"
#include "termchar.h"
#include "window.h"
#include "character.h"
#include "font.h"
#include "ftfont.h"
#include "systhread.h"
#include TERM_HEADER

#ifdef HAVE_PGTK
# include <gdk/gdkwayland.h>
# include <wayland-egl.h>
#endif

#include "gfxcanvas.h"
#include "gfxcomp.h"
#include "gfxdrv.h"
#include "gfxvideo.h"
#include "glterm.h"

/* The EGL headers of libglvnd before 1.3.4 lack these.  */
#ifndef EGL_PLATFORM_XCB_EXT
# define EGL_PLATFORM_XCB_EXT 0x31DC
# define EGL_PLATFORM_XCB_SCREEN_EXT 0x31DE
#endif
#ifndef EGL_DRM_RENDER_NODE_FILE_EXT
# define EGL_DRM_RENDER_NODE_FILE_EXT 0x3377
#endif


/* The EGL display and context, shared by all frames.  */

static bool gl_ready;

/* The display that they are for if gl_ready, and else the last one for
   which they could not be created, or NULL.  */
static Display_Info *gl_dpyinfo;

static EGLDisplay gl_display = EGL_NO_DISPLAY;
static EGLConfig gl_config;
static EGLContext gl_context = EGL_NO_CONTEXT;

/* What the contexts are created with.  */
static EGLint gl_context_attributes[5];

/* Makes an EGL image the content of a texture, or NULL.  */
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC gl_image_to_texture;

/* Whether the context is current in this thread.  A context can be
   current in one thread only, and Lisp threads draw as well, so it is
   released whenever the driver is done; see gl_enter and gl_leave.  */
static bool gl_current_p;

/* Counts the contexts, to recognize textures of an earlier one.  */
static unsigned gl_generation;

/* The longest side of a texture.  */
static GLint gl_max_texture_size;

/* What OpenGL calls the GPU.  It is valid as long as the context.  */
static const char *gl_renderer;

/* Tells whether the GPU was reset.  NULL if the driver cannot tell.  */
static PFNGLGETGRAPHICSRESETSTATUSEXTPROC gl_get_reset_status;

/* The GLib source of a requested gl_recover, or 0.  */
static guint gl_recover_source;
static bool gl_lost_p;

/* The texture units: the coverage atlas stays bound to the first one,
   the color atlas or an image to the second.  Textures are created and
   filled on the third.  */
enum { GL_UNIT_COVERAGE, GL_UNIT_COLOR, GL_UNIT_UPLOAD };

static GLuint gl_program, gl_vertex_array, gl_vertex_buffer;
static GLint gl_target_size;

/* Whether a quad can replace what is below it with a translucent
   color.  */
static bool gl_translucent_p;

/* A texture that copy_region moves pixels through.  */
static GLuint gl_scratch_texture, gl_scratch_fbo;
static int gl_scratch_width, gl_scratch_height;

#ifdef HAVE_PGTK
static struct wl_display *gl_wl_display;
static struct wl_subcompositor *gl_subcompositor;

/* The wp_presentation object, or NULL if the compositor has none.  */
static struct wl_proxy *gl_presentation;

/* The clock of the times that it reports.  */
static uint32_t gl_presentation_clock;

/* A region that contains every surface.  */
static struct wl_region *gl_everything;

/* The events of the surfaces, which the compositor thread handles.  */
static struct wl_event_queue *gl_queue;
#else
/* The connection of EGL to the X server.  Its events must not arrive on
   the one that Emacs waits for, and XCB code must not use that one: Xlib
   crashes when it finds out about a dead connection that XCB used last.  */
static xcb_connection_t *gl_connection;

/* Another one, for the events about the windows that the compositor
   thread waits for: a thread of the OpenGL driver can wait on
   gl_connection and take events from its socket.  */
static xcb_connection_t *gl_events;

/* The major opcode of the Present extension, or 0 without it.  */
static uint8_t gl_present_opcode;

/* The next request of Emacs's connection after the last XSync.  */
static unsigned long gl_synced_request;
#endif

/* What the GPU signals when it has finished a past cycle, or NULL, and
   when that cycle ended.  */
static GLsync gl_past_cycle;
static double gl_past_cycle_end;

struct gl_box
{
  int x0, y0, x1, y1;
};

#ifdef HAVE_PGTK
/* A present for the latency log that was not reported yet.  */
struct gl_sample
{
  struct gl_sample *next;
  struct gl_frame *g;
  struct gfx_latency_sample data;

  /* The wp_presentation_feedback object that will report it.  */
  struct wl_proxy *feedback;
};
#endif

/* Where a frame is in the picture that its toplevel frame shows.  */
struct gl_place
{
  /* The child frame that is drawn next, on top of this one, or NULL.  */
  struct gl_frame *above;

  /* The position of the frame, and the part of the picture that the
     frame can cover.  */
  int x, y;
  struct gl_box visible;
};

/* What a frame that draws with OpenGL needs.  Lengths are in device
   pixels, from the top left corner of the frame.  */
struct gl_frame
{
  struct gl_frame *next;
  struct frame *f;

  /* The render target.  Its first row is the top one.  */
  GLuint texture, fbo;
  int width, height;

  /* A copy of an earlier content that fades out, or 0.  It has the size
     of the render target.  */
  GLuint snapshot;

  /* Device pixels per pixel of the frame.  */
  int scale;

  /* Whether the render target has drawing that the compositor thread was
     not asked to show.  */
  bool needs_present;

  /* The GLib source of a requested gfx_present_held, or 0.  */
  guint present_source;

  /* Nothing is drawn outside of this.  */
  struct gl_box clip;

#ifdef HAVE_PGTK
  struct wl_surface *parent_surface;
  struct wl_surface *wl_surface;
  struct wl_subsurface *subsurface;
  struct wl_egl_window *egl_window;
  int subsurface_x, subsurface_y;

  /* Whether the compositor was told that wl_surface is opaque.  */
  bool opaque;

  /* Whether the frame was drawn after its widget was shown.  */
  bool fresh;

  /* What gl_update_places finds out.  */
  struct gl_place new_place;

  gulong unmap_handler, scale_handler;
#else
  xcb_window_t window;
  xcb_present_event_t present_event;

  /* The last present, if it is still to be put into the latency log.  */
  bool sampled;
  struct gfx_latency_sample sample;

  gulong style_handler;
#endif

  /* Whether the frame is a child frame that fades in when it has been
     drawn.  */
  bool fade_in;

  /* Whether the frame itself becomes opaque in the last fade, instead of
     a snapshot that becomes transparent.  Guarded like the snapshot.  */
  bool appears;

  /* The overlays, and whether there is something to present.  */
  struct gfx_comp comp;

  /* The rest is guarded by gfx_comp_mutex.  While a cycle is open, the
     render target, its size and the snapshot belong to the thread that
     draws, and nothing presents them.  */

  bool in_cycle;

  /* The frame whose surface shows this one: the frame itself, on Wayland
     the toplevel frame of a child frame, or NULL if the child frame is
     not shown.  The members `above' lead from that frame to all others
     that its surface shows.  They and the places change only while no
     render target of them is being copied.  */
  struct gl_frame *root;
  struct gl_place place;

  /* EGL_NO_SURFACE while the frame has no window to show it in.  */
  EGLSurface surface;

  /* When the last present was made, and whether the window system has
     yet to report that it takes the next one.  */
  double presented;
  bool pending;

#ifdef HAVE_PGTK
  /* Whether the last present showed only the next step of an effect or of
     a video.  New drawing replaces such a present while it is pending.  */
  bool animated;
#endif

  /* Whether the compositor thread could have presented the frame but for
     an open cycle or drawing that is held back, and has not done so
     since.  */
  bool awaited;

  /* What the GPU signals when it has finished the last cycle, and the
     last copy to the window.  While the render target is being copied,
     they belong to the compositor thread.  */
  GLsync drawn, copied;

  /* The color of the window outside of the render target.  */
  GLubyte background[4];

  /* Where the overlays of the frame are in gl_overlays.  Only the
     compositor thread uses this.  */
  int overlay_start, overlay_end;

  /* The picture of a video that the present being made shows, or NULL.
     Likewise.  */
  struct gfx_picture *picture;

  /* The pictures of canvases in that present, in the order of their
     overlays.  Likewise.  */
  struct gfx_canvas_picture *canvases[GFX_PLACES_MAX];
  int canvas_count;

  /* Whether gl_shader_program draws in that present, what it is told, and
     where in the frame.  Likewise.  */
  bool shaded;
  struct gfx_shader_uniforms shader;
  struct gfx_rect shader_area;

#ifdef HAVE_PGTK
  struct wl_callback *callback;
  struct gl_sample *samples;

  /* The part of the widget, in pixels of the frame, that is
     transparent because the subsurface shows it.  */
  int shown_width, shown_height;

  /* The GLib source of a requested gl_shown_changed, or 0.  */
  guint shown_source;
#else
  /* Whether another client has destroyed the window.  */
  bool destroyed;

  /* Whether the frame is a child frame that was hidden and not drawn
     since it was shown again.  The Expose event of its window must not
     show the old contents.  */
  bool hidden;
#endif
};

/* The compositor thread reads this list with gfx_comp_mutex locked.  */
static struct gl_frame *gl_frames;

/* The frame of the innermost open cycle.  Input that arrives while one
   frame is updated can draw the cursor of another.  */
static struct gl_frame *gl_cycle_frame;

static struct gl_frame *
gl_frame (struct frame *f)
{
  static struct gl_frame *last;

  if (gl_frames == NULL)
    return NULL;
  if (last && last == gl_cycle_frame && last->f == f)
    return last;
  for (struct gl_frame *g = gl_frames; g; g = g->next)
    if (g->f == f)
      return last = g;
  return NULL;
}


/* The context.  */

/* Prepare for calls of OpenGL.  Return false if that fails.  */
static bool
gl_enter (void)
{
  if (!gl_current_p)
    gl_current_p = eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
				   gl_context);
  return gl_current_p;
}

/* Let other threads use the context, unless a cycle is open.  No other
   Lisp thread can run before the cycle ends.  */
static void
gl_leave (void)
{
  if (gl_current_p && !gl_cycle_frame)
    {
      eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
		      EGL_NO_CONTEXT);
      gl_current_p = false;
    }
}


static void gl_shutdown (void);

/* Make all frames use the renderer of the window system again.  */
static gboolean
gl_recover (gpointer data)
{
  gl_recover_source = 0;
  if (!gl_cycle_frame)
    {
      block_input ();
      for (struct gl_frame *g = gl_frames; g; g = g->next)
	SET_FRAME_GARBAGED (g->f);
      gl_shutdown ();
      unblock_input ();
    }
  return G_SOURCE_REMOVE;
}

/* Stop using OpenGL as soon as no frame is being drawn.  */
static void
gl_lost (void)
{
  gl_lost_p = true;
  if (!gl_recover_source)
    gl_recover_source = g_idle_add_full (G_PRIORITY_HIGH, gl_recover, NULL,
					 NULL);
}


/* Drawing.  */

/* Where a quad gets its color from.  */
enum gl_source
{
  GL_SOURCE_SOLID,		/* its own color */
  GL_SOURCE_COVERAGE,		/* its own color times the coverage atlas */
  GL_SOURCE_COLOR,		/* the texture on GL_UNIT_COLOR */
};

struct gl_quad
{
  GLshort x, y, width, height;
  GLfloat tex_x, tex_y, tex_width, tex_height;
  GLubyte color[4];
  GLuint source;
};

/* The quads that are not drawn yet.  They belong to gl_cycle_frame and
   take colors from gl_color_texture.  */
enum { GL_MAX_QUADS = 8192 };
static struct gl_quad gl_quads[GL_MAX_QUADS];
static int gl_quad_count;
static GLuint gl_color_texture;

static const char gl_vertex_shader[] = "#version 300 es\n\
layout (location = 0) in vec4 rect;\n\
layout (location = 1) in vec4 tex;\n\
layout (location = 2) in vec4 color;\n\
layout (location = 3) in uint source;\n\
uniform vec2 target_size;\n\
out highp vec2 texel;\n\
flat out mediump vec4 quad_color;\n\
flat out lowp uint quad_source;\n\
void main ()\n\
{\n\
  vec2 corner = vec2 (gl_VertexID & 1, gl_VertexID >> 1);\n\
  texel = tex.xy + corner * tex.zw;\n\
  quad_color = color;\n\
  quad_source = source;\n\
  vec2 pos = (rect.xy + corner * rect.zw) / target_size;\n\
  gl_Position = vec4 (pos * 2.0 - 1.0, 0.0, 1.0);\n\
}\n";

/* The colors that a fragment shader computes: RESULT, multiplied with its
   opacity, and COVER, the part of what is there that RESULT replaces.
   Without the extension COVER has no effect, and that part is the opacity
   of RESULT.  */
#define GL_FRAGMENT_OUTPUTS "\
#ifdef GL_EXT_blend_func_extended\n\
layout (location = 0, index = 0) out mediump vec4 result;\n\
layout (location = 0, index = 1) out mediump vec4 cover;\n\
#else\n\
layout (location = 0) out mediump vec4 result;\n\
mediump vec4 cover;\n\
#endif\n"

static const char gl_fragment_shader[] = "#version 300 es\n\
#extension GL_EXT_blend_func_extended : enable\n\
in highp vec2 texel;\n\
flat in mediump vec4 quad_color;\n\
flat in lowp uint quad_source;\n\
uniform mediump sampler2D coverage_atlas;\n\
uniform mediump sampler2D color_texture;\n\
" GL_FRAGMENT_OUTPUTS "\
void main ()\n\
{\n\
  if (quad_source == 0u)\n\
    {\n\
      result = quad_color;\n\
      cover = vec4 (1.0);\n\
    }\n\
  else if (quad_source == 1u)\n\
    {\n\
      cover = texelFetch (coverage_atlas, ivec2 (texel), 0).rrrr;\n\
      result = quad_color * cover;\n\
    }\n\
  else\n\
    {\n\
      result = quad_color * texelFetch (color_texture, ivec2 (texel), 0);\n\
      cover = result.aaaa;\n\
    }\n\
}\n";

/* Return the opacity of the background of F, between 0 and 1.  */
static float
gl_background_alpha (struct frame *f)
{
#ifndef HAVE_PGTK
  if (!FRAME_DISPLAY_INFO (f)->alpha_bits)
    return 1;
#endif
  return gl_translucent_p ? fmin (fmax (f->alpha_background, 0), 1) : 1;
}

/* Draw over what is there from now on.  If TRANSLUCENT, some of that or of
   what is drawn is not opaque.  */
static void
gl_blend_over (bool translucent)
{
  /* The second color makes integrated GPUs several times slower.  */
  glBlendFunc (GL_ONE, (translucent && gl_translucent_p
			? GL_ONE_MINUS_SRC1_ALPHA_EXT
			: GL_ONE_MINUS_SRC_ALPHA));
}

/* Draw the quads that were added since the last call, with the current
   blend function.  */
static void
gl_draw_quads (void)
{
  struct gl_frame *g = gl_cycle_frame;
  glBindFramebuffer (GL_FRAMEBUFFER, g->fbo);
  glViewport (0, 0, g->width, g->height);
  glUniform2f (gl_target_size, g->width, g->height);
  glActiveTexture (GL_TEXTURE0 + GL_UNIT_COLOR);
  glBindTexture (GL_TEXTURE_2D, gl_color_texture);
  glBufferData (GL_ARRAY_BUFFER, gl_quad_count * sizeof *gl_quads, gl_quads,
		GL_STREAM_DRAW);
  glDrawArraysInstanced (GL_TRIANGLE_STRIP, 0, 4, gl_quad_count);
  gl_quad_count = 0;
}

/* Draw the quads that were added since the last call over what is
   there.  */
static void
gl_flush (void)
{
  if (gl_quad_count == 0)
    return;
  gl_blend_over (gl_background_alpha (gl_cycle_frame->f) < 1);
  gl_draw_quads ();
}

/* Add the quad BOX, whose pixels come from the TEX_WIDTH x TEX_HEIGHT
   texels at (TEX_X, TEX_Y) of SOURCE, clipped to the clip box of G.  */
static void
gl_add_quad (struct gl_frame *g, struct gl_box box, enum gl_source source,
	     float tex_x, float tex_y, float tex_width, float tex_height,
	     const GLubyte color[4])
{
  struct gl_box c = { max (box.x0, g->clip.x0), max (box.y0, g->clip.y0),
		      min (box.x1, g->clip.x1), min (box.y1, g->clip.y1) };
  if (g != gl_cycle_frame || c.x0 >= c.x1 || c.y0 >= c.y1)
    return;

  /* Most quads are not clipped.  */
  if (source != GL_SOURCE_SOLID
      && (c.x0 != box.x0 || c.y0 != box.y0
	  || c.x1 != box.x1 || c.y1 != box.y1))
    {
      float sx = tex_width / (box.x1 - box.x0);
      float sy = tex_height / (box.y1 - box.y0);
      tex_x += (c.x0 - box.x0) * sx;
      tex_y += (c.y0 - box.y0) * sy;
      tex_width = (c.x1 - c.x0) * sx;
      tex_height = (c.y1 - c.y0) * sy;
    }

  if (gl_quad_count == GL_MAX_QUADS)
    gl_flush ();
  struct gl_quad *q = &gl_quads[gl_quad_count++];
  q->x = c.x0;
  q->y = c.y0;
  q->width = c.x1 - c.x0;
  q->height = c.y1 - c.y0;
  q->tex_x = tex_x;
  q->tex_y = tex_y;
  q->tex_width = tex_width;
  q->tex_height = tex_height;
  memcpy (q->color, color, sizeof q->color);
  q->source = source;
}

/* Make TEXTURE the one that GL_SOURCE_COLOR means.  */
static void
gl_use_color_texture (GLuint texture)
{
  if (gl_color_texture != texture)
    {
      gl_flush ();
      gl_color_texture = texture;
    }
}

/* Store the channels of the pixel value COLOR in RGBA, multiplied with its
   opacity, for which see GFX_COLOR_OPACITY.  gl_init_display makes sure
   that the rest of a pixel value is 0xRRGGBB.  */
static void
gl_unpack_color (unsigned long color, GLubyte rgba[4])
{
  int alpha = color >> 24 & 0xFF;
  if (alpha == 0)
    alpha = 0xFF;
  rgba[0] = ((color >> 16 & 0xFF) * alpha + 127) / 255;
  rgba[1] = ((color >> 8 & 0xFF) * alpha + 127) / 255;
  rgba[2] = ((color & 0xFF) * alpha + 127) / 255;
  rgba[3] = alpha;
}

static struct gl_box
gl_scaled_box (struct gl_frame *g, int x, int y, int width, int height)
{
  int s = g->scale;
  return (struct gl_box) { x * s, y * s, (x + width) * s, (y + height) * s };
}

/* Return a new texture of WIDTH x HEIGHT texels with the storage format
   INTERNAL_FORMAT, bound to GL_UNIT_UPLOAD.  */
static GLuint
gl_new_texture (GLenum internal_format, int width, int height)
{
  GLuint texture;
  glGenTextures (1, &texture);
  glActiveTexture (GL_TEXTURE0 + GL_UNIT_UPLOAD);
  glBindTexture (GL_TEXTURE_2D, texture);
  glTexStorage2D (GL_TEXTURE_2D, 1, internal_format, width, height);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  return texture;
}

/* Likewise for the pixels of a CAIRO_FORMAT_ARGB32 surface, which are
   blue, green, red and alpha in memory.  */
static GLuint
gl_new_argb_texture (int width, int height)
{
  GLuint texture = gl_new_texture (GL_RGBA8, width, height);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_R, GL_BLUE);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_B, GL_RED);
  return texture;
}


/* The glyph atlases.  */

/* An atlas is filled in rows from the top.  */
struct gl_atlas
{
  GLuint texture;
  int size;
  int x, y, row_height;
};

static struct gl_atlas gl_coverage = { .size = 2048 };
static struct gl_atlas gl_color = { .size = 1024 };

struct gl_glyph
{
  struct gfx_glyph g;		/* must be first */
  bool color;
};

/* The bitmaps in the atlases, by g.cache_key.  */
enum { GL_GLYPH_SLOTS = 16384 };
static struct gl_glyph gl_glyphs[GL_GLYPH_SLOTS];
static int gl_glyph_count;

static int gl_overflows, gl_rasterized;

/* The kinds of bitmaps, in the top bits of a cache key.  */
enum
{
  GL_KEY_GLYPH = 1,		/* serial number of the font, scale, glyph */
  GL_KEY_COLOR_GLYPH,		/* hash of the same and the color */
  GL_KEY_SPRITE,		/* character, width, height */
  GL_KEY_FRINGE,		/* hash of the bitmap */
  GL_KEY_STIPPLE,		/* serial number of the bitmap, scale */
};

static unsigned long long
gl_key (int kind, unsigned long long id)
{
  return (unsigned long long) kind << 60 | (id & ((1ULL << 60) - 1));
}

/* Return the entry of KEY, or the empty entry where it belongs.  */
static struct gl_glyph *
gl_glyph_slot (unsigned long long key)
{
  size_t i = key * 0x9E3779B97F4A7C15ULL >> 50;
  verify (GL_GLYPH_SLOTS == 1 << (64 - 50));
  while (gl_glyphs[i].g.valid && gl_glyphs[i].g.cache_key != key)
    i = (i + 1) % GL_GLYPH_SLOTS;
  return &gl_glyphs[i];
}

static struct gl_glyph *
gl_lookup_glyph (unsigned long long key)
{
  struct gl_glyph *e = gl_glyph_slot (key);
  return e->g.valid ? e : NULL;
}

/* Empty both atlases.  */
static void
gl_reset_atlases (void)
{
  gl_flush ();
  memset (gl_glyphs, 0, sizeof gl_glyphs);
  gl_glyph_count = 0;
  gl_coverage.x = gl_coverage.y = gl_coverage.row_height = 0;
  gl_color.x = gl_color.y = gl_color.row_height = 0;
}

/* Find a place for WIDTH x HEIGHT texels in A.  */
static bool
gl_atlas_place (struct gl_atlas *a, int width, int height)
{
  if (a->x + width > a->size)
    {
      a->y += a->row_height;
      a->x = a->row_height = 0;
    }
  return a->x + width <= a->size && a->y + height <= a->size;
}

/* Put a bitmap of WIDTH x HEIGHT pixels, which start STRIDE bytes apart
   at PIXELS, into the atlas for color glyphs if COLOR, else into the
   one for coverage.  A bitmap that is too large for an atlas gets an
   empty entry.  */
static struct gl_glyph *
gl_store_glyph (unsigned long long key, bool color,
		const unsigned char *pixels, int stride,
		int width, int height, int bearing_x, int bearing_y)
{
  struct gl_atlas *a = color ? &gl_color : &gl_coverage;

  if (width > a->size || height > a->size)
    width = height = 0;
  if (gl_glyph_count >= GL_GLYPH_SLOTS / 4 * 3
      || !gl_atlas_place (a, width, height))
    {
      gl_reset_atlases ();
      gl_overflows++;
    }

  struct gl_glyph *e = gl_glyph_slot (key);
  e->g = (struct gfx_glyph) { .cache_key = key, .valid = true,
			      .atlas_x = a->x, .atlas_y = a->y,
			      .width = width, .height = height,
			      .bearing_x = bearing_x,
			      .bearing_y = bearing_y };
  e->color = color;
  gl_glyph_count++;
  gl_rasterized++;
  if (width <= 0 || height <= 0)
    return e;

  glActiveTexture (GL_TEXTURE0 + GL_UNIT_UPLOAD);
  glBindTexture (GL_TEXTURE_2D, a->texture);
  glPixelStorei (GL_UNPACK_ROW_LENGTH, color ? stride / 4 : stride);
  glTexSubImage2D (GL_TEXTURE_2D, 0, a->x, a->y, width, height,
		   color ? GL_RGBA : GL_RED, GL_UNSIGNED_BYTE, pixels);
  a->x += width;
  a->row_height = max (a->row_height, height);
  return e;
}

/* Draw E with its top left corner at (X, Y) in device pixels.  */
static void
gl_draw_entry (struct gl_frame *g, struct gl_glyph *e, int x, int y,
	       unsigned long color)
{
  GLubyte rgba[4];
  if (e->color)
    {
      gl_use_color_texture (gl_color.texture);
      memset (rgba, 0xFF, sizeof rgba);
    }
  else
    gl_unpack_color (color, rgba);
  gl_add_quad (g, (struct gl_box) { x, y, x + e->g.width, y + e->g.height },
	       e->color ? GL_SOURCE_COLOR : GL_SOURCE_COVERAGE,
	       e->g.atlas_x, e->g.atlas_y, e->g.width, e->g.height, rgba);
}

struct gl_atlas_stats
gl_get_atlas_stats (void)
{
  return (struct gl_atlas_stats)
    {
      .glyphs = gl_glyph_count,
      .fill = ((double) (gl_coverage.y + gl_coverage.row_height)
	       / gl_coverage.size),
      .overflows = gl_overflows,
      .rasterized = gl_rasterized,
    };
}


/* Fonts.  */

/* What is attached to the cairo font of an Emacs font.  */
struct gl_font
{
  unsigned serial;

  /* The font, or the same one without subpixel antialiasing.  */
  cairo_scaled_font_t *font;

  bool color;
};

static const cairo_user_data_key_t gl_font_key;

static unsigned
gl_next_serial (void)
{
  static unsigned serial;
  return ++serial;
}

static void
gl_free_font (void *data)
{
  struct gl_font *gf = data;
  cairo_scaled_font_destroy (gf->font);
  free (gf);
}

static cairo_scaled_font_t *
gl_cairo_font (struct font *font)
{
  /* The fonts of other drivers have no cairo font.  */
  if (font->driver != &ftcrfont_driver
#ifdef HAVE_HARFBUZZ
      && font->driver != &ftcrhbfont_driver
#endif
      )
    return NULL;
  return ((struct font_info *) font)->cr_scaled_font;
}

static struct gl_font *
gl_font (struct font *font)
{
  cairo_scaled_font_t *cr_font = gl_cairo_font (font);
  if (!cr_font)
    return NULL;
  struct gl_font *gf = cairo_scaled_font_get_user_data (cr_font, &gl_font_key);
  if (gf)
    return gf;

  gf = malloc (sizeof *gf);
  if (!gf)
    return NULL;
  gf->serial = gl_next_serial ();

  FT_Face face = cairo_ft_scaled_font_lock_face (cr_font);
  gf->color = face && FT_HAS_COLOR (face);
  if (face)
    cairo_ft_scaled_font_unlock_face (cr_font);

  /* Like cairo, let the font override the options of the surface that
     Emacs would draw it on.  */
  cairo_font_options_t *options = cairo_font_options_create ();
  cairo_font_options_t *font_options = cairo_font_options_create ();
#ifndef HAVE_PGTK
  cairo_surface_t *surface
    = cairo_xlib_surface_create (gl_dpyinfo->display,
				 gl_dpyinfo->root_window,
				 gl_dpyinfo->visual, 1, 1);
  cairo_surface_get_font_options (surface, options);
  cairo_surface_destroy (surface);
#endif
  cairo_scaled_font_get_font_options (cr_font, font_options);
  cairo_font_options_merge (options, font_options);
  cairo_font_options_destroy (font_options);

  /* An atlas has one coverage value per pixel.  */
  if (cairo_font_options_get_antialias (options) != CAIRO_ANTIALIAS_NONE)
    cairo_font_options_set_antialias (options, CAIRO_ANTIALIAS_GRAY);
  cairo_matrix_t font_matrix, ctm;
  cairo_scaled_font_get_font_matrix (cr_font, &font_matrix);
  cairo_scaled_font_get_ctm (cr_font, &ctm);
  gf->font
    = cairo_scaled_font_create (cairo_scaled_font_get_font_face (cr_font),
				&font_matrix, &ctm, options);
  cairo_font_options_destroy (options);

  /* A reference of the font to itself would keep it alive.  */
  if (gf->font == cr_font)
    {
      cairo_scaled_font_destroy (gf->font);
      gf->font = NULL;
    }
  if (cairo_scaled_font_set_user_data (cr_font, &gl_font_key, gf, gl_free_font)
      != CAIRO_STATUS_SUCCESS)
    {
      gl_free_font (gf);
      return NULL;
    }
  return gf;
}

/* Narrow the box (*X, *Y, *WIDTH, *HEIGHT) of the A8 or ARGB32 image
   DATA to its pixels that are not transparent.  */
static void
gl_trim (const unsigned char *data, int stride, bool color,
	 int *x, int *y, int *width, int *height)
{
  int x0 = *width, x1 = 0, y0 = *height, y1 = 0;
  int step = color ? 4 : 1, alpha = color ? 3 : 0;
  for (int row = 0; row < *height; row++)
    for (int col = 0; col < *width; col++)
      if (data[row * stride + col * step + alpha])
	{
	  x0 = min (x0, col);
	  x1 = max (x1, col + 1);
	  y0 = min (y0, row);
	  y1 = row + 1;
	}
  *x = x0;
  *y = y0;
  *width = max (0, x1 - x0);
  *height = max (0, y1 - y0);
}

/* Rasterize the glyph CODE of FONT for SCALE device pixels per pixel.
   The parts of a color glyph that have no color of their own get
   COLOR.  */
static struct gl_glyph *
gl_rasterize_glyph (struct font *font, struct gl_font *gf, unsigned code,
		    int scale, unsigned long color, unsigned long long key)
{
  cairo_scaled_font_t *cr_font = gf->font ? gf->font : gl_cairo_font (font);
  cairo_glyph_t glyph = { .index = code };
  cairo_text_extents_t extents;
  cairo_scaled_font_glyph_extents (cr_font, &glyph, 1, &extents);
  if (!(extents.width > 0 && extents.height > 0))
    return gl_store_glyph (key, gf->color, NULL, 0, 0, 0, 0, 0);

  /* The ink can reach a little out of the extents.  */
  int left = floor (extents.x_bearing) - 2;
  int top = floor (extents.y_bearing) - 2;
  int width = ceil (extents.x_bearing + extents.width) + 2 - left;
  int height = ceil (extents.y_bearing + extents.height) + 2 - top;
  width *= scale;
  height *= scale;

  cairo_surface_t *surface
    = cairo_image_surface_create (gf->color ? CAIRO_FORMAT_ARGB32
				  : CAIRO_FORMAT_A8, width, height);
  cairo_surface_set_device_scale (surface, scale, scale);
  cairo_t *cr = cairo_create (surface);
  cairo_set_scaled_font (cr, cr_font);
  GLubyte rgba[4];
  gl_unpack_color (color, rgba);
  cairo_set_source_rgb (cr, rgba[0] / 255.0, rgba[1] / 255.0,
			rgba[2] / 255.0);
  glyph.x = -left;
  glyph.y = -top;
  cairo_show_glyphs (cr, &glyph, 1);
  cairo_destroy (cr);
  cairo_surface_flush (surface);

  struct gl_glyph *e = NULL;
  const unsigned char *data = cairo_image_surface_get_data (surface);
  if (data)
    {
      int stride = cairo_image_surface_get_stride (surface);
      int x, y;
      gl_trim (data, stride, gf->color, &x, &y, &width, &height);
      e = gl_store_glyph (key, gf->color,
			  data + y * stride + x * (gf->color ? 4 : 1), stride,
			  width, height, left * scale + x, - top * scale - y);
    }
  cairo_surface_destroy (surface);
  return e;
}

static struct gl_glyph *
gl_get_glyph (struct font *font, unsigned code, int scale, unsigned long color)
{
  struct gl_font *gf = gl_font (font);
  if (!gf)
    return NULL;
  unsigned long long id = ((unsigned long long) gf->serial << 32
			   | (unsigned long long) scale << 28
			   | (code & 0xFFFFFFF));
  unsigned long long key
    = (gf->color
       ? gl_key (GL_KEY_COLOR_GLYPH, (id * 0x9E3779B97F4A7C15ULL
				      + color * 0xC2B2AE3D27D4EB4FULL))
       : gl_key (GL_KEY_GLYPH, id));
  struct gl_glyph *e = gl_lookup_glyph (key);
  return e ? e : gl_rasterize_glyph (font, gf, code, scale, color, key);
}


/* Images.  */

/* What is attached to the cairo surface of an image.  */
struct gl_image
{
  GLuint texture;
  unsigned generation;

  /* The size of the texture.  */
  int tex_width, tex_height;

  /* What the texture shows: the image at this size and scale, after
     this many refreshes.  */
  int width, height, scale, refresh;
};

static const cairo_user_data_key_t gl_image_key;

static void
gl_free_image (void *data)
{
  struct gl_image *gi = data;
  if (gi->texture && gi->generation == gl_generation && gl_enter ())
    {
      if (gl_color_texture == gi->texture)
	gl_use_color_texture (gl_color.texture);
      glDeleteTextures (1, &gi->texture);
      gl_leave ();
    }
  free (gi);
}

/* Return whether IMG, whose pixels are in SOURCE, is a canvas that the GPU
   can draw from its own pixels at a size of WIDTH x HEIGHT device pixels.
   A canvas that needs smoothing is scaled by cairo, whose filter is better
   than that of a texture.  */
static bool
gl_canvas_p (struct image *img, cairo_surface_t *source, int width,
	     int height)
{
  /* Only canvas images have a refresh counter.  */
  if (!img->refresh)
    return false;

  int w = cairo_image_surface_get_width (source);
  int h = cairo_image_surface_get_height (source);
  cairo_matrix_t m;
  cairo_pattern_get_matrix (img->cr_data, &m);
  /* Not rotated or flipped.  */
  return (m.xy == 0 && m.xx > 0 && m.yy > 0
	  && max (w, h) <= gl_max_texture_size
	  && (cairo_pattern_get_filter (img->cr_data) == CAIRO_FILTER_NEAREST
	      || (w == width && h == height)));
}

/* Return the texture of IMG for a frame with SCALE device pixels per
   pixel, or NULL.  */
static struct gl_image *
gl_image_texture (struct image *img, int scale)
{
  cairo_pattern_t *pattern = img->cr_data;
  cairo_surface_t *source;
  if (!pattern || img->width <= 0 || img->height <= 0
      || cairo_pattern_get_surface (pattern, &source) != CAIRO_STATUS_SUCCESS)
    return NULL;

  struct gl_image *gi = cairo_surface_get_user_data (source, &gl_image_key);
  if (gi && gi->generation == gl_generation
      && gi->width == img->width && gi->height == img->height
      && gi->scale == scale && gi->refresh == img->refresh)
    return gi;

  if (!gi)
    {
      gi = calloc (1, sizeof *gi);
      if (!gi)
	return NULL;
      if (cairo_surface_set_user_data (source, &gl_image_key, gi,
				       gl_free_image)
	  != CAIRO_STATUS_SUCCESS)
	{
	  free (gi);
	  return NULL;
	}
    }

  /* An image that is too long gets a lower resolution.  */
  int width = min ((intmax_t) img->width * scale, gl_max_texture_size);
  int height = min ((intmax_t) img->height * scale, gl_max_texture_size);
  cairo_surface_t *surface;
  if (gl_canvas_p (img, source, width, height))
    {
      surface = cairo_surface_reference (source);
      width = cairo_image_surface_get_width (source);
      height = cairo_image_surface_get_height (source);
    }
  else
    {
      surface = cairo_image_surface_create (CAIRO_FORMAT_ARGB32, width,
					    height);
      cairo_surface_set_device_scale (surface, (double) width / img->width,
				      (double) height / img->height);
      cairo_t *cr = cairo_create (surface);
      cairo_set_source (cr, pattern);
      cairo_paint (cr);
      cairo_destroy (cr);
    }
  cairo_surface_flush (surface);
  const unsigned char *data = cairo_image_surface_get_data (surface);
  if (!data)
    {
      cairo_surface_destroy (surface);
      return NULL;
    }

  if (gi->texture && gi->generation == gl_generation
      && gi->tex_width == width && gi->tex_height == height)
    {
      /* Quads that show the old content may be waiting.  */
      if (gl_color_texture == gi->texture)
	gl_flush ();
      glActiveTexture (GL_TEXTURE0 + GL_UNIT_UPLOAD);
      glBindTexture (GL_TEXTURE_2D, gi->texture);
    }
  else
    {
      if (gi->texture && gi->generation == gl_generation)
	{
	  if (gl_color_texture == gi->texture)
	    gl_use_color_texture (gl_color.texture);
	  glDeleteTextures (1, &gi->texture);
	}
      gi->texture = gl_new_argb_texture (width, height);
      if (cairo_image_surface_get_format (surface) == CAIRO_FORMAT_RGB24)
	glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_A, GL_ONE);
    }
  glPixelStorei (GL_UNPACK_ROW_LENGTH,
		 cairo_image_surface_get_stride (surface) / 4);
  glTexSubImage2D (GL_TEXTURE_2D, 0, 0, 0, width, height, GL_RGBA,
		   GL_UNSIGNED_BYTE, data);
  cairo_surface_destroy (surface);

  gi->generation = gl_generation;
  gi->tex_width = width;
  gi->tex_height = height;
  gi->width = img->width;
  gi->height = img->height;
  gi->scale = scale;
  gi->refresh = img->refresh;
  return gi;
}


/* The compositor thread.

   It copies the render targets to the windows, at most once per refresh
   of the display, so that the thread that draws never waits for the
   window system.  It has a context of its own, which shares the
   textures.  An update that ends before the last one was shown replaces
   it.

   A render target is not shown while a cycle is open, and a cycle opens
   only when the copy to the window has been requested from the GPU.
   Fences order the work of the two contexts on the GPU.

   The other threads create and destroy the surfaces of the windows, the
   latter when the frame is not being presented.  */

/* gfx_comp_mutex guards the last members of struct gl_frame, gl_frames,
   and what follows here.  Take it for a short time only.  gl_frame_done
   is called with it held.  */

/* Signaled when the thread is done with the render targets that
   gl_comp_frame shows, and when it is done with that frame.  */
static pthread_cond_t gl_comp_cond;

/* The frame that is being presented, or NULL, and whether its render
   target and those of the child frames in its surface are being
   copied.  */
static struct gl_frame *gl_comp_frame;
static bool gl_comp_copying;

/* Written to in order to wake up the thread if it is asleep.  */
static int gl_comp_wake_fd = -1;
static bool gl_comp_asleep;

static bool gl_comp_quit;

/* These belong to the thread that starts and stops it.  */
static bool gl_comp_running;
static pthread_t gl_comp_thread;
static EGLContext gl_comp_context = EGL_NO_CONTEXT;

/* How long to wait, in seconds, until the window system reports that it
   takes the next present, before it gets one anyway.  It does not report
   anything, or not for a long time, when the window is hidden.  */
#ifdef HAVE_PGTK
static const double GL_REPORT_TIMEOUT = 0.1;
#else
/* An X server reports the presents of a hidden window about once per
   second, and the next one could block until then.  */
static const double GL_REPORT_TIMEOUT = 2;
/* The time between presents that the X server does not report.  */
static const double GL_REFRESH = 1.0 / 60;
/* Whether the last report that was due did not arrive.  */
static bool gl_unreported;
#endif

/* How long to wait after a present that failed.  */
static const double GL_RETRY_TIME = 0.1;

/* How long to wait before looking for a new picture of a canvas again.  */
static const double GL_CANVAS_TIME = 0.004;

static double
gl_now (void)
{
  struct timespec ts;
  clock_gettime (CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* Have the thread look at its frames now.  Call this with the lock
   held.  */
static void
gl_comp_wake (void)
{
  if (gl_comp_asleep)
    {
      eventfd_write (gl_comp_wake_fd, 1);
      gl_comp_asleep = false;
    }
}

/* Wait until the thread signals gl_comp_cond.  Return false if it has not
   done so at the time END.  The lock is held.  */
static bool
gl_comp_wait_until (double end)
{
  struct timespec ts = { .tv_sec = end, .tv_nsec = (end - floor (end)) * 1e9 };
  return pthread_cond_timedwait (&gl_comp_cond, &gfx_comp_mutex, &ts) == 0;
}

/* Wait until the render target of G is not being copied.  The lock is
   held.  */
static void
gl_comp_wait_copied (struct gl_frame *g)
{
  while (gl_comp_copying && g->root && gl_comp_frame == g->root)
    pthread_cond_wait (&gl_comp_cond, &gfx_comp_mutex);
}

/* Wait up to SECS seconds until the compositor thread has shown what it
   was asked to show of G.  */
static void
gl_wait_presented (struct gl_frame *g, double secs)
{
  double end = gl_now () + secs;
  gfx_comp_lock ();
  while ((g->comp.dirty || gl_comp_frame == g) && gl_comp_wait_until (end))
    ;
  gfx_comp_unlock ();
}

/* What follows runs in the compositor thread.  */

/* Return whether a present of G would differ from the last one.  */
static bool
gl_comp_changed_p (struct gl_frame *g)
{
  for (; g; g = g->place.above)
    if (gfx_comp_changed_p (&g->comp))
      return true;
  return false;
}

/* Return whether a canvas in G or in a child frame that it shows may have a
   new picture soon.  */
static bool
gl_comp_active_p (struct gl_frame *g)
{
  for (; g; g = g->place.above)
    if (g->comp.wake < gfx_canvas_active (&g->comp))
      return true;
  return false;
}

/* Return whether G or a child frame that it shows has new drawing that is
   yet to be presented.  */
static bool
gl_comp_drawn_p (struct gl_frame *g)
{
  for (; g; g = g->place.above)
    if (g->comp.dirty)
      return true;
  return false;
}

/* Return whether G or a child frame that it shows has an open cycle or is
   held, so that G cannot be presented now.  */
static bool
gl_comp_blocked_p (struct gl_frame *g)
{
  for (; g; g = g->place.above)
    if (g->in_cycle || g->comp.held > 0)
      return true;
  return false;
}

/* Return the time from which on G can be presented, or INFINITY until
   something happens to it.  */
static double
gl_comp_due (struct gl_frame *g, double now)
{
  if (g->surface == EGL_NO_SURFACE
      || !(gl_comp_changed_p (g) || gl_comp_active_p (g)))
    return INFINITY;
#ifndef HAVE_PGTK
  if (g->destroyed || g->hidden)
    return INFINITY;
#endif
  bool pending = g->pending;
#ifdef HAVE_PGTK
  if (g->animated && gl_comp_drawn_p (g))
    pending = false;
#endif
  if (pending)
    {
      double timeout = GL_REPORT_TIMEOUT;
#ifndef HAVE_PGTK
      if (gl_unreported)
	timeout = GL_REFRESH;
#endif
      if (now < g->presented + timeout)
	return g->presented + timeout;
    }
  double due = 0;
  for (struct gl_frame *l = g; l; l = l->place.above)
    {
      double t = l->in_cycle ? INFINITY : gfx_comp_due (&l->comp);
      if (t > now && (l->in_cycle || l->comp.held > 0))
	l->awaited = true;
      due = fmax (due, t);
    }
  return due;
}

#ifdef HAVE_PGTK

/* The parts of the stable protocol presentation-time that are needed,
   which libwayland does not contain.  */
static const struct wl_interface gl_presentation_feedback_interface;
static const struct wl_interface *gl_presentation_types[] = {
  NULL, NULL, NULL, NULL, NULL, NULL, NULL,
  &wl_surface_interface, &gl_presentation_feedback_interface,
  &wl_output_interface
};
static const struct wl_message gl_presentation_requests[] = {
  { "destroy", "", gl_presentation_types },
  { "feedback", "on", gl_presentation_types + 7 }
};
static const struct wl_message gl_presentation_events[] = {
  { "clock_id", "u", gl_presentation_types }
};
static const struct wl_message gl_presentation_feedback_events[] = {
  { "sync_output", "o", gl_presentation_types + 9 },
  { "presented", "uuuuuuu", gl_presentation_types },
  { "discarded", "", gl_presentation_types }
};
static const struct wl_interface gl_presentation_interface = {
  "wp_presentation", 1,
  countof (gl_presentation_requests), gl_presentation_requests,
  countof (gl_presentation_events), gl_presentation_events
};
static const struct wl_interface gl_presentation_feedback_interface = {
  "wp_presentation_feedback", 1,
  0, NULL,
  countof (gl_presentation_feedback_events), gl_presentation_feedback_events
};
enum { GL_PRESENTATION_DESTROY, GL_PRESENTATION_FEEDBACK };

/* Log S, which reached the screen at the time T, or at an unknown time if T
   is 0, and free it.  The lock is held.  */
static void
gl_finish_sample (struct gl_sample *s, double t)
{
  struct gl_sample **p = &s->g->samples;
  while (*p != s)
    p = &(*p)->next;
  *p = s->next;
  s->data.presented = t;
  gfx_latency_record (&s->data);
  wl_proxy_destroy (s->feedback);
  free (s);
}

static void
gl_feedback_output (void *data, struct wl_proxy *feedback,
		    struct wl_output *output)
{
}

static void
gl_feedback_presented (void *data, struct wl_proxy *feedback, uint32_t secs_hi,
		       uint32_t secs_lo, uint32_t nsecs, uint32_t refresh,
		       uint32_t seq_hi, uint32_t seq_lo, uint32_t flags)
{
  double secs = ((uint64_t) secs_hi << 32 | secs_lo) + nsecs / 1e9;
  gl_finish_sample (data, gl_presentation_clock == CLOCK_MONOTONIC ? secs : 0);
}

static void
gl_feedback_discarded (void *data, struct wl_proxy *feedback)
{
  gl_finish_sample (data, 0);
}

/* Return a new sample for DATA that will be logged when the next commit of
   the surface of G is on the screen, or NULL if the compositor does not
   tell that.  */
static struct gl_sample *
gl_new_sample (struct gl_frame *g, const struct gfx_latency_sample *data)
{
  static const struct
  {
    void (*output) (void *, struct wl_proxy *, struct wl_output *);
    void (*presented) (void *, struct wl_proxy *, uint32_t, uint32_t,
		       uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
    void (*discarded) (void *, struct wl_proxy *);
  } listener
    = { gl_feedback_output, gl_feedback_presented, gl_feedback_discarded };
  struct gl_sample *s = gl_presentation ? malloc (sizeof *s) : NULL;
  if (!s)
    return NULL;
  s->g = g;
  s->data = *data;
  s->feedback
    = wl_proxy_marshal_flags (gl_presentation, GL_PRESENTATION_FEEDBACK,
			      &gl_presentation_feedback_interface, 1, 0,
			      g->wl_surface, NULL);
  if (!s->feedback)
    {
      free (s);
      return NULL;
    }
  wl_proxy_add_listener (s->feedback, (void (**) (void)) &listener, s);
  return s;
}

/* The Wayland compositor takes the next picture of the frame DATA.  */
static void
gl_frame_done (void *data, struct wl_callback *callback, uint32_t time)
{
  struct gl_frame *g = data;
  wl_callback_destroy (callback);
  g->callback = NULL;
  g->pending = false;
}

/* Handle the events that have arrived.  The lock is held.  */
static void
gl_comp_handle_events (void)
{
  wl_display_dispatch_queue_pending (gl_wl_display, gl_queue);
}

/* Draw the widget of the frame DATA again, whose subsurface has a new
   size.  This runs in the thread of GTK.  */
static gboolean
gl_shown_changed (gpointer data)
{
  struct gl_frame *g = data;
  gfx_comp_lock ();
  g->shown_source = 0;
  gfx_comp_unlock ();
  gtk_widget_queue_draw (FRAME_GTK_WIDGET (g->f));

  /* The picture that cairo drew is as large, and not needed.  */
  pgtk_cr_destroy_frame_context (g->f);
  if (FRAME_X_OUTPUT (g->f)->cr_active)
    cairo_destroy (FRAME_X_OUTPUT (g->f)->cr_active);
  FRAME_X_OUTPUT (g->f)->cr_active = NULL;
  return G_SOURCE_REMOVE;
}

#else /* !HAVE_PGTK */

/* Likewise.  Another thread that uses gl_events can have read them from
   the socket, and must call gl_comp_wake then.  */
static void
gl_comp_handle_events (void)
{
  xcb_generic_event_t *event;
  while ((event = xcb_poll_for_event (gl_events)))
    {
      xcb_window_t exposed = XCB_NONE, presented = XCB_NONE;
      xcb_window_t destroyed = XCB_NONE;
      double time = 0;
      int type = event->response_type & 0x7F;
      if (type == XCB_EXPOSE)
	exposed = ((xcb_expose_event_t *) event)->window;
      else if (type == XCB_DESTROY_NOTIFY)
	destroyed = ((xcb_destroy_notify_event_t *) event)->window;
      else if (type == XCB_GE_GENERIC && gl_present_opcode
	       && (((xcb_ge_generic_event_t *) event)->extension
		   == gl_present_opcode))
	{
	  xcb_present_complete_notify_event_t *complete = (void *) event;
	  if (complete->event_type == XCB_PRESENT_COMPLETE_NOTIFY
	      && complete->kind == XCB_PRESENT_COMPLETE_KIND_PIXMAP)
	    {
	      presented = complete->window;
	      if (complete->mode != XCB_PRESENT_COMPLETE_MODE_SKIP)
		time = complete->ust / 1e6;
	    }
	}
      free (event);

      for (struct gl_frame *g = gl_frames; g; g = g->next)
	if (g->surface == EGL_NO_SURFACE)
	  continue;
	else if (g->window == exposed)
	  g->comp.dirty = true;
	else if (g->window == destroyed)
	  g->destroyed = true;
	else if (g->window == presented)
	  {
	    g->pending = gl_unreported = false;
	    if (g->sampled)
	      {
		g->sample.presented = time;
		gfx_latency_record (&g->sample);
	      }
	    g->sampled = false;
	  }
    }
}

#endif /* !HAVE_PGTK */

/* Sleep for SECS seconds or until there may be something to present.
   The lock is held, but not during the sleep.  */
static void
gl_comp_sleep (double secs)
{
  struct pollfd fds[2] = { { .fd = gl_comp_wake_fd, .events = POLLIN } };
  int n = 1;
  int timeout = secs < 1000 ? ceil (secs * 1000) : -1;

#ifdef HAVE_PGTK
  /* The socket is shared with GDK.  Read from it only if an event for
     this thread is needed, or it would wake up for all input.  */
  bool read_p = false;
  for (struct gl_frame *g = gl_frames; g; g = g->next)
    read_p |= (g->samples
	       || (g->pending
		   && (gl_comp_changed_p (g) || gl_comp_active_p (g))));
  if (read_p && wl_display_get_error (gl_wl_display) == 0)
    {
      if (wl_display_prepare_read_queue (gl_wl_display, gl_queue) != 0)
	return;
      wl_display_flush (gl_wl_display);
      fds[n++] = (struct pollfd) { .fd = wl_display_get_fd (gl_wl_display),
				   .events = POLLIN };
    }
#else
  if (!xcb_connection_has_error (gl_events))
    fds[n++] = (struct pollfd)
      { .fd = xcb_get_file_descriptor (gl_events), .events = POLLIN };
#endif

  gl_comp_asleep = true;
  gfx_comp_unlock ();
  int ready = poll (fds, n, timeout);

#ifdef HAVE_PGTK
  if (n > 1)
    {
      if (ready > 0 && fds[1].revents)
	{
	  wl_display_read_events (gl_wl_display);
	  /* That can have taken events for GDK from the socket, which
	     Emacs waits for.  */
	  g_main_context_wakeup (NULL);
	}
      else
	wl_display_cancel_read (gl_wl_display);
    }
#endif

  gfx_comp_lock ();
  gl_comp_asleep = false;
  eventfd_t count;
  if (ready > 0 && fds[0].revents)
    eventfd_read (gl_comp_wake_fd, &count);
}

/* Tell the thread that draws about a reset of the GPU.  */
static gboolean
gl_comp_lost (gpointer data)
{
  if (gl_ready && GPOINTER_TO_UINT (data) == gl_generation)
    gl_lost ();
  return G_SOURCE_REMOVE;
}

/* A corner of a triangle of an overlay, in device pixels from the top left
   corner of the frame.  */
struct gl_overlay_vertex
{
  GLfloat x, y;
  GLfloat color[4];
  GLuint kind;			/* enum gfx_quad_kind, or GL_QUAD_... */
};

/* Kinds of quads besides those of enum gfx_quad_kind.  */
enum
  {
    /* The picture of gfx_video_take.  The members r, g, b, a are its left
       and top edge, width and height.  */
    GL_QUAD_VIDEO = GFX_QUAD_TARGET + 1,
    /* The render target of a child frame.  */
    GL_QUAD_FRAME,
    /* A picture of a canvas, like that of a video.  */
    GL_QUAD_CANVAS,
  };

/* The overlays of the present that is being made, one frame after the
   other.  Those of a child frame begin with its GL_QUAD_FRAME.  The
   canvases of a frame come next.  */
enum { GL_MAX_OVERLAY_VERTICES = 6 * 4096 };
static struct gl_overlay_vertex gl_overlays[GL_MAX_OVERLAY_VERTICES];
static int gl_overlay_count;

/* The callback of gfx_comp_draw for the frame DATA.  */
static void
gl_add_overlay (void *data, const struct gfx_quad *quad)
{
  static const int corners[6] = { 0, 1, 2, 0, 2, 3 };
  struct gl_frame *g = data;
  if (quad->kind == GFX_QUAD_SNAPSHOT && g->appears)
    {
      for (int i = 0; i < 6; i++)
	gl_overlays[g->overlay_start + i].color[3] = 1 - quad->a;
      return;
    }
  if (gl_overlay_count + 6 > GL_MAX_OVERLAY_VERTICES)
    return;
  if (quad->kind == GL_QUAD_VIDEO || quad->kind == GL_QUAD_CANVAS)
    {
      for (int i = 0; i < 6; i++)
	gl_overlays[gl_overlay_count++] = (struct gl_overlay_vertex)
	  {
	    .x = quad->x[corners[i]] * g->scale,
	    .y = quad->y[corners[i]] * g->scale,
	    .color = { quad->r * g->scale, quad->g * g->scale,
		       1 / (quad->b * g->scale), 1 / (quad->a * g->scale) },
	    .kind = quad->kind,
	  };
      return;
    }
  for (int i = 0; i < 6; i++)
    gl_overlays[gl_overlay_count++] = (struct gl_overlay_vertex)
      {
	.x = quad->x[corners[i]] * g->scale,
	.y = quad->y[corners[i]] * g->scale,
	.color = { quad->r * quad->a, quad->g * quad->a, quad->b * quad->a,
		   quad->a },
	.kind = quad->kind,
      };
}

/* Add the overlay KIND of G, which shows the part VISIBLE of a picture that
   takes the place WHOLE.  */
static void
gl_add_picture (struct gl_frame *g, int kind, const struct gfx_rect *whole,
		const struct gfx_rect *visible)
{
  float x0 = visible->x, x1 = x0 + visible->width;
  float y0 = visible->y, y1 = y0 + visible->height;
  gl_add_overlay (g, &(struct gfx_quad)
		  { .kind = kind,
		    .x = { x0, x1, x1, x0 }, .y = { y0, y0, y1, y1 },
		    .r = whole->x, .g = whole->y, .b = whole->width,
		    .a = whole->height });
}

static const char gl_overlay_vertex_shader[] = "#version 300 es\n\
layout (location = 0) in vec2 position;\n\
layout (location = 1) in vec4 color;\n\
layout (location = 2) in uint kind;\n\
uniform highp vec2 window_size;\n\
uniform highp ivec2 origin;\n\
flat out highp vec4 quad_color;\n\
flat out lowp uint quad_kind;\n\
void main ()\n\
{\n\
  quad_color = color;\n\
  quad_kind = kind;\n\
  vec2 pos = (position + vec2 (origin)) / window_size * 2.0 - 1.0;\n\
  gl_Position = vec4 (pos.x, - pos.y, 0.0, 1.0);\n\
}\n";

/* The top left corner of the textures and of the frame is at ORIGIN in the
   window.  */
static const char gl_overlay_fragment_shader[] = "#version 300 es\n\
#extension GL_EXT_blend_func_extended : enable\n\
flat in highp vec4 quad_color;\n\
flat in lowp uint quad_kind;\n\
uniform highp vec2 window_size;\n\
uniform highp ivec2 origin;\n\
uniform mediump sampler2D snapshot;\n\
uniform mediump sampler2D target;\n\
uniform mediump sampler2D video;\n\
" GL_FRAGMENT_OUTPUTS "\
void main ()\n\
{\n\
  highp ivec2 texel\n\
    = ivec2 (gl_FragCoord.x, window_size.y - gl_FragCoord.y) - origin;\n\
  if (quad_kind == 0u)\n\
    result = quad_color;\n\
  else if (quad_kind == 1u)\n\
    result = quad_color.a * texelFetch (snapshot, texel, 0);\n\
  else if (quad_kind == 3u)\n\
    result = vec4 (texture (video, (vec2 (texel) + 0.5 - quad_color.xy)\n\
				   * quad_color.zw).rgb, 1.0);\n\
  else if (quad_kind == 5u)\n\
    result = texture (video, (vec2 (texel) + 0.5 - quad_color.xy)\n\
			     * quad_color.zw);\n\
  else\n\
    result = quad_color.a * texelFetch (target, texel, 0);\n\
  cover = quad_kind >= 3u ? result.aaaa : quad_color.aaaa;\n\
}\n";

/* Only the compositor thread uses this program.  */
static GLuint gl_overlay_program;
static GLint gl_window_size, gl_origin;
static GLuint gl_overlay_vertex_array;

/* The triangle covers the window.  */
static const char gl_shader_vertex_shader[] = "#version 300 es\n\
void main ()\n\
{\n\
  gl_Position = vec4 (gl_VertexID == 1 ? 3.0 : -1.0,\n\
		      gl_VertexID == 2 ? 3.0 : -1.0, 0.0, 1.0);\n\
}\n";

/* The program of GFX_CURSOR_SHADER, or 0.  The thread that draws replaces
   it with the lock held and while gl_comp_copying is false.  What follows
   belongs to the compositor thread.  */
static GLuint gl_shader_program;
static GLuint gl_shader_vertex_array, gl_shader_buffer, gl_shader_sampler;

/* Set up the context of the compositor thread to draw the overlays.  */
static void
gl_prepare_overlays (void)
{
  glUseProgram (gl_overlay_program);
  gl_window_size = glGetUniformLocation (gl_overlay_program, "window_size");
  gl_origin = glGetUniformLocation (gl_overlay_program, "origin");
  glUniform1i (glGetUniformLocation (gl_overlay_program, "snapshot"), 0);
  glUniform1i (glGetUniformLocation (gl_overlay_program, "target"), 1);
  glUniform1i (glGetUniformLocation (gl_overlay_program, "video"), 2);

  glGenVertexArrays (1, &gl_shader_vertex_array);
  glGenBuffers (1, &gl_shader_buffer);
  glBindBufferBase (GL_UNIFORM_BUFFER, 0, gl_shader_buffer);
  glGenSamplers (1, &gl_shader_sampler);
  glSamplerParameteri (gl_shader_sampler, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glSamplerParameteri (gl_shader_sampler, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glSamplerParameteri (gl_shader_sampler, GL_TEXTURE_WRAP_S,
		       GL_CLAMP_TO_EDGE);
  glSamplerParameteri (gl_shader_sampler, GL_TEXTURE_WRAP_T,
		       GL_CLAMP_TO_EDGE);

  GLuint vertex_buffer;
  glGenVertexArrays (1, &gl_overlay_vertex_array);
  glBindVertexArray (gl_overlay_vertex_array);
  glGenBuffers (1, &vertex_buffer);
  glBindBuffer (GL_ARRAY_BUFFER, vertex_buffer);
  int stride = sizeof (struct gl_overlay_vertex);
  glVertexAttribPointer (0, 2, GL_FLOAT, GL_FALSE, stride,
			 (void *) offsetof (struct gl_overlay_vertex, x));
  glVertexAttribPointer (1, 4, GL_FLOAT, GL_FALSE, stride,
			 (void *) offsetof (struct gl_overlay_vertex, color));
  glVertexAttribIPointer (2, 1, GL_UNSIGNED_INT, stride,
			  (void *) offsetof (struct gl_overlay_vertex, kind));
  for (int i = 0; i < 3; i++)
    glEnableVertexAttribArray (i);

  glEnable (GL_BLEND);
  glBlendFunc (GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
}

/* Let the texture that is bound be scaled smoothly.  */
static void
gl_set_scaling (void)
{
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}

/* Run gl_shader_program over its part of L, whose render target was
   copied to the current surface, which is WIDTH x HEIGHT pixels.  */
static void
gl_draw_shader (struct gl_frame *l, int width, int height)
{
  struct gfx_rect a = l->shader_area;
  int x0 = l->place.x + a.x, x1 = x0 + a.width;
  int y0 = l->place.y + a.y, y1 = y0 + a.height;
  if (l != l->root)
    {
      struct gl_box v = l->place.visible;
      x0 = max (x0, v.x0), x1 = min (x1, v.x1);
      y0 = max (y0, v.y0), y1 = min (y1, v.y1);
    }
  if (x0 >= x1 || y0 >= y1)
    return;

  l->shader.left = l->place.x;
  l->shader.flip_height = height - l->place.y;
  glViewport (0, 0, width, height);
  glEnable (GL_SCISSOR_TEST);
  glScissor (x0, height - y1, x1 - x0, y1 - y0);
  glDisable (GL_BLEND);
  glUseProgram (gl_shader_program);
  glBindVertexArray (gl_shader_vertex_array);
  glBufferData (GL_UNIFORM_BUFFER, sizeof l->shader, &l->shader,
		GL_STREAM_DRAW);
  glActiveTexture (GL_TEXTURE0);
  glBindTexture (GL_TEXTURE_2D, l->texture);
  glBindSampler (0, gl_shader_sampler);
  glDrawArrays (GL_TRIANGLES, 0, 3);

  glBindSampler (0, 0);
  glBindTexture (GL_TEXTURE_2D, 0);
  glBindVertexArray (gl_overlay_vertex_array);
  glUseProgram (gl_overlay_program);
  glEnable (GL_BLEND);
  glDisable (GL_SCISSOR_TEST);
}

/* What the compositor thread makes of the source of a canvas: a texture
   with the picture SERIAL.  */
struct gl_canvas
{
  struct gl_canvas *next;	/* in gl_unused_canvases */
  unsigned generation;
  GLuint texture;
  int width, height;
  uint64_t serial;
};

/* Those that no canvas has any more, whose textures the compositor thread
   deletes.  Guarded by gfx_comp_mutex.  */
static struct gl_canvas *gl_unused_canvases;

static void
gl_drv_free_source_memory (void *data)
{
  struct gl_canvas *s = data;
  s->next = gl_unused_canvases;
  gl_unused_canvases = s;
}

/* The lock is held.  */
static void
gl_delete_unused_canvases (void)
{
  while (gl_unused_canvases)
    {
      struct gl_canvas *s = gl_unused_canvases;
      gl_unused_canvases = s->next;
      if (s->generation == gl_generation)
	glDeleteTextures (1, &s->texture);
      free (s);
    }
}

/* Bind the texture of P's source to GL_TEXTURE2, after giving it the pixels
   of P if it has others.  Return false if there is no texture for P.  */
static bool
gl_bind_canvas (struct gfx_canvas_picture *p)
{
  const struct emacs_canvas_picture *picture = &p->picture;
  struct gl_canvas *s = p->source->driver_data;
  glActiveTexture (GL_TEXTURE2);
  if (max (picture->width, picture->height) > gl_max_texture_size
      || (!s && !(p->source->driver_data = s = calloc (1, sizeof *s))))
    return false;
  if (s->generation != gl_generation || s->width != picture->width
      || s->height != picture->height)
    {
      if (s->generation == gl_generation)
	glDeleteTextures (1, &s->texture);
      s->texture = gl_new_argb_texture (picture->width, picture->height);
      glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
      glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
      s->generation = gl_generation;
      s->width = picture->width;
      s->height = picture->height;
      s->serial = 0;
    }
  glBindTexture (GL_TEXTURE_2D, s->texture);
  if (s->serial != picture->serial)
    {
      glPixelStorei (GL_UNPACK_ROW_LENGTH, picture->stride / 4);
      glTexSubImage2D (GL_TEXTURE_2D, 0, 0, 0, s->width, s->height, GL_RGBA,
		       GL_UNSIGNED_BYTE, picture->pixels);
      s->serial = picture->serial;
    }
  return true;
}

/* Draw gl_overlays to the surface of G, which is WIDTH x HEIGHT
   pixels.  */
static void
gl_draw_overlays (struct gl_frame *g, int width, int height)
{
  glViewport (0, 0, width, height);
  glUniform2f (gl_window_size, width, height);
  glBufferData (GL_ARRAY_BUFFER, gl_overlay_count * sizeof *gl_overlays,
		gl_overlays, GL_STREAM_DRAW);
  for (struct gl_frame *l = g; l; l = l->place.above)
    {
      if (l != g)
	{
	  struct gl_box v = l->place.visible;
	  glEnable (GL_SCISSOR_TEST);
	  glScissor (v.x0, height - v.y1, v.x1 - v.x0, v.y1 - v.y0);
	}
      glUniform2i (gl_origin, l->place.x, l->place.y);
      /* Binding the textures is what makes the drawing of the other
	 context visible in this one.  */
      glActiveTexture (GL_TEXTURE0);
      glBindTexture (GL_TEXTURE_2D, l->snapshot);
      glActiveTexture (GL_TEXTURE1);
      glBindTexture (GL_TEXTURE_2D, l->texture);
      int start = l->overlay_start;
      if (l != g && (l->shaded || l->canvas_count > 0))
	{
	  /* The first quad is the render target.  */
	  glDrawArrays (GL_TRIANGLES, start, 6);
	  start += 6;
	}
      if (l != g && l->shaded)
	{
	  gl_draw_shader (l, width, height);
	  struct gl_box v = l->place.visible;
	  glEnable (GL_SCISSOR_TEST);
	  glScissor (v.x0, height - v.y1, v.x1 - v.x0, v.y1 - v.y0);
	  glActiveTexture (GL_TEXTURE0);
	  glBindTexture (GL_TEXTURE_2D, l->snapshot);
	}
      for (int i = 0; i < l->canvas_count; i++)
	{
	  if (gl_bind_canvas (l->canvases[i]))
	    glDrawArrays (GL_TRIANGLES, start, 6);
	  start += 6;
	}
      GLuint video = 0;
      if (l->picture)
	{
	  glActiveTexture (GL_TEXTURE2);
	  glGenTextures (1, &video);
	  glBindTexture (GL_TEXTURE_2D, video);
	  gl_image_to_texture (GL_TEXTURE_2D, l->picture->image);
	  gl_set_scaling ();
	}
      glDrawArrays (GL_TRIANGLES, start, l->overlay_end - start);
      glDeleteTextures (1, &video);
    }
  glDisable (GL_SCISSOR_TEST);
  /* A texture that the other context deletes stays as long as it is
     bound here.  */
  glActiveTexture (GL_TEXTURE1);
  glBindTexture (GL_TEXTURE_2D, 0);
  glActiveTexture (GL_TEXTURE0);
  glBindTexture (GL_TEXTURE_2D, 0);
}

/* Copy the render target of G to its surface, which is current, with the
   framebuffer object FBO, clear the rest with BACKGROUND, and draw the
   overlays and the child frames.  */
static void
gl_comp_copy (struct gl_frame *g, GLuint fbo, const GLubyte *background)
{
  EGLint window_width = g->width, window_height = g->height;
#ifndef HAVE_PGTK
  /* The window can have another size than the frame until Emacs learns
     about it.  */
  eglQuerySurface (gl_display, g->surface, EGL_WIDTH, &window_width);
  eglQuerySurface (gl_display, g->surface, EGL_HEIGHT, &window_height);
#endif
  int width = min (g->width, window_width);
  int height = min (g->height, window_height);

  glBindFramebuffer (GL_DRAW_FRAMEBUFFER, 0);
  if (width < window_width || height < window_height)
    {
      glClearColor (background[0] / 255.0f, background[1] / 255.0f,
		    background[2] / 255.0f, background[3] / 255.0f);
      glClear (GL_COLOR_BUFFER_BIT);
    }
  /* Attaching the texture is what makes the drawing of the other context
     visible in this one.  */
  glBindFramebuffer (GL_READ_FRAMEBUFFER, fbo);
  glFramebufferTexture2D (GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
			  GL_TEXTURE_2D, g->texture, 0);
  glBlitFramebuffer (0, 0, width, height,
		     0, window_height, width, window_height - height,
		     GL_COLOR_BUFFER_BIT, GL_NEAREST);
  glFramebufferTexture2D (GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
			  GL_TEXTURE_2D, 0, 0);
  if (g->shaded)
    gl_draw_shader (g, window_width, window_height);
  if (gl_overlay_count > 0)
    gl_draw_overlays (g, window_width, window_height);
}

/* Return the earlier one of the times A and B, which are 0 if there is
   none.  */
static double
gl_earlier (double a, double b)
{
  return a > 0 && b > 0 ? min (a, b) : max (a, b);
}

static void
gl_video_destroy_fence (struct gfx_picture *p)
{
  if (p->fence)
    eglDestroySync (gl_display, p->fence);
  p->fence = NULL;
}

/* Advance the effects of G and of the child frames that it shows, and show
   the render targets with the overlays in the window of G.  The lock is
   held, but not all the time.  */
static void
gl_comp_present (struct gl_frame *g, GLuint fbo)
{
  GLubyte background[4];
  memcpy (background, g->background, sizeof background);
#ifndef HAVE_PGTK
  if (g->pending)
    gl_unreported = true;
#endif

  double now = gl_now ();
  struct gfx_latency_sample sample = { .queued = now };
  bool translucent = false;
#ifdef HAVE_PGTK
  g->animated = !gl_comp_drawn_p (g);
#endif
  gl_overlay_count = 0;
  for (struct gl_frame *l = g; l; l = l->place.above)
    {
      sample.reasons |= gfx_comp_step (&l->comp, now);
      l->overlay_start = gl_overlay_count;
      if (l != g)
	{
	  float width = (float) l->width / l->scale;
	  float height = (float) l->height / l->scale;
	  gl_add_overlay (l, &(struct gfx_quad)
			  { .kind = GL_QUAD_FRAME, .a = 1,
			    .x = { 0, width, width, 0 },
			    .y = { 0, 0, height, height } });
	}
      l->canvas_count = 0;
      for (int i = 0; i < l->comp.place_count; i++)
	{
	  struct gfx_canvas_place *place = &l->comp.places[i];
	  struct gfx_canvas_picture *p = gfx_canvas_take (place, now);
	  if (p)
	    {
	      l->canvases[l->canvas_count++] = p;
	      gl_add_picture (l, GL_QUAD_CANVAS, &place->rect, &place->clip);
	    }
	}
      l->picture = gfx_video_take (&l->comp, l->scale);
      struct gfx_rect video, visible;
      if (gfx_video_place (&l->comp, &video, &visible))
	gl_add_picture (l, GL_QUAD_VIDEO, &video, &visible);
      gfx_comp_draw (&l->comp, now, gl_add_overlay, l);
      l->overlay_end = gl_overlay_count;
      /* A child frame that fades in is not opaque.  */
      l->shaded = (gl_shader_program && !(l->appears && l->comp.fading)
		   && gfx_comp_shader (&l->comp, now, l->width, l->height,
				       &l->shader, &l->shader_area));
      l->shader.min_alpha = l->background[3] == 0xFF;
      translucent |= l->comp.fading || l->background[3] != 0xFF;
      sample.input = gl_earlier (sample.input, l->comp.scene.latency_input);
      sample.draw = gl_earlier (sample.draw, l->comp.scene.latency_draw);
      gfx_comp_presented (&l->comp, now);
      l->awaited = false;
    }

  gl_comp_frame = g;
  gl_comp_copying = true;
  gfx_comp_unlock ();

#ifdef HAVE_PGTK
  int width = g->width, height = g->height, scale = g->scale;
  wl_egl_window_resize (g->egl_window, width, height, 0, 0);
#endif
  bool shown = eglMakeCurrent (gl_display, g->surface, g->surface,
			       gl_comp_context);
  if (shown)
    {
      for (struct gl_frame *l = g; l; l = l->place.above)
	if (l->drawn)
	  glWaitSync (l->drawn, 0, GL_TIMEOUT_IGNORED);
      gl_blend_over (translucent);
      gl_comp_copy (g, fbo, background);
    }
  for (struct gl_frame *l = g; l; l = l->place.above)
    {
      glDeleteSync (l->drawn);
      l->drawn = NULL;
      glDeleteSync (l->copied);
      l->copied = shown ? glFenceSync (GL_SYNC_GPU_COMMANDS_COMPLETE, 0) : NULL;
      if (l->picture && shown)
	{
	  gl_video_destroy_fence (l->picture);
	  l->picture->fence = eglCreateSync (gl_display, EGL_SYNC_FENCE, NULL);
	}
    }
  glFlush ();

  gfx_comp_lock ();
  for (struct gl_frame *l = g; l; l = l->place.above)
    {
      if (l->picture)
	gfx_video_release (l->picture);
      l->picture = NULL;
      /* OpenGL has copied the pixels.  */
      while (l->canvas_count > 0)
	gfx_canvas_release (l->canvases[--l->canvas_count]);
    }
  gl_comp_copying = false;
  pthread_cond_broadcast (&gl_comp_cond);
  gfx_comp_unlock ();

#ifdef HAVE_PGTK
  struct wl_callback *callback = NULL;
  struct gl_sample *logged = NULL;
#endif
  if (shown)
    {
#ifdef HAVE_PGTK
      static const struct wl_callback_listener listener = { gl_frame_done };
      callback = wl_surface_frame (g->wl_surface);
      wl_callback_add_listener (callback, &listener, g);
      wl_surface_set_buffer_scale (g->wl_surface, scale);
      bool opaque = background[3] == 0xFF;
      if (opaque != g->opaque)
	wl_surface_set_opaque_region (g->wl_surface,
				      opaque ? gl_everything : NULL);
      g->opaque = opaque;
      if (gfx_latency_on_p ())
	logged = gl_new_sample (g, &sample);
      eglSwapInterval (gl_display, 0);
#else
      eglSwapInterval (gl_display, 1);
#endif
      shown = eglSwapBuffers (gl_display, g->surface);
    }
  if ((!shown && eglGetError () == EGL_CONTEXT_LOST)
      || (gl_get_reset_status && gl_get_reset_status ()))
    /* With a higher priority, this could stop the thread before GDK has
       finished reading from the socket, which the thread may wait for.  */
    g_idle_add_full (G_PRIORITY_DEFAULT, gl_comp_lost,
		     GUINT_TO_POINTER (gl_generation), NULL);
  eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
		  gl_comp_context);
#ifdef HAVE_PGTK
  /* Mesa reads from the socket of GDK as well.  */
  g_main_context_wakeup (NULL);
#else
  xcb_flush (gl_connection);
#endif

  gfx_comp_lock ();
  g->presented = gl_now ();
  g->pending = shown;
#ifdef HAVE_PGTK
  if (logged)
    {
      logged->next = g->samples;
      g->samples = logged;
    }
  else
    gfx_latency_record (&sample);
#else
  if (g->sampled)
    gfx_latency_record (&g->sample);
  g->sampled = gfx_latency_on_p ();
  g->sample = sample;
#endif
  if (!shown)
    {
      g->comp.dirty = true;
      g->comp.wake = g->presented + GL_RETRY_TIME;
    }
#ifdef HAVE_PGTK
  if (g->callback)
    wl_callback_destroy (g->callback);
  g->callback = callback;
  if (shown && (g->shown_width != width / scale
		|| g->shown_height != height / scale))
    {
      g->shown_width = width / scale;
      g->shown_height = height / scale;
      if (!g->shown_source)
	g->shown_source = g_idle_add_full (G_PRIORITY_DEFAULT,
					   gl_shown_changed, g, NULL);
    }
#endif
  gl_comp_frame = NULL;
  pthread_cond_broadcast (&gl_comp_cond);
}

static void *
gl_comp_run (void *arg)
{
  sys_thread_set_name ("gpu-compositor");
  eglBindAPI (EGL_OPENGL_ES_API);
  eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
		  gl_comp_context);
  GLuint fbo;
  glGenFramebuffers (1, &fbo);
  gl_prepare_overlays ();

  gfx_comp_lock ();
  while (!gl_comp_quit)
    {
      gl_delete_unused_canvases ();
      gl_comp_handle_events ();
      double now = gl_now (), next = INFINITY;
      struct gl_frame *g;
      for (g = gl_frames; g; g = g->next)
	{
	  double due = gl_comp_due (g, now);
	  if (due <= now)
	    break;
	  next = fmin (next, due);
	}
      if (!g)
	gl_comp_sleep (next - now);
      else if (gl_comp_changed_p (g))
	gl_comp_present (g, fbo);
      else
	/* Look for a picture of a canvas again soon: they do not come in
	   step with the display.  */
	for (; g; g = g->place.above)
	  g->comp.wake = now + GL_CANVAS_TIME;
    }
  gfx_comp_unlock ();

  eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglReleaseThread ();
  return NULL;
}

/* End the thread.  Return false if it is still running after SECS
   seconds, which can be INFINITY, because it waits for the window system.
   Call this before exit: the OpenGL driver has exit handlers that free
   what the thread uses.  */
bool
gl_comp_stop (double secs)
{
  if (!gl_comp_running)
    return true;
  if (!gfx_video_close_all (secs))
    return false;
  gfx_comp_lock ();
  gl_comp_quit = true;
  gl_comp_wake ();
  gfx_comp_unlock ();
  if (secs < INFINITY)
    {
      struct timespec end = timespec_add (current_timespec (),
					  dtotimespec (secs));
      gl_comp_running = pthread_timedjoin_np (gl_comp_thread, NULL, &end) != 0;
    }
  else
    gl_comp_running = pthread_join (gl_comp_thread, NULL) != 0;
  return !gl_comp_running;
}

/* Start the thread, with a context that shares the objects of gl_context.
   Return false if that fails.  */
static bool
gl_comp_start (void)
{
  static bool initialized;
  if (!initialized)
    {
      pthread_condattr_t attr;
      pthread_condattr_init (&attr);
      pthread_condattr_setclock (&attr, CLOCK_MONOTONIC);
      pthread_cond_init (&gl_comp_cond, &attr);
      pthread_condattr_destroy (&attr);
      gl_comp_wake_fd = eventfd (0, EFD_CLOEXEC | EFD_NONBLOCK);
      initialized = true;
    }
  gl_comp_context = eglCreateContext (gl_display, gl_config, gl_context,
				      gl_context_attributes);
  if (gl_comp_wake_fd < 0 || gl_comp_context == EGL_NO_CONTEXT)
    return false;

  /* Signals are for the other threads, except those that report a crash
     of this one.  */
  sigset_t blocked, old;
  sigfillset (&blocked);
  sigdelset (&blocked, SIGABRT);
  sigdelset (&blocked, SIGBUS);
  sigdelset (&blocked, SIGFPE);
  sigdelset (&blocked, SIGILL);
  sigdelset (&blocked, SIGSEGV);
  pthread_sigmask (SIG_SETMASK, &blocked, &old);
  gl_comp_quit = false;
  gl_comp_running = pthread_create (&gl_comp_thread, NULL, gl_comp_run,
				    NULL) == 0;
  pthread_sigmask (SIG_SETMASK, &old, NULL);
  return gl_comp_running;
}


/* EGL window surfaces.  */

static void
gl_destroy_surface (struct gl_frame *g)
{
  gfx_comp_lock ();
  while (gl_comp_frame == g)
    pthread_cond_wait (&gl_comp_cond, &gfx_comp_mutex);
  EGLSurface surface = g->surface;
  g->surface = EGL_NO_SURFACE;
  g->needs_present |= g->comp.dirty;
  g->comp.dirty = g->comp.fading = g->pending = g->awaited = false;
#ifdef HAVE_PGTK
  if (g->callback)
    wl_callback_destroy (g->callback);
  g->callback = NULL;
  while (g->samples)
    gl_finish_sample (g->samples, 0);
  g->shown_width = g->shown_height = 0;
#endif
  gfx_comp_unlock ();

  if (surface != EGL_NO_SURFACE)
    eglDestroySurface (gl_display, surface);
#ifdef HAVE_PGTK
  if (g->egl_window)
    wl_egl_window_destroy (g->egl_window);
  if (g->subsurface)
    wl_subsurface_destroy (g->subsurface);
  if (g->wl_surface)
    wl_surface_destroy (g->wl_surface);
  g->opaque = false;
  g->egl_window = NULL;
  g->subsurface = NULL;
  g->wl_surface = NULL;
  g->parent_surface = NULL;
#else
  if (surface != EGL_NO_SURFACE)
    {
      uint32_t no_events = 0;
      if (gl_present_opcode)
	xcb_present_select_input (gl_events, g->present_event, g->window, 0);
      xcb_change_window_attributes (gl_events, g->window, XCB_CW_EVENT_MASK,
				    &no_events);
      xcb_flush (gl_events);
      gfx_comp_lock ();
      gl_comp_wake ();
      gfx_comp_unlock ();
    }
#endif
}

/* Let the compositor thread present to SURFACE from now on.  Return false
   if it is EGL_NO_SURFACE.  */
static bool
gl_set_surface (struct gl_frame *g, EGLSurface surface)
{
  gfx_comp_lock ();
  g->surface = surface;
#ifndef HAVE_PGTK
  g->destroyed = false;
#endif
  gl_comp_wake ();
  gfx_comp_unlock ();
  return surface != EGL_NO_SURFACE;
}

/* Take G and the frames above it from their list.  The lock is held, and
   none of them is being copied.  */
static void
gl_clear_places (struct gl_frame *g)
{
  while (g)
    {
      struct gl_frame *above = g->place.above;
      g->root = g->place.above = NULL;
      g = above;
    }
}

/* Show nothing of G in the surface of another frame, and no child frame
   in that of G.  */
static void
gl_unlink_frame (struct gl_frame *g)
{
  gfx_comp_lock ();
  gl_comp_wait_copied (g);
  struct gl_frame *root = g->root;
  if (root && root != g)
    {
      struct gl_frame *below = root;
      while (below->place.above != g)
	below = below->place.above;
      below->place.above = g->place.above;
      g->root = g->place.above = NULL;
      root->comp.dirty = true;
      gl_comp_wake ();
    }
  else
    gl_clear_places (g);
  gfx_comp_unlock ();
}

#ifdef HAVE_PGTK

/* Find the child frames in the window of G, whose place is NEW_PLACE, and
   those in theirs.  Append them to the list that ends with BELOW, the
   lowest one first, and return the new end of the list.  */
static struct gl_frame *
gl_stack_children (struct gl_frame *g, struct gl_frame *below)
{
  below->new_place.above = NULL;
  GdkWindow *window = gtk_widget_get_window (FRAME_GTK_WIDGET (g->f));
  if (!window)
    return below;
  /* GDK has the topmost window first.  */
  for (GList *w = g_list_last (gdk_window_peek_children (window)); w;
       w = w->prev)
    {
      struct gl_frame *c = gl_frames;
      while (c && !(c->fresh && (gtk_widget_get_window (FRAME_GTK_WIDGET (c->f))
				 == w->data)))
	c = c->next;
      if (!c)
	continue;
      /* GTK moves the widget to X and Y when it draws next.  */
      int x, y;
      GtkWidget *widget = FRAME_GTK_WIDGET (c->f);
      GtkContainer *fixed = GTK_CONTAINER (gtk_widget_get_parent (widget));
      gtk_container_child_get (fixed, widget, "x", &x, "y", &y, NULL);
      struct gl_place *p = &c->new_place, *in = &g->new_place;
      p->x = in->x + x * g->scale;
      p->y = in->y + y * g->scale;
      p->visible.x0 = max (p->x, in->visible.x0);
      p->visible.y0 = max (p->y, in->visible.y0);
      p->visible.x1 = max (p->visible.x0, min (p->x + c->width,
					       in->visible.x1));
      p->visible.y1 = max (p->visible.y0, min (p->y + c->height,
					       in->visible.y1));
      below->new_place.above = c;
      below = gl_stack_children (c, c);
    }
  return below;
}

/* Find out where the child frames are in the picture of the toplevel
   frame of F, and have it shown if that has changed.  */
static void
gl_update_places (struct frame *f)
{
  struct gl_frame *root = gl_frame (root_frame (f));
  if (!root)
    return;
  root->new_place = (struct gl_place)
    { .visible = { 0, 0, root->width, root->height } };
  gl_stack_children (root, root);

  struct gl_frame *l = root;
  while (l && memcmp (&l->place, &l->new_place, sizeof l->place) == 0)
    l = l->place.above;
  if (!l)
    return;

  gfx_comp_lock ();
  gl_comp_wait_copied (root);
  gl_clear_places (root);
  for (l = root; l; l = l->place.above)
    {
      l->root = root;
      l->place = l->new_place;
    }
  root->comp.dirty = true;
  gl_comp_wake ();
  gfx_comp_unlock ();
}

/* Return the toplevel GDK window of the frame of G, which the Wayland
   surface belongs to, and store the position of the frame in it.  */
static GdkWindow *
gl_toplevel_window (struct gl_frame *g, int *x, int *y)
{
  GdkWindow *window = gtk_widget_get_window (FRAME_GTK_WIDGET (g->f));
  *x = *y = 0;
  while (window && gdk_window_get_window_type (window) == GDK_WINDOW_CHILD)
    {
      int wx, wy;
      gdk_window_get_position (window, &wx, &wy);
      *x += wx;
      *y += wy;
      window = gdk_window_get_parent (window);
    }
  return window;
}

/* Prepare the EGL surface of G, a toplevel frame, for its render target.
   Return false if the frame has no window to show it in.  */
static bool
gl_prepare_toplevel_surface (struct gl_frame *g)
{
  int x, y;
  GdkWindow *window = gl_toplevel_window (g, &x, &y);
  struct wl_surface *parent
    = window ? gdk_wayland_window_get_wl_surface (window) : NULL;
  if (!parent)
    return false;

  if (g->surface == EGL_NO_SURFACE || g->parent_surface != parent)
    {
      gl_destroy_surface (g);
      struct wl_compositor *compositor
	= gdk_wayland_display_get_wl_compositor (gl_dpyinfo->gdpy);
      g->wl_surface = wl_compositor_create_surface (compositor);
      wl_proxy_set_queue ((struct wl_proxy *) g->wl_surface, gl_queue);
      g->subsurface = wl_subcompositor_get_subsurface (gl_subcompositor,
						       g->wl_surface, parent);
      wl_subsurface_place_below (g->subsurface, parent);
      wl_subsurface_set_desync (g->subsurface);
      wl_subsurface_set_position (g->subsurface, x, y);
      g->subsurface_x = x;
      g->subsurface_y = y;
      g->egl_window = wl_egl_window_create (g->wl_surface,
					    g->width, g->height);
      if (!gl_set_surface (g, eglCreatePlatformWindowSurface (gl_display,
							      gl_config,
							      g->egl_window,
							      NULL)))
	{
	  gl_destroy_surface (g);
	  return false;
	}
      g->parent_surface = parent;
    }
  else if (g->subsurface_x != x || g->subsurface_y != y)
    {
      wl_subsurface_set_position (g->subsurface, x, y);
      g->subsurface_x = x;
      g->subsurface_y = y;
      /* The position takes effect when GTK draws next.  */
      gtk_widget_queue_draw (FRAME_GTK_WIDGET (g->f));
    }
  return true;
}

/* Prepare the surface that shows G.  Return false if there is none.  */
static bool
gl_prepare_surface (struct gl_frame *g)
{
  GtkWidget *widget = FRAME_GTK_WIDGET (g->f);
  bool shown = g->root != NULL;
  if (!FRAME_PARENT_FRAME (g->f) && !gl_prepare_toplevel_surface (g))
    return false;
  g->fresh = gtk_widget_get_mapped (widget);
  gl_update_places (g->f);
  /* What GTK has drawn there may cover the frame.  */
  if (!shown && g->root)
    gtk_widget_queue_draw (widget);
  return g->root != NULL;
}

/* Paint the widget of F on CR if F draws with OpenGL: transparent where
   the subsurface shows the frame, and with the frame's background
   elsewhere.  Return whether that was done.  GTK can ask for this in
   the middle of a cycle, when Emacs looks for input.  */
bool
gl_paint_widget (struct frame *f, cairo_t *cr)
{
  struct gl_frame *g = gl_frame (f);
  if (!g || !g->texture)
    return false;
  /* GTK also draws after it has moved or raised a child frame.  */
  gl_update_places (f);
  if (FRAME_PARENT_FRAME (f))
    {
      if (g->root)
	{
	  cairo_save (cr);
	  cairo_set_operator (cr, CAIRO_OPERATOR_CLEAR);
	  cairo_paint (cr);
	  cairo_restore (cr);
	}
      return true;
    }
  if (g->surface == EGL_NO_SURFACE && !g->in_cycle)
    {
      gfx_drv->present (f);
      /* Otherwise the desktop would shine through for a moment.  */
      gl_wait_presented (g, 0.1);
    }
  gfx_comp_lock ();
  int shown_width = g->shown_width, shown_height = g->shown_height;
  gfx_comp_unlock ();

  GLubyte bg[4];
  gl_unpack_color (FRAME_BACKGROUND_PIXEL (f), bg);
  cairo_save (cr);
  cairo_set_operator (cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_rgba (cr, bg[0] / 255.0, bg[1] / 255.0, bg[2] / 255.0,
			 gl_background_alpha (f));
  cairo_paint (cr);
  cairo_set_operator (cr, CAIRO_OPERATOR_CLEAR);
  cairo_rectangle (cr, 0, 0, shown_width, shown_height);
  cairo_fill (cr);
  cairo_restore (cr);
  return true;
}

/* GDK destroys the Wayland surface of a window that it hides.  */
static void
gl_widget_unmapped (GtkWidget *widget, gpointer data)
{
  struct gl_frame *g = data;
  g->fresh = false;
  gl_update_places (g->f);
  if (!FRAME_PARENT_FRAME (g->f))
    gl_destroy_surface (g);
}

/* A compositor need not show the subsurface where the surface above it
   is declared opaque.  GTK does that when it lays out TOPLEVEL and when
   the style changes.  */
static void
gl_clear_opaque_region (GtkWidget *toplevel)
{
  GdkWindow *window = gtk_widget_get_window (toplevel);
  if (window)
    gdk_window_set_opaque_region (window, NULL);
}

static void
gl_prepare_toplevel (GtkWidget *toplevel)
{
  g_signal_connect_swapped (toplevel, "size-allocate",
			    G_CALLBACK (gl_clear_opaque_region), toplevel);
  g_signal_connect_swapped (toplevel, "style-updated",
			    G_CALLBACK (gl_clear_opaque_region), toplevel);
  gl_clear_opaque_region (toplevel);
}

#else /* !HAVE_PGTK */

static bool
gl_prepare_surface (struct gl_frame *g)
{
  /* The X server must get what was requested so far on the other
     connection before the next picture.  */
  Display *dpy = gl_dpyinfo->display;
  if (NextRequest (dpy) != gl_synced_request)
    {
      XSync (dpy, False);
      gl_synced_request = NextRequest (dpy);
    }

  if (g->surface != EGL_NO_SURFACE)
    return true;
  g->window = FRAME_X_WINDOW (g->f);
  EGLSurface surface = eglCreatePlatformWindowSurface (gl_display, gl_config,
						       &g->window, NULL);
  if (surface != EGL_NO_SURFACE)
    {
      uint32_t events = (XCB_EVENT_MASK_EXPOSURE
			 | XCB_EVENT_MASK_STRUCTURE_NOTIFY);
      xcb_change_window_attributes (gl_events, g->window, XCB_CW_EVENT_MASK,
				    &events);
      if (gl_present_opcode)
	{
	  g->present_event = xcb_generate_id (gl_events);
	  xcb_present_select_input (gl_events, g->present_event, g->window,
				    XCB_PRESENT_EVENT_MASK_COMPLETE_NOTIFY);
	}
      /* The X server must know this before the first present, which comes
	 on the other connection.  */
      free (xcb_get_input_focus_reply (gl_events,
				       xcb_get_input_focus (gl_events), NULL));
    }
  return gl_set_surface (g, surface);
}

#endif /* !HAVE_PGTK */

/* Prepare the window of G for a present.  Return false if G has nothing
   to show or no window.  */
static bool
gl_prepare_present (struct gl_frame *g)
{
  return g->texture && gl_prepare_surface (g);
}

/* Have the compositor thread show the render target of G and its
   overlays as they are now.  The lock is held, and gl_prepare_present
   has returned true.  */
static void
gl_publish (struct gl_frame *g)
{
  g->comp.next.width = FRAME_PIXEL_WIDTH (g->f);
  g->comp.next.height = FRAME_PIXEL_HEIGHT (g->f);
  gl_unpack_color (gfx_background_color (g->f), g->background);
  /* If this is false, the thread is waiting until it can present.  */
  bool wake = (!gl_comp_changed_p (g->root) || !g->root->pending
	       || g->awaited);
#ifdef HAVE_PGTK
  wake |= g->root->animated;
#endif
  /* A new picture of a canvas is a change that did not wake the thread.  */
  for (struct gl_frame *l = g->root; l; l = l->place.above)
    wake |= l->comp.place_count > 0;
  if (wake)
    gl_comp_wake ();
  g->comp.requested |= !g->needs_present;
  gfx_comp_publish (&g->comp, g->f);
  g->needs_present = false;
#ifndef HAVE_PGTK
  /* Redisplay can draw a frame once more after it was hidden.  */
  if (g->hidden && FRAME_VISIBLE_P (g->f))
    {
      g->hidden = false;
      gl_comp_wake ();
    }
#endif
}

/* Show the render target of G and its overlays as they are now.  */
static void
gl_present (struct gl_frame *g)
{
  if (!gl_prepare_present (g))
    {
      g->needs_present = true;
      return;
    }
  gfx_comp_lock ();
  gl_publish (g);
  gfx_comp_unlock ();
}


/* Setting up and shutting down.  */

static GLuint
gl_compile_shader (GLenum type, const char *source)
{
  GLuint shader = glCreateShader (type);
  glShaderSource (shader, 1, &source, NULL);
  glCompileShader (shader);
  return shader;
}

/* Return a new program of the shaders with the source VERTEX and
   FRAGMENT, or 0 if they do not work.  In that case, and if MESSAGE is not
   NULL, set *MESSAGE to a string to xfree that says why.  */
static GLuint
gl_link_program (const char *vertex, const char *fragment, char **message)
{
  GLuint shaders[2] = { gl_compile_shader (GL_VERTEX_SHADER, vertex),
			gl_compile_shader (GL_FRAGMENT_SHADER, fragment) };
  GLuint program = glCreateProgram ();
  for (int i = 0; i < 2; i++)
    glAttachShader (program, shaders[i]);
  glLinkProgram (program);
  GLint linked = 0;
  glGetProgramiv (program, GL_LINK_STATUS, &linked);
  if (!linked && message)
    {
      char log[2000] = "";
      glGetShaderInfoLog (shaders[1], sizeof log, NULL, log);
      if (!*log)
	glGetProgramInfoLog (program, sizeof log, NULL, log);
      *message = xstrdup (*log ? log : "Unknown error");
    }
  for (int i = 0; i < 2; i++)
    glDeleteShader (shaders[i]);
  if (!linked)
    glDeleteProgram (program);
  return linked ? program : 0;
}

/* Create the objects that all frames share.  */
static bool
gl_create_objects (void)
{
  gl_program = gl_link_program (gl_vertex_shader, gl_fragment_shader, NULL);
  gl_overlay_program = gl_link_program (gl_overlay_vertex_shader,
					gl_overlay_fragment_shader, NULL);
  if (!gl_program || !gl_overlay_program)
    return false;
  glUseProgram (gl_program);
  gl_target_size = glGetUniformLocation (gl_program, "target_size");
  glUniform1i (glGetUniformLocation (gl_program, "coverage_atlas"),
	       GL_UNIT_COVERAGE);
  glUniform1i (glGetUniformLocation (gl_program, "color_texture"),
	       GL_UNIT_COLOR);

  glGenVertexArrays (1, &gl_vertex_array);
  glBindVertexArray (gl_vertex_array);
  glGenBuffers (1, &gl_vertex_buffer);
  glBindBuffer (GL_ARRAY_BUFFER, gl_vertex_buffer);
  int stride = sizeof (struct gl_quad);
  glVertexAttribPointer (0, 4, GL_SHORT, GL_FALSE, stride,
			 (void *) offsetof (struct gl_quad, x));
  glVertexAttribPointer (1, 4, GL_FLOAT, GL_FALSE, stride,
			 (void *) offsetof (struct gl_quad, tex_x));
  glVertexAttribPointer (2, 4, GL_UNSIGNED_BYTE, GL_TRUE, stride,
			 (void *) offsetof (struct gl_quad, color));
  glVertexAttribIPointer (3, 1, GL_UNSIGNED_INT, stride,
			  (void *) offsetof (struct gl_quad, source));
  for (int i = 0; i < 4; i++)
    {
      glEnableVertexAttribArray (i);
      glVertexAttribDivisor (i, 1);
    }

  const char *extensions = (const char *) glGetString (GL_EXTENSIONS);
  gl_translucent_p = (extensions
		      && strstr (extensions, "GL_EXT_blend_func_extended"));
  glEnable (GL_BLEND);
  glPixelStorei (GL_UNPACK_ALIGNMENT, 1);
  glGetIntegerv (GL_MAX_TEXTURE_SIZE, &gl_max_texture_size);
  /* The limit of a cairo surface.  */
  gl_max_texture_size = min (gl_max_texture_size, 32767);

  gl_coverage.texture = gl_new_texture (GL_R8, gl_coverage.size,
					gl_coverage.size);
  glActiveTexture (GL_TEXTURE0 + GL_UNIT_COVERAGE);
  glBindTexture (GL_TEXTURE_2D, gl_coverage.texture);
  gl_color.texture = gl_new_argb_texture (gl_color.size, gl_color.size);
  gl_color_texture = gl_color.texture;
  gl_reset_atlases ();
  /* The compositor thread uses one of the programs.  */
  glFinish ();
  return glGetError () == GL_NO_ERROR;
}

/* Find a configuration for the windows of Emacs with 8 bits per
   channel.  */
static bool
gl_choose_config (void)
{
  static const EGLint attributes[] = {
    EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
    EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
    EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
    EGL_NONE
  };
  EGLConfig configs[256];
  EGLint n = 0;
  if (!eglChooseConfig (gl_display, attributes, configs, 256, &n))
    return false;

  bool found = false;
  for (int i = 0; i < n; i++)
    {
      EGLint red, alpha;
      eglGetConfigAttrib (gl_display, configs[i], EGL_RED_SIZE, &red);
      eglGetConfigAttrib (gl_display, configs[i], EGL_ALPHA_SIZE, &alpha);
      if (red != 8)
	continue;
#ifdef HAVE_PGTK
      if (alpha == 8)
	{
	  gl_config = configs[i];
	  found = true;
	  break;
	}
#else
      EGLint visual;
      eglGetConfigAttrib (gl_display, configs[i], EGL_NATIVE_VISUAL_ID,
			  &visual);
      if (visual == XVisualIDFromVisual (gl_dpyinfo->visual))
	{
	  gl_config = configs[i];
	  found = true;
	  break;
	}
#endif
    }
  return found;
}

#ifdef HAVE_PGTK

static void
gl_presentation_clock_id (void *data, struct wl_proxy *presentation,
			  uint32_t clock)
{
  gl_presentation_clock = clock;
}

static void
gl_registry_global (void *data, struct wl_registry *registry, uint32_t name,
		    const char *interface, uint32_t version)
{
  if (strcmp (interface, wl_subcompositor_interface.name) == 0)
    gl_subcompositor = wl_registry_bind (registry, name,
					 &wl_subcompositor_interface, 1);
  else if (strcmp (interface, gl_presentation_interface.name) == 0)
    {
      static void (*const listener[]) (void *, struct wl_proxy *, uint32_t)
	= { gl_presentation_clock_id };
      gl_presentation = wl_registry_bind (registry, name,
					  &gl_presentation_interface, 1);
      wl_proxy_add_listener (gl_presentation, (void (**) (void)) listener,
			     NULL);
    }
}

static void
gl_registry_global_remove (void *data, struct wl_registry *registry,
			   uint32_t name)
{
}

/* Get the interfaces that create subsurfaces and report presents, with
   an event queue of its own so that no event for GDK is dispatched.  Return
   false if there are no subsurfaces.  */
static bool
gl_bind_interfaces (struct wl_display *display)
{
  static const struct wl_registry_listener listener = {
    gl_registry_global, gl_registry_global_remove
  };
  struct wl_event_queue *queue = wl_display_create_queue (display);
  struct wl_display *wrapper = wl_proxy_create_wrapper (display);
  wl_proxy_set_queue ((struct wl_proxy *) wrapper, queue);
  struct wl_registry *registry = wl_display_get_registry (wrapper);
  wl_proxy_wrapper_destroy (wrapper);
  wl_registry_add_listener (registry, &listener, NULL);
  wl_display_roundtrip_queue (display, queue);
  wl_registry_destroy (registry);
  if (gl_subcompositor)
    wl_proxy_set_queue ((struct wl_proxy *) gl_subcompositor, NULL);
  if (gl_presentation)
    {
      /* Get the clock.  */
      wl_display_roundtrip_queue (display, queue);
      wl_proxy_set_queue (gl_presentation, gl_queue);
    }
  wl_event_queue_destroy (queue);
  return gl_subcompositor != NULL;
}

#endif /* HAVE_PGTK */

/* Whether the context draws with the CPU, which is slower than what
   Emacs does without OpenGL.  */
static bool
gl_software_renderer_p (void)
{
  return (!gl_renderer || strstr (gl_renderer, "llvmpipe")
	  || strstr (gl_renderer, "softpipe")
	  || strstr (gl_renderer, "SwiftShader"));
}

/* Create the EGL context for gl_dpyinfo.  Return false if that does not
   work.  */
static bool
gl_init_display (void)
{
#ifdef HAVE_PGTK
  if (!GDK_IS_WAYLAND_DISPLAY (gl_dpyinfo->gdpy))
    return false;
  gl_wl_display = gdk_wayland_display_get_wl_display (gl_dpyinfo->gdpy);
  gl_queue = wl_display_create_queue (gl_wl_display);
  gl_display = eglGetPlatformDisplay (EGL_PLATFORM_WAYLAND_KHR, gl_wl_display,
				      NULL);
#else
  Visual *visual = gl_dpyinfo->visual;
  if (visual->red_mask != 0xFF0000 || visual->green_mask != 0xFF00
      || visual->blue_mask != 0xFF)
    return false;
  gl_connection = xcb_connect (DisplayString (gl_dpyinfo->display), NULL);
  gl_events = xcb_connect (DisplayString (gl_dpyinfo->display), NULL);
  gl_synced_request = 0;
  if (xcb_connection_has_error (gl_connection)
      || xcb_connection_has_error (gl_events))
    return false;
  const xcb_query_extension_reply_t *present
    = xcb_get_extension_data (gl_events, &xcb_present_id);
  gl_present_opcode = present && present->present ? present->major_opcode : 0;
  EGLAttrib screen[] = {
    EGL_PLATFORM_XCB_SCREEN_EXT, XScreenNumberOfScreen (gl_dpyinfo->screen),
    EGL_NONE
  };
  gl_display = eglGetPlatformDisplay (EGL_PLATFORM_XCB_EXT, gl_connection,
				      screen);
#endif
  if (gl_display == EGL_NO_DISPLAY
      || !eglInitialize (gl_display, NULL, NULL))
    return false;

  EGLint *attributes = gl_context_attributes;
  attributes[0] = EGL_CONTEXT_MAJOR_VERSION;
  attributes[1] = 3;
  attributes[2] = attributes[4] = EGL_NONE;
  const char *extensions = eglQueryString (gl_display, EGL_EXTENSIONS);
  if (!extensions || !strstr (extensions, "EGL_KHR_surfaceless_context")
      || !eglBindAPI (EGL_OPENGL_ES_API) || !gl_choose_config ())
    return false;
  gl_image_to_texture = ((PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)
			 eglGetProcAddress ("glEGLImageTargetTexture2DOES"));
  /* Without this, some drivers end the process when the GPU was reset.  */
  gl_get_reset_status = NULL;
  if (strstr (extensions, "EGL_EXT_create_context_robustness"))
    {
      attributes[2] = EGL_CONTEXT_OPENGL_RESET_NOTIFICATION_STRATEGY_EXT;
      attributes[3] = EGL_LOSE_CONTEXT_ON_RESET_EXT;
      gl_get_reset_status = ((PFNGLGETGRAPHICSRESETSTATUSEXTPROC)
			     eglGetProcAddress ("glGetGraphicsResetStatusEXT"));
    }
  gl_context = eglCreateContext (gl_display, gl_config, EGL_NO_CONTEXT,
				 attributes);
  if (gl_context == EGL_NO_CONTEXT || !gl_enter ())
    return false;

  gl_renderer = (const char *) glGetString (GL_RENDERER);
  char *force = getenv ("EMACS_GPU_SOFTWARE");
  if (gl_software_renderer_p () && !(force && *force))
    return false;
#ifdef HAVE_PGTK
  if (!gl_bind_interfaces (gl_wl_display))
    return false;
  gl_everything = wl_compositor_create_region
    (gdk_wayland_display_get_wl_compositor (gl_dpyinfo->gdpy));
  wl_region_add (gl_everything, 0, 0, INT32_MAX, INT32_MAX);
#else
  gl_unreported = !gl_present_opcode || gl_software_renderer_p ();
#endif
  return gl_create_objects () && gl_comp_start ();
}

static void gl_free_frame (struct gl_frame *);

/* Free everything that depends on the display.  */
static void
gl_shutdown (void)
{
  gl_comp_stop (INFINITY);
  while (gl_frames)
    gl_free_frame (gl_frames);
#ifdef HAVE_PGTK
  if (gl_subcompositor)
    wl_subcompositor_destroy (gl_subcompositor);
  gl_subcompositor = NULL;
  if (gl_presentation)
    wl_proxy_marshal_flags (gl_presentation, GL_PRESENTATION_DESTROY, NULL, 1,
			    WL_MARSHAL_FLAG_DESTROY);
  gl_presentation = NULL;
  if (gl_everything)
    wl_region_destroy (gl_everything);
  gl_everything = NULL;
  if (gl_queue)
    wl_event_queue_destroy (gl_queue);
  gl_queue = NULL;
#endif
  if (gl_display != EGL_NO_DISPLAY)
    {
      eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
		      EGL_NO_CONTEXT);
      if (gl_comp_context != EGL_NO_CONTEXT)
	eglDestroyContext (gl_display, gl_comp_context);
      if (gl_context != EGL_NO_CONTEXT)
	eglDestroyContext (gl_display, gl_context);
      eglTerminate (gl_display);
    }
#ifndef HAVE_PGTK
  if (gl_connection)
    xcb_disconnect (gl_connection);
  if (gl_events)
    xcb_disconnect (gl_events);
  gl_connection = gl_events = NULL;
#endif
  gl_display = EGL_NO_DISPLAY;
  gl_context = gl_comp_context = EGL_NO_CONTEXT;
  gl_past_cycle = NULL;
  gl_current_p = false;
  gl_shader_program = 0;
  gfx_settings.shader_duration = 0;
  gl_scratch_texture = gl_scratch_fbo = 0;
  gl_scratch_width = gl_scratch_height = 0;
  if (gl_recover_source)
    g_source_remove (gl_recover_source);
  gl_recover_source = 0;
  gl_lost_p = false;
  gl_dpyinfo = NULL;
  gl_ready = false;
  gl_generation++;
}

/* Forget DPYINFO, whose connection is about to be closed.  */
void
gl_display_closed (Display_Info *dpyinfo)
{
  if (dpyinfo == gl_dpyinfo)
    gl_shutdown ();
}

/* Return whether Emacs can draw with OpenGL, on the display that uses it
   or else on the one opened last.  */
bool
gl_available_p (void)
{
  if (!gl_ready && x_display_list && gl_dpyinfo != x_display_list)
    {
      block_input ();
      gl_dpyinfo = x_display_list;
      gl_ready = gl_init_display ();
      if (!gl_ready)
	{
	  gl_shutdown ();
	  gl_dpyinfo = x_display_list;
	}
      gl_leave ();
      unblock_input ();
    }
  return gl_ready;
}

const char *
gl_renderer_name (void)
{
  return gl_available_p () ? gl_renderer : NULL;
}

#ifndef HAVE_PGTK
/* Let the X server not fill the window of the child frame DATA when it is
   shown.  That would be visible until the first present.  */
static void
gl_clear_background (GtkWidget *widget, gpointer data)
{
  struct gl_frame *g = data;
  if (FRAME_PARENT_FRAME (g->f) && gtk_widget_get_window (widget))
    gdk_window_set_background_pattern (gtk_widget_get_window (widget), NULL);
}
#endif

#ifdef HAVE_PGTK
/* The next cycle gives the frame a render target of the new scale, which
   starts empty.  */
static void
gl_scale_changed (GtkWidget *widget, GParamSpec *property, gpointer data)
{
  struct gl_frame *g = data;
  SET_FRAME_GARBAGED (g->f);
}
#endif

/* Free the snapshot of G, and end the fade if it is still running.  A
   cycle is open.  */
static void
gl_free_snapshot (struct gl_frame *g)
{
  glDeleteTextures (1, &g->snapshot);
  g->snapshot = 0;
  g->comp.next.fade_duration = 0;
  gfx_comp_lock ();
  g->comp.scene.fade_duration = 0;
  gfx_comp_unlock ();
}

/* Make the render target of G as large as its frame, in device pixels.  */
static void
gl_resize_target (struct gl_frame *g)
{
#ifdef HAVE_PGTK
  g->scale = gtk_widget_get_scale_factor (FRAME_GTK_WIDGET (g->f));
#endif
  int scale = g->scale;
  int width = min (max (1, FRAME_PIXEL_WIDTH (g->f)) * scale,
		   gl_max_texture_size);
  int height = min (max (1, FRAME_PIXEL_HEIGHT (g->f)) * scale,
		    gl_max_texture_size);
  if (g->texture && g->width == width && g->height == height)
    return;

  if (g->snapshot)
    gl_free_snapshot (g);
  if (g->texture)
    glDeleteTextures (1, &g->texture);
  else
    glGenFramebuffers (1, &g->fbo);
  g->texture = gl_new_texture (GL_RGBA8, width, height);
  g->width = width;
  g->height = height;
  glBindFramebuffer (GL_FRAMEBUFFER, g->fbo);
  glFramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			  g->texture, 0);
  GLubyte bg[4];
  gl_unpack_color (gfx_background_color (g->f), bg);
  glClearColor (bg[0] / 255.0f, bg[1] / 255.0f, bg[2] / 255.0f,
		bg[3] / 255.0f);
  glClear (GL_COLOR_BUFFER_BIT);
}

/* If the GPU is more than this many seconds behind, wait for it.  What
   Emacs draws would show late otherwise.  */
static const double GL_MAX_LAG = 0.008;

static void
gl_limit_lag (void)
{
  if (!gl_past_cycle)
    return;
  bool wait = gl_now () - gl_past_cycle_end > GL_MAX_LAG;
  if (glClientWaitSync (gl_past_cycle, 0, wait ? 1000000000 : 0)
      != GL_TIMEOUT_EXPIRED || wait)
    {
      glDeleteSync (gl_past_cycle);
      gl_past_cycle = NULL;
    }
}

/* Have the compositor thread leave the textures of G alone.  */
static void
gl_claim_target (struct gl_frame *g)
{
  gfx_comp_lock ();
  g->in_cycle = true;
  gl_comp_wait_copied (g);
  GLsync copied = g->copied;
  g->copied = NULL;
  gfx_comp_unlock ();
  if (copied)
    {
      glWaitSync (copied, 0, GL_TIMEOUT_IGNORED);
      glDeleteSync (copied);
    }
}

/* Let the compositor thread use the textures of G again when the GPU has
   finished what was drawn before DRAWN.  The lock is held.  */
static void
gl_release_target (struct gl_frame *g, GLsync drawn)
{
  glDeleteSync (g->drawn);
  g->drawn = drawn;
  g->in_cycle = false;
}

static void gl_snapshot_canvases (struct gl_frame *, struct gl_frame *, int,
				  int);

/* Let the child frame of G, of which a cycle is open, fade in.  On
   X11, where the parent frame is not visible through a translucent child
   frame, a snapshot of it fades out.  */
static void
gl_start_fade_in (struct gl_frame *g)
{
#ifdef HAVE_PGTK
  g->appears = true;
#else
  struct frame *f = g->f, *parent = FRAME_PARENT_FRAME (f);
  struct gl_frame *p = parent ? gl_frame (parent) : NULL;
  if (!p || !p->texture)
    return;
  /* The snapshot would not have another child frame below F.  */
  for (struct gl_frame *l = gl_frames; l; l = l->next)
    if (l != g && FRAME_PARENT_FRAME (l->f) == parent
	&& FRAME_VISIBLE_P (l->f)
	&& f->left_pos < l->f->left_pos + FRAME_PIXEL_WIDTH (l->f)
	&& l->f->left_pos < f->left_pos + FRAME_PIXEL_WIDTH (f)
	&& f->top_pos < l->f->top_pos + FRAME_PIXEL_HEIGHT (l->f)
	&& l->f->top_pos < f->top_pos + FRAME_PIXEL_HEIGHT (f))
      return;
  if (!g->snapshot)
    g->snapshot = gl_new_texture (GL_RGBA8, g->width, g->height);
  glActiveTexture (GL_TEXTURE0 + GL_UNIT_UPLOAD);
  glBindTexture (GL_TEXTURE_2D, g->snapshot);
  glBindFramebuffer (GL_READ_FRAMEBUFFER, p->fbo);
  glCopyTexSubImage2D (GL_TEXTURE_2D, 0, 0, 0, f->left_pos * g->scale,
		       f->top_pos * g->scale, g->width, g->height);
  gl_snapshot_canvases (g, p, f->left_pos, f->top_pos);
#endif
  g->comp.next.fade_start = gl_now ();
  g->comp.next.fade_duration = gfx_settings.child_fade;
  g->comp.next.fade_cursor = false;
}

/* Close the cycle of G, if one is open, and return to the one around
   it.  PRESENT_P means that the drawing is to be shown now.  */
static void
gl_close_cycle (struct gl_frame *g, bool present_p)
{
  if (!g->in_cycle)
    return;
  if (gl_cycle_frame == g)
    gl_flush ();
  if (g->fade_in && !gfx_blank_p (g->f) && !FRAME_GARBAGED_P (g->f))
    {
      g->fade_in = false;
      gl_start_fade_in (g);
    }
  if (!gl_past_cycle)
    {
      gl_past_cycle = glFenceSync (GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
      gl_past_cycle_end = gl_now ();
    }
  GLsync drawn = glFenceSync (GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
  glFlush ();
  present_p = present_p && gl_prepare_present (g);
  g->needs_present = true;
  gfx_comp_lock ();
  gl_release_target (g, drawn);
  if (present_p)
    gl_publish (g);
  else
    {
      gfx_comp_hold (&g->comp);
      if (g->awaited)
	gl_comp_wake ();
    }
  gfx_comp_unlock ();

  if (gl_cycle_frame == g)
    {
      gl_cycle_frame = gl_frames;
      while (gl_cycle_frame && !gl_cycle_frame->in_cycle)
	gl_cycle_frame = gl_cycle_frame->next;
    }
}

static void
gl_free_frame (struct gl_frame *g)
{
  g->fade_in = false;
  gfx_video_close (&g->comp);
  gl_close_cycle (g, false);
  if (g->present_source)
    g_source_remove (g->present_source);
  gl_destroy_surface (g);
  gl_unlink_frame (g);
#ifdef HAVE_PGTK
  if (g->shown_source)
    g_source_remove (g->shown_source);
  g_signal_handler_disconnect (FRAME_GTK_WIDGET (g->f), g->unmap_handler);
  g_signal_handler_disconnect (FRAME_GTK_WIDGET (g->f), g->scale_handler);
#else
  g_signal_handler_disconnect (FRAME_GTK_WIDGET (g->f), g->style_handler);
#endif
  if (g->texture && gl_enter ())
    {
      glDeleteFramebuffers (1, &g->fbo);
      glDeleteTextures (1, &g->texture);
      glDeleteTextures (1, &g->snapshot);
      glDeleteSync (g->drawn);
      glDeleteSync (g->copied);
    }
  gl_leave ();
  gfx_free_frame_state (g->f);

  gfx_comp_lock ();
  gfx_forget_canvases (&g->comp);
  struct gl_frame **p = &gl_frames;
  while (*p != g)
    p = &(*p)->next;
  *p = g->next;
  gfx_comp_unlock ();
  xfree (g);
}


/* The driver.  */

static bool
gl_drv_frame_ready (struct frame *f)
{
  return gl_frame (f) != NULL;
}

static void
gl_reset_clip (struct gl_frame *g)
{
  g->clip = (struct gl_box) { 0, 0, g->width, g->height };
}

static void
gl_drv_begin_frame (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  gl_flush ();
  if (!gl_enter () || (gl_get_reset_status && gl_get_reset_status ())
#ifndef HAVE_PGTK
      || xcb_connection_has_error (gl_connection)
#endif
      )
    gl_lost ();
  gl_limit_lag ();

  gfx_comp_lock ();
  /* When one cycle follows the other, the compositor thread would hardly
     get the render target otherwise.  */
  if (g->awaited && g->root && !gl_comp_blocked_p (g->root))
    for (double end = gl_now () + 0.005;
	 g->awaited && gl_comp_wait_until (end); )
      ;
  gfx_comp_unlock ();
  gl_claim_target (g);

  /* No scene has the fade any more.  */
  if (g->snapshot && g->comp.next.fade_duration == 0)
    gl_free_snapshot (g);
  gl_resize_target (g);
  gl_reset_clip (g);
  gl_cycle_frame = g;
}

static void
gl_drv_end_frame (struct frame *f, bool present_p)
{
  struct gl_frame *g = gl_frame (f);
  gfx_comp_drawn (&g->comp);
  gl_close_cycle (g, present_p);
  gl_leave ();
  /* gl_recover does nothing if it runs while a cycle is open.  */
  if (gl_lost_p)
    gl_lost ();
}

static void
gl_drv_present (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  if (!g->in_cycle)
    gl_present (g);
  gl_leave ();
}

static gboolean
gl_present_held (gpointer data)
{
  struct gl_frame *g = data;
  g->present_source = 0;
  if (!g->in_cycle)
    gfx_present_held (g->f);
  return G_SOURCE_REMOVE;
}

static void
gl_drv_present_later (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  if (!g->present_source)
    g->present_source = g_idle_add_full (G_PRIORITY_HIGH_IDLE,
					 gl_present_held, g, NULL);
}

static bool
gl_drv_in_cycle (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  return g && g->in_cycle;
}

static bool
gl_drv_pending_present (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  return g && g->needs_present;
}

static void
gl_drv_clip_to_glyph_string (struct glyph_string *s)
{
  struct gl_frame *g = gl_frame (s->f);
  NativeRectangle r;
  get_glyph_string_clip_rect (s, &r);
  struct gl_box box = gl_scaled_box (g, r.x, r.y, r.width, r.height);
  gl_reset_clip (g);
  g->clip.x0 = max (g->clip.x0, box.x0);
  g->clip.y0 = max (g->clip.y0, box.y0);
  g->clip.x1 = min (g->clip.x1, box.x1);
  g->clip.y1 = min (g->clip.y1, box.y1);
}

static void
gl_drv_clip_to_columns (struct frame *f, int x, int width)
{
  struct gl_frame *g = gl_frame (f);
  g->clip.x0 = max (g->clip.x0, x * g->scale);
  g->clip.x1 = min (g->clip.x1, (x + width) * g->scale);
}

static void
gl_drv_clear_clip (struct frame *f)
{
  gl_reset_clip (gl_frame (f));
}

static void
gl_drv_fill_rect (struct frame *f, int x, int y, int width, int height,
		  unsigned long color)
{
  struct gl_frame *g = gl_frame (f);
  GLubyte rgba[4];
  gl_unpack_color (color, rgba);
  gl_add_quad (g, gl_scaled_box (g, x, y, width, height), GL_SOURCE_SOLID,
	       0, 0, 0, 0, rgba);
}

/* Make the scratch texture at least WIDTH x HEIGHT texels large.  */
static void
gl_grow_scratch (int width, int height)
{
  if (width <= gl_scratch_width && height <= gl_scratch_height)
    return;
  gl_scratch_width = max (width, gl_scratch_width);
  gl_scratch_height = max (height, gl_scratch_height);
  if (gl_scratch_texture)
    glDeleteTextures (1, &gl_scratch_texture);
  else
    glGenFramebuffers (1, &gl_scratch_fbo);
  gl_scratch_texture = gl_new_texture (GL_RGBA8, gl_scratch_width,
				       gl_scratch_height);
  glBindFramebuffer (GL_FRAMEBUFFER, gl_scratch_fbo);
  glFramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			  gl_scratch_texture, 0);
}

static void
gl_drv_copy_region (struct frame *f, int x, int y, int width, int height,
		    int dst_x, int dst_y)
{
  struct gl_frame *g = gl_frame (f);
  int s = g->scale;
  /* Keep both rectangles inside of the target.  */
  int left = max (0, - min (x, dst_x)), top = max (0, - min (y, dst_y));
  x = (x + left) * s, dst_x = (dst_x + left) * s;
  y = (y + top) * s, dst_y = (dst_y + top) * s;
  width = min ((width - left) * s, g->width - max (x, dst_x));
  height = min ((height - top) * s, g->height - max (y, dst_y));
  if (width <= 0 || height <= 0)
    return;

  /* OpenGL ES does not copy from a texture to itself.  */
  gl_flush ();
  gl_grow_scratch (width, height);
  glBindFramebuffer (GL_READ_FRAMEBUFFER, g->fbo);
  glBindFramebuffer (GL_DRAW_FRAMEBUFFER, gl_scratch_fbo);
  glBlitFramebuffer (x, y, x + width, y + height, 0, 0, width, height,
		     GL_COLOR_BUFFER_BIT, GL_NEAREST);
  glBindFramebuffer (GL_READ_FRAMEBUFFER, gl_scratch_fbo);
  glBindFramebuffer (GL_DRAW_FRAMEBUFFER, g->fbo);
  glBlitFramebuffer (0, 0, width, height,
		     dst_x, dst_y, dst_x + width, dst_y + height,
		     GL_COLOR_BUFFER_BIT, GL_NEAREST);
}

static bool
gl_drv_font_ready_p (struct font *font)
{
  return gl_cairo_font (font) != NULL;
}

/* A glyph is asked for only while a cycle is open.  */
static struct gfx_glyph *
gl_drv_get_glyph (struct font *font, unsigned int code, unsigned long color)
{
  struct gl_glyph *e = gl_get_glyph (font, code, gl_cycle_frame->scale,
				     color);
  return e ? &e->g : NULL;
}

static void
gl_drv_draw_glyph (struct frame *f, struct gfx_glyph *glyph, float x,
		   float ybase, unsigned long color)
{
  struct gl_frame *g = gl_frame (f);
  gl_draw_entry (g, (struct gl_glyph *) glyph,
		 lrintf (x) * g->scale + glyph->bearing_x,
		 lrintf (ybase) * g->scale - glyph->bearing_y, color);
}

static bool
gl_drv_color_font_p (struct font *font)
{
  struct gl_font *gf = gl_font (font);
  return gf && gf->color;
}

static void
gl_drv_draw_color_glyph (struct frame *f, struct font *font, unsigned int code,
			 float x, float ybase, unsigned long color)
{
  struct gfx_glyph *glyph = gl_drv_get_glyph (font, code, color);
  if (glyph)
    gl_drv_draw_glyph (f, glyph, x, ybase, color);
}

static void
gl_drv_warm_glyph_cache (struct frame *f)
{
  struct face *face = FACE_FROM_ID_OR_NULL (f, DEFAULT_FACE_ID);
  if (!face || !face->font || !gl_cairo_font (face->font))
    return;
  for (int c = 33; c < 127; c++)
    {
      unsigned code = face->font->driver->encode_char (face->font, c);
      if (code != FONT_INVALID_CODE)
	gl_get_glyph (face->font, code, gl_frame (f)->scale, 0);
    }
}

/* A sprite with a longer side is refused, so that one sprite never
   takes more than a small part of the atlas.  */
enum { GL_MAX_SPRITE = 512 };

static bool
gl_drv_draw_sprite (struct frame *f, int c, int x, int y, int width,
		    int height, unsigned long color)
{
  struct gl_frame *g = gl_frame (f);
  width *= g->scale;
  height *= g->scale;
  if (width <= 0 || height <= 0
      || width > GL_MAX_SPRITE || height > GL_MAX_SPRITE)
    return false;

  unsigned long long key
    = gl_key (GL_KEY_SPRITE, ((unsigned long long) c << 32
			      | width << 16 | height));
  struct gl_glyph *e = gl_lookup_glyph (key);
  if (!e)
    {
      unsigned char *pixels = malloc (width * height);
      if (!pixels)
	return false;
      gfx_sprite_render (c, width, height, pixels);
      e = gl_store_glyph (key, false, pixels, width, width, height, 0, 0);
      free (pixels);
    }
  gl_draw_entry (g, e, x * g->scale, y * g->scale, color);
  return true;
}

static void *
gl_drv_image_texture (struct frame *f, struct image *img, int *width,
		      int *height)
{
  struct gl_image *gi = gl_image_texture (img, gl_frame (f)->scale);
  if (gi)
    {
      *width = gi->width;
      *height = gi->height;
    }
  return gi;
}

static void
gl_drv_draw_texture (struct frame *f, void *texture, float x, float y,
		     float width, float height, float u0, float v0,
		     float u1, float v1, float alpha)
{
  struct gl_frame *g = gl_frame (f);
  struct gl_image *gi = texture;
  /* A pixel whose center is on the border of two texels shows the left or
     upper one.  The offset is larger than the rounding errors of the
     GPU.  */
  float tex_x = (u0 - 5e-7f) * gi->tex_width;
  float tex_y = (v0 - 5e-7f) * gi->tex_height;
  GLubyte rgba[4];
  memset (rgba, lrintf (alpha * 255), sizeof rgba);
  gl_use_color_texture (gi->texture);
  gl_add_quad (g, gl_scaled_box (g, lrintf (x), lrintf (y), lrintf (width),
				 lrintf (height)),
	       GL_SOURCE_COLOR, tex_x, tex_y, (u1 - u0) * gi->tex_width,
	       (v1 - v0) * gi->tex_height, rgba);
}

static void
gl_drv_draw_bitmap (struct frame *f, unsigned short *bits, int dh, int bw,
		    int width, int height, int x, int y, unsigned long color)
{
  struct gl_frame *g = gl_frame (f);
  int s = g->scale;
  width = min (width, 16);

  /* FNV-1a.  */
  unsigned long long hash = 0xCBF29CE484222325;
  for (int row = 0; row < height; row++)
    hash = (hash ^ bits[dh + row]) * 0x100000001B3;
  hash = (hash ^ (width << 8 | s)) * 0x100000001B3;
  hash = (hash ^ height) * 0x100000001B3;

  unsigned long long key = gl_key (GL_KEY_FRINGE, hash);
  struct gl_glyph *e = gl_lookup_glyph (key);
  if (!e)
    {
      int w = width * s, h = height * s;
      unsigned char *pixels = malloc (w * h);
      if (!pixels)
	return;
      /* The lowest bit is the leftmost pixel.  */
      for (int row = 0; row < h; row++)
	for (int col = 0; col < w; col++)
	  pixels[row * w + col] = bits[dh + row / s] >> (col / s) & 1 ? 255 : 0;
      e = gl_store_glyph (key, false, pixels, w, w, h, 0, 0);
      free (pixels);
    }
  gl_draw_entry (g, e, x * s, y * s, color);
}

static const cairo_user_data_key_t gl_stipple_key;

/* Return a tile of the stipple with the bitmap id STIPPLE for F, or
   NULL.  A small stipple is repeated in its tile.  */
static struct gl_glyph *
gl_stipple_tile (struct frame *f, ptrdiff_t stipple, int scale)
{
  Display_Info *dpyinfo = FRAME_DISPLAY_INFO (f);
  if (stipple <= 0 || stipple > dpyinfo->bitmaps_last)
    return NULL;
#ifdef HAVE_PGTK
  cairo_pattern_t *pattern = dpyinfo->bitmaps[stipple - 1].pattern;
#else
  cairo_pattern_t *pattern
    = x_bitmap_stipple (f, dpyinfo->bitmaps[stipple - 1].pixmap);
#endif
  cairo_surface_t *source;
  if (!pattern
      || cairo_pattern_get_surface (pattern, &source) != CAIRO_STATUS_SUCCESS)
    return NULL;

  uintptr_t serial
    = (uintptr_t) cairo_surface_get_user_data (source, &gl_stipple_key);
  if (!serial)
    {
      serial = gl_next_serial ();
      cairo_surface_set_user_data (source, &gl_stipple_key, (void *) serial,
				   NULL);
    }
  unsigned long long key
    = gl_key (GL_KEY_STIPPLE, (unsigned long long) serial << 8 | scale);
  struct gl_glyph *e = gl_lookup_glyph (key);
  if (e)
    return e;

  int width = dpyinfo->bitmaps[stipple - 1].width;
  int height = dpyinfo->bitmaps[stipple - 1].height;
#ifdef HAVE_PGTK
  width = cairo_image_surface_get_width (source);
  height = cairo_image_surface_get_height (source);
#endif
  if (width <= 0 || height <= 0)
    return NULL;
  width *= (64 + width - 1) / width;
  height *= (64 + height - 1) / height;
  cairo_surface_t *surface
    = cairo_image_surface_create (CAIRO_FORMAT_A8, width * scale,
				  height * scale);
  cairo_surface_set_device_scale (surface, scale, scale);
  cairo_t *cr = cairo_create (surface);
  cairo_pattern_set_extend (pattern, CAIRO_EXTEND_REPEAT);
  cairo_pattern_set_filter (pattern, CAIRO_FILTER_NEAREST);
  cairo_mask (cr, pattern);
  cairo_destroy (cr);
  cairo_surface_flush (surface);
  const unsigned char *data = cairo_image_surface_get_data (surface);
  if (data)
    e = gl_store_glyph (key, false, data,
			cairo_image_surface_get_stride (surface),
			width * scale, height * scale, 0, 0);
  cairo_surface_destroy (surface);
  return e;
}

static void
gl_drv_draw_stipple (struct frame *f, ptrdiff_t stipple, int x, int y,
		     int width, int height, unsigned long color)
{
  struct gl_frame *g = gl_frame (f);
  struct gl_glyph *e = gl_stipple_tile (f, stipple, g->scale);
  if (!e || e->g.width <= 0)
    return;
  /* As opaque as the background.  */
  color = (color & 0xFFFFFF) | (gfx_background_color (f) & 0xFF000000);
  struct gl_box clip = g->clip;
  struct gl_box box = gl_scaled_box (g, x, y, width, height);
  g->clip = (struct gl_box) { max (clip.x0, box.x0), max (clip.y0, box.y0),
			      min (clip.x1, box.x1), min (clip.y1, box.y1) };
  for (int ty = g->clip.y0 / e->g.height * e->g.height; ty < g->clip.y1;
       ty += e->g.height)
    for (int tx = g->clip.x0 / e->g.width * e->g.width; tx < g->clip.x1;
	 tx += e->g.width)
      gl_draw_entry (g, e, tx, ty, color);
  g->clip = clip;
}

/* Return COLOR lighter or darker, like x_alloc_lighter_color.  */
static unsigned long
gl_relief_color (unsigned long color, double factor, int delta)
{
  enum { DARK_BOOST_LIMIT = 48000 };
  GLubyte rgba[4];
  gl_unpack_color (color, rgba);
  int old[3] = { rgba[0] * 257, rgba[1] * 257, rgba[2] * 257 };
  int new[3];
  int bright = (2 * old[0] + 3 * old[1] + old[2]) / 6;
  int boost = 0;
  if (bright < DARK_BOOST_LIMIT)
    boost = delta * (1 - (double) bright / DARK_BOOST_LIMIT) * factor / 2;
  for (int i = 0; i < 3; i++)
    {
      new[i] = min (0xFFFF, factor * old[i]);
      new[i] = (factor < 1 ? max (0, new[i] - boost)
		: min (0xFFFF, new[i] + boost));
    }
  if (new[0] >> 8 == rgba[0] && new[1] >> 8 == rgba[1]
      && new[2] >> 8 == rgba[2])
    for (int i = 0; i < 3; i++)
      new[i] = min (0xFFFF, old[i] + delta);
  return (new[0] >> 8) << 16 | (new[1] >> 8) << 8 | new[2] >> 8;
}

static void
gl_drv_relief_colors (struct glyph_string *s, unsigned long *light,
		      unsigned long *dark)
{
  unsigned long base;
  if (s->face->use_box_color_for_shadows_p)
    base = s->face->box_color;
  else if (s->first_glyph->type == IMAGE_GLYPH && s->img->pixmap
	   && !IMAGE_BACKGROUND_TRANSPARENT (s->img, s->f, 0))
    base = IMAGE_BACKGROUND (s->img, s->f, 0);
  else if (s->hl == DRAW_CURSOR)
    base = gfx_drv->cursor_color (s->f);
  else
    base = s->face->background;
  *light = gl_relief_color (base, 1.2, 0x8000);
  *dark = gl_relief_color (base, 0.6, 0x4000);
}

static unsigned long
gl_drv_frame_foreground (struct frame *f)
{
  return FRAME_FOREGROUND_PIXEL (f);
}

static unsigned long
gl_drv_frame_background (struct frame *f)
{
  return FRAME_BACKGROUND_PIXEL (f);
}

static unsigned long
gl_drv_cursor_color (struct frame *f)
{
#ifdef HAVE_PGTK
  return FRAME_X_OUTPUT (f)->cursor_color;
#else
  return FRAME_X_OUTPUT (f)->cursor_pixel;
#endif
}

static float
gl_drv_background_alpha (struct frame *f, enum gfx_bg_kind kind)
{
  return gl_background_alpha (f);
}

static struct gfx_comp *
gl_drv_comp (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  return g ? &g->comp : NULL;
}

static struct frame *
gl_drv_focus_frame (struct frame *f)
{
  return FRAME_DISPLAY_INFO (f)->x_focus_frame;
}

/* Draw what the frame of P shows of canvases with a source into the snapshot
   of G, whose top left corner is at LEFT and TOP in that frame.  The calling
   thread has claimed the render target of G.  */
static void
gl_snapshot_canvases (struct gl_frame *g, struct gl_frame *p, int left,
		      int top)
{
  static const GLubyte opaque[4] = { 255, 255, 255, 255 };
  if (p->comp.place_count == 0)
    return;
  gl_flush ();
  struct gl_frame *cycle_frame = gl_cycle_frame;
  gl_cycle_frame = g;
  glBindFramebuffer (GL_FRAMEBUFFER, g->fbo);
  glFramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
			  GL_TEXTURE_2D, g->snapshot, 0);
  gfx_comp_lock ();
  while (gl_comp_copying)
    pthread_cond_wait (&gl_comp_cond, &gfx_comp_mutex);
  /* The GPU may still be filling the textures for a present.  */
  for (struct gl_frame *l = gl_frames; l; l = l->next)
    if (l->copied)
      glWaitSync (l->copied, 0, GL_TIMEOUT_IGNORED);
  for (int i = 0; i < p->comp.place_count; i++)
    {
      struct gfx_canvas_place *place = &p->comp.places[i];
      struct gl_canvas *s = place->source->driver_data;
      if (!s || s->generation != gl_generation)
	continue;
      struct gfx_rect r = place->rect, c = place->clip;
      g->clip = gl_scaled_box (g, c.x - left, c.y - top, c.width, c.height);
      gl_use_color_texture (s->texture);
      gl_add_quad (g, gl_scaled_box (g, r.x - left, r.y - top, r.width,
				     r.height),
		   GL_SOURCE_COLOR, 0, 0, s->width, s->height, opaque);
    }
  /* The compositor thread can delete the textures from now on.  */
  gl_use_color_texture (gl_color.texture);
  gfx_comp_unlock ();
  glFramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
			  GL_TEXTURE_2D, g->texture, 0);
  gl_reset_clip (g);
  gl_cycle_frame = cycle_frame;
}

static bool
gl_drv_take_snapshot (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  if (!g->texture || g->in_cycle || !gl_enter ())
    return false;
  gl_claim_target (g);
  g->appears = false;
  if (!g->snapshot)
    g->snapshot = gl_new_texture (GL_RGBA8, g->width, g->height);
  glActiveTexture (GL_TEXTURE0 + GL_UNIT_UPLOAD);
  glBindTexture (GL_TEXTURE_2D, g->snapshot);
  glBindFramebuffer (GL_READ_FRAMEBUFFER, g->fbo);
  glCopyTexSubImage2D (GL_TEXTURE_2D, 0, 0, 0, 0, 0, g->width, g->height);
  gl_snapshot_canvases (g, g, 0, 0);
  GLsync drawn = glFenceSync (GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
  glFlush ();
  gfx_comp_lock ();
  gl_release_target (g, drawn);
  if (g->awaited)
    gl_comp_wake ();
  gfx_comp_unlock ();
  gl_leave ();
  return true;
}

static char *
gl_drv_set_shader (const char *source)
{
  if (!gl_enter ())
    return source ? xstrdup ("OpenGL is not available") : NULL;
  char *message = NULL;
  GLuint program = 0;
  if (source)
    program = gl_link_program (gl_shader_vertex_shader, source, &message);
  if (program)
    {
      GLuint block = glGetUniformBlockIndex (program, "Globals");
      if (block != GL_INVALID_INDEX)
	glUniformBlockBinding (program, block, 0);
      /* The compositor thread uses the program.  */
      glFinish ();
    }
  gfx_comp_lock ();
  while (gl_comp_copying)
    pthread_cond_wait (&gl_comp_cond, &gfx_comp_mutex);
  GLuint old = gl_shader_program;
  gl_shader_program = program;
  gfx_comp_unlock ();
  glDeleteProgram (old);
  gl_leave ();
  return message;
}

/* Videos.  See struct gfx_video_driver for the threads that call these
   functions.  */

/* The context shares no objects with the other ones: Mesa crashes if one
   context deletes a buffer while another one that shares it is being
   created.  */
static void *
gl_video_new_context (void)
{
  if (!gl_image_to_texture)
    return NULL;
  EGLContext context = eglCreateContext (gl_display, gl_config, EGL_NO_CONTEXT,
					 gl_context_attributes);
  return context == EGL_NO_CONTEXT ? NULL : context;
}

static bool
gl_video_enter (void *context)
{
  return (eglBindAPI (EGL_OPENGL_ES_API)
	  && eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
			     context));
}

static void
gl_video_leave (void *context)
{
  eglMakeCurrent (gl_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglDestroyContext (gl_display, context);
  eglReleaseThread ();
}

static void *
gl_video_get_proc_address (const char *name)
{
  return eglGetProcAddress (name);
}

/* Return a file descriptor for the GPU that draws, or -1.  */
static int
gl_video_open_device (void)
{
  PFNEGLQUERYDISPLAYATTRIBEXTPROC query_display
    = ((PFNEGLQUERYDISPLAYATTRIBEXTPROC)
       eglGetProcAddress ("eglQueryDisplayAttribEXT"));
  PFNEGLQUERYDEVICESTRINGEXTPROC query_device
    = ((PFNEGLQUERYDEVICESTRINGEXTPROC)
       eglGetProcAddress ("eglQueryDeviceStringEXT"));
  EGLAttrib device;
  if (!query_display || !query_device
      || !query_display (gl_display, EGL_DEVICE_EXT, &device))
    return -1;
  const char *file = query_device ((EGLDeviceEXT) device,
				   EGL_DRM_RENDER_NODE_FILE_EXT);
  return file ? open (file, O_RDWR | O_CLOEXEC) : -1;
}

static void
gl_video_free_picture (struct gfx_picture *p)
{
  gl_video_destroy_fence (p);
  if (p->image)
    eglDestroyImage (gl_display, p->image);
  glDeleteFramebuffers (1, &p->fbo);
  glDeleteTextures (1, &p->texture);
  *p = (struct gfx_picture) { 0 };
}

static bool
gl_video_prepare_picture (struct gfx_picture *p, int width, int height)
{
  if (p->fence)
    eglClientWaitSync (gl_display, p->fence, 0, EGL_FOREVER);
  if (p->image && p->width == width && p->height == height)
    return true;

  gl_video_free_picture (p);
  if (width > gl_max_texture_size || height > gl_max_texture_size)
    return false;
  glGenTextures (1, &p->texture);
  glBindTexture (GL_TEXTURE_2D, p->texture);
  glTexStorage2D (GL_TEXTURE_2D, 1, GL_RGBA8, width, height);
  gl_set_scaling ();
  glBindTexture (GL_TEXTURE_2D, 0);
  glGenFramebuffers (1, &p->fbo);
  glBindFramebuffer (GL_FRAMEBUFFER, p->fbo);
  glFramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			  p->texture, 0);
  glBindFramebuffer (GL_FRAMEBUFFER, 0);
  p->width = width;
  p->height = height;
  p->image = eglCreateImage (gl_display, eglGetCurrentContext (),
			     EGL_GL_TEXTURE_2D,
			     (EGLClientBuffer) (uintptr_t) p->texture, NULL);
  return p->image != NULL;
}

static void
gl_video_finish_picture (struct gfx_picture *p)
{
  glFinish ();
}

static const struct gfx_video_driver gl_video_driver =
{
  .new_context = gl_video_new_context,
  .enter = gl_video_enter,
  .leave = gl_video_leave,
  .get_proc_address = gl_video_get_proc_address,
  .open_device = gl_video_open_device,
  .prepare_picture = gl_video_prepare_picture,
  .finish_picture = gl_video_finish_picture,
  .free_picture = gl_video_free_picture,
  .wake = gl_comp_wake,
};

static struct gfx_driver gl_driver =
{
  .name = "opengl",
  .frame_ready = gl_drv_frame_ready,
  .begin_frame = gl_drv_begin_frame,
  .end_frame = gl_drv_end_frame,
  .present = gl_drv_present,
  .present_later = gl_drv_present_later,
  .in_cycle = gl_drv_in_cycle,
  .pending_present = gl_drv_pending_present,
  .clip_to_glyph_string = gl_drv_clip_to_glyph_string,
  .clip_to_columns = gl_drv_clip_to_columns,
  .clear_clip = gl_drv_clear_clip,
  .fill_rect = gl_drv_fill_rect,
  .copy_region = gl_drv_copy_region,
  .font_ready_p = gl_drv_font_ready_p,
  .get_glyph = gl_drv_get_glyph,
  .draw_glyph = gl_drv_draw_glyph,
  .color_font_p = gl_drv_color_font_p,
  .draw_color_glyph = gl_drv_draw_color_glyph,
  .warm_glyph_cache = gl_drv_warm_glyph_cache,
  .draw_sprite = gl_drv_draw_sprite,
  .image_texture = gl_drv_image_texture,
  .draw_texture = gl_drv_draw_texture,
  .draw_bitmap = gl_drv_draw_bitmap,
  .draw_stipple = gl_drv_draw_stipple,
  .relief_colors = gl_drv_relief_colors,
  .frame_foreground = gl_drv_frame_foreground,
  .frame_background = gl_drv_frame_background,
  .cursor_color = gl_drv_cursor_color,
  .background_alpha = gl_drv_background_alpha,
  .comp = gl_drv_comp,
  .now = gl_now,
  .focus_frame = gl_drv_focus_frame,
  .take_snapshot = gl_drv_take_snapshot,
  .wake = gl_comp_wake,
  .free_source_memory = gl_drv_free_source_memory,
  .set_shader = gl_drv_set_shader,
  .video = &gl_video_driver,
};


/* The hooks of the terminal.  */

static void (*gl_orig_delete_frame_hook) (struct frame *);

static void
gl_delete_frame (struct frame *f)
{
  gl_disable_frame (f);
  gl_orig_delete_frame_hook (f);
}

static void (*gl_orig_frame_visible_hook) (struct frame *, bool);

/* Show or hide F.  A child frame draws like its parent frame.  */
static void
gl_frame_visible (struct frame *f, bool visible)
{
  struct frame *parent = FRAME_PARENT_FRAME (f);
#ifndef HAVE_PGTK
  struct gl_frame *g = gl_frame (f);
  if (parent && !visible && g)
    {
      gfx_comp_lock ();
      g->hidden = true;
      g->awaited = false;
      gfx_comp_unlock ();
    }
#endif
  if (visible && parent && gl_frame (parent) && gl_enable_frame (f)
      && !FRAME_VISIBLE_P (f))
    {
      gl_frame (f)->fade_in = gfx_settings.child_fade > 0;
#ifndef HAVE_PGTK
      gl_clear_background (FRAME_GTK_WIDGET (f), gl_frame (f));
#endif
    }
  gl_orig_frame_visible_hook (f, visible);
}

static void
gl_flush_display (struct frame *f)
{
  gfx_flush_display (f);
#ifndef HAVE_PGTK
  if (gl_frame (f) && NILP (Vinhibit_redisplay))
    XFlush (FRAME_X_DISPLAY (f));
#endif
}

static void
gl_frame_up_to_date (struct frame *f)
{
  gfx_frame_up_to_date (f);
#if !defined HAVE_PGTK && defined HAVE_XSYNC
  struct gl_frame *g = gl_frame (f);
  if (g && FRAME_X_OUTPUT (f)->xg_sync_end_pending_p)
    {
      /* The window manager shows the window at its new size when it
	 learns that Emacs has drawn it.  */
      gl_wait_presented (g, 0.05);
      xg_finish_frame_sync (f);
    }
#endif
}

/* Draw the cursor of W, and tell the input method where it is.  */
static void
gl_draw_window_cursor (struct window *w, struct glyph_row *row, int x, int y,
		       enum text_cursor_kinds cursor_type, int cursor_width,
		       bool on_p, bool active_p)
{
  struct frame *f = WINDOW_XFRAME (w);
  gfx_draw_window_cursor (w, row, x, y, cursor_type, cursor_width, on_p,
			  active_p);
  if (!on_p || !gl_frame (f) || w != XWINDOW (f->selected_window))
    return;
#ifdef HAVE_PGTK
  pgtk_im_set_cursor_location (f, (WINDOW_TO_FRAME_PIXEL_X (w, x)
				   + WINDOW_LEFT_FRINGE_WIDTH (w)
				   + WINDOW_LEFT_MARGIN_WIDTH (w)),
			       WINDOW_TO_FRAME_PIXEL_Y (w, y),
			       w->phys_cursor_width, w->phys_cursor_height);
#elif defined HAVE_X_I18N
  if (FRAME_XIC (f))
    xic_set_preeditarea (w, x, y);
#endif
}

/* Make the terminal of F draw with gfxterm.c.  The frames that do not
   use OpenGL still get the functions of the window system from
   there.  */
static void
gl_patch_terminal (struct frame *f)
{
  static struct redisplay_interface *rif;
  struct terminal *t = FRAME_TERMINAL (f);

  if (!rif)
    {
      gfx_fallback.rif = t->rif;
      rif = xmalloc (sizeof *rif);
      *rif = *t->rif;
      rif->write_glyphs = gfx_write_glyphs;
      rif->clear_end_of_line = gfx_clear_end_of_line;
      rif->scroll_run_hook = gfx_scroll_run;
      rif->after_update_window_line_hook = gfx_after_update_window_line;
      rif->flush_display = gl_flush_display;
      rif->draw_fringe_bitmap = gfx_draw_fringe_bitmap;
      rif->define_fringe_bitmap = gfx_define_fringe_bitmap;
      rif->destroy_fringe_bitmap = gfx_destroy_fringe_bitmap;
      rif->compute_glyph_string_overhangs = gfx_compute_glyph_string_overhangs;
      rif->draw_glyph_string = gfx_draw_glyph_string;
      rif->clear_frame_area = gfx_clear_frame_area;
      rif->clear_under_internal_border = gfx_clear_under_internal_border;
      rif->draw_window_cursor = gl_draw_window_cursor;
      rif->draw_vertical_window_border = gfx_draw_vertical_window_border;
      rif->draw_window_divider = gfx_draw_window_divider;
      rif->shift_glyphs_for_insert = gfx_shift_glyphs_for_insert;
    }
  if (t->rif == rif)
    return;
  t->rif = rif;

  gfx_fallback.update_begin = t->update_begin_hook;
  gfx_fallback.update_end = t->update_end_hook;
  gfx_fallback.clear_frame = t->clear_frame_hook;
  gfx_fallback.frame_up_to_date = t->frame_up_to_date_hook;
  t->update_begin_hook = gfx_update_begin;
  t->update_end_hook = gfx_update_end;
  t->clear_frame_hook = gfx_clear_frame;
  t->frame_up_to_date_hook = gl_frame_up_to_date;

  gl_orig_delete_frame_hook = t->delete_frame_hook;
  t->delete_frame_hook = gl_delete_frame;
  gl_orig_frame_visible_hook = t->frame_visible_invisible_hook;
  t->frame_visible_invisible_hook = gl_frame_visible;
}


/* The interface for the rest of Emacs.  */

/* Make F draw with OpenGL.  Return false if that is not possible.  */
bool
gl_enable_frame (struct frame *f)
{
  if (gl_frame (f))
    return true;
  if (!gl_available_p () || FRAME_DISPLAY_INFO (f) != gl_dpyinfo)
    return false;

  block_input ();
  struct gl_frame *g = xzalloc (sizeof *g);
  g->f = f;
  g->scale = 1;
  g->surface = EGL_NO_SURFACE;
#ifdef HAVE_PGTK
  bool toplevel = !FRAME_PARENT_FRAME (f);
#else
  bool toplevel = true;
#endif
  g->root = toplevel ? g : NULL;
  gfx_comp_lock ();
  g->next = gl_frames;
  gl_frames = g;
  gfx_comp_unlock ();
  gfx_drv = &gl_driver;
  gl_patch_terminal (f);
#ifdef HAVE_PGTK
  if (toplevel)
    gl_prepare_toplevel (FRAME_GTK_OUTER_WIDGET (f));
  GtkWidget *widget = FRAME_GTK_WIDGET (f);
  g->unmap_handler = g_signal_connect (widget, "unmap",
				       G_CALLBACK (gl_widget_unmapped), g);
  g->scale = gtk_widget_get_scale_factor (widget);
  g->scale_handler = g_signal_connect (widget, "notify::scale-factor",
				       G_CALLBACK (gl_scale_changed), g);
#else
  /* GTK sets the background after a change of the style.  */
  g->style_handler = g_signal_connect_after (FRAME_GTK_WIDGET (f),
					     "style-updated",
					     G_CALLBACK (gl_clear_background),
					     g);
#endif
  gl_enter ();
  gfx_warm_glyph_cache (f);
  gl_leave ();
  SET_FRAME_GARBAGED (f);
  unblock_input ();
  return true;
}

/* Make F use the renderer of the window system.  */
void
gl_disable_frame (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  if (g)
    {
      block_input ();
      gl_free_frame (g);
      SET_FRAME_GARBAGED (f);
#ifdef HAVE_PGTK
      /* Its surface showed its child frames.  */
      for (g = gl_frames; g; )
	if (FRAME_PARENT_FRAME (g->f) == f)
	  {
	    gl_disable_frame (g->f);
	    g = gl_frames;
	  }
	else
	  g = g->next;
#endif
      unblock_input ();
    }
}

/* Return a new cairo surface with the content of F's render target, or
   NULL.  */
cairo_surface_t *
gl_capture_frame (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  if (!g || !g->texture)
    return NULL;
  cairo_surface_t *surface
    = cairo_image_surface_create ((gl_background_alpha (f) < 1
				   ? CAIRO_FORMAT_ARGB32
				   : CAIRO_FORMAT_RGB24),
				  g->width, g->height);
  unsigned char *data = cairo_image_surface_get_data (surface);
  if (!data || !gl_enter ())
    {
      cairo_surface_destroy (surface);
      return NULL;
    }
  gl_flush ();
  int stride = cairo_image_surface_get_stride (surface);
  glBindFramebuffer (GL_READ_FRAMEBUFFER, g->fbo);
  glPixelStorei (GL_PACK_ROW_LENGTH, stride / 4);
  glReadPixels (0, 0, g->width, g->height, GL_RGBA, GL_UNSIGNED_BYTE, data);
  gl_leave ();
  for (int y = 0; y < g->height; y++)
    for (int x = 0; x < g->width; x++)
      {
	unsigned char *p = data + y * stride + x * 4;
	*(uint32_t *) p = (uint32_t) p[3] << 24 | p[0] << 16 | p[1] << 8 | p[2];
      }
  cairo_surface_mark_dirty (surface);
  cairo_surface_set_device_scale (surface, g->scale, g->scale);
  return surface;
}

/* Fill the area (X, Y, WIDTH, HEIGHT) of F with its background, now or
   when the next cycle opens.  */
void
gl_clear_area (struct frame *f, int x, int y, int width, int height)
{
  if (gl_drv_in_cycle (f))
    gl_drv_fill_rect (f, x, y, width, height, gfx_background_color (f));
  else
    gfx_queue_clear (f, x, y, width, height);
}

/* Invert the colors of the area (X, Y, WIDTH, HEIGHT) of F and show
   it.  */
void
gl_invert_area (struct frame *f, int x, int y, int width, int height)
{
  gl_drv_begin_frame (f);
  gl_flush ();
  /* The colors are multiplied with their opacity.  */
  glBlendEquationSeparate (GL_FUNC_SUBTRACT, GL_FUNC_ADD);
  glBlendFuncSeparate (GL_DST_ALPHA, GL_ONE, GL_ZERO, GL_ONE);
  gl_drv_fill_rect (f, x, y, width, height, 0xFFFFFF);
  if (gl_quad_count > 0)
    gl_draw_quads ();
  glBlendEquation (GL_FUNC_ADD);
  gl_drv_end_frame (f, true);
}

/* The window of F lost its content.  The compositor thread draws it
   again if it has a surface.  */
void
gl_expose_frame (struct frame *f)
{
  struct gl_frame *g = gl_frame (f);
  bool shown = g->surface != EGL_NO_SURFACE;
#ifndef HAVE_PGTK
  shown &= !g->hidden;
#endif
  if (!shown && !g->in_cycle && !FRAME_GARBAGED_P (f))
    gl_drv_present (f);
}

/* Note E for the latency log if it is a key press or a scroll event in a
   frame that draws with OpenGL.  */
void
gl_note_input (struct input_event *e)
{
  switch (e->kind)
    {
    case ASCII_KEYSTROKE_EVENT:
    case MULTIBYTE_CHAR_KEYSTROKE_EVENT:
    case NON_ASCII_KEYSTROKE_EVENT:
    case WHEEL_EVENT:
    case HORIZ_WHEEL_EVENT:
      break;
    default:
      return;
    }
  if (!FRAMEP (e->frame_or_window) || !gl_frame (XFRAME (e->frame_or_window)))
    return;
  /* The window system has the time in milliseconds, as a rule of the same
     clock.  */
  double now = gl_now ();
  uint32_t age = (uint32_t) (uint64_t) (now * 1000) - (uint32_t) e->timestamp;
  gfx_latency_note_input (age < 1000 ? now - age / 1000.0 : now);
}

#endif /* HAVE_GFX_GL */
