/* gfxterm.c --- platform-neutral GPU drawing policy for GNU Emacs.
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


   The gfx backend split: everything the redisplay engine needs drawn
   (glyph strings with their backgrounds, boxes, reliefs and decorations;
   compositions; cursors; fringe bitmaps; window borders and dividers;
   scroll blits; the render-cycle policy with its deferred presents) lives
   here, written against the small driver vtable in gfxdrv.h.

   The result is meant to look like that of the window system's own
   renderer; when modifying it, compare against the equivalent paths of
   nsterm.m, xterm.c and pgtkterm.c.  */

#include <config.h>

/* Built whenever a gfx driver exists: Metal (macOS) or OpenGL (GNU/Linux).  */
#if defined (HAVE_MTL) || defined (HAVE_GFX_GL)

#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#include "lisp.h"
#include "dispextern.h"
#include "frame.h"
#include "window.h"
#include "buffer.h"
#include "character.h"
#include "font.h"
#include "composite.h"
#include "xwidget.h"

#include "termchar.h"
#include "blockinput.h"
#include TERM_HEADER
#include "gfxcomp.h"
#include "gfxdrv.h"

/* The active driver, registered by the platform backend before any policy
   function can run.  */
struct gfx_driver *gfx_drv = NULL;

/* Original platform implementations for frames the GPU backend is NOT
   enabled on (tooltips, frames made without gpu-enable-for-frame and their child
   frames):
   the patched rif/hooks are terminal-wide, so without this delegation
   those frames would render nothing at all.  Captured by the platform
   glue before patching.  */
struct gfx_fallback_fns gfx_fallback = { NULL, NULL, NULL, NULL, NULL };

/* Diagnostic counters surfaced by gpu-draw-stats.  */
int mtl_dgs_call_count   = 0;  /* total draw_glyph_string calls */
int mtl_dgs_nofd_count   = 0;  /* no driver data or no cycle */
int mtl_dgs_nofont_count = 0;  /* could not resolve a font */
int mtl_dgs_drawn_count  = 0;  /* glyphs actually drawn */

/* -----------------------------------------------------------------------
   Sequence tracing (MTL_LOG_SEQ=1): begin/clear/draw/end/present flow.
   ----------------------------------------------------------------------- */

static bool
gfx_log_seq_p (void)
{
  static int on = -1;
  if (on < 0) on = getenv ("MTL_LOG_SEQ") != NULL;
  return on > 0;
}

#define GFX_SEQ(fmt, ...)                                               \
  do { if (gfx_log_seq_p ())                                            \
         fprintf (stderr, "[gfxseq] " fmt "\n", ##__VA_ARGS__); } while (0)

/* -----------------------------------------------------------------------
   Per-frame policy state.  Kept policy-side (the driver knows nothing
   about render-cycle policy), keyed by the frame pointer.
   ----------------------------------------------------------------------- */

#define GFX_MAX_PENDING_CLEARS 32

struct gfx_frame_state
{
  struct frame *f;

  /* Within the current update cycle: clear_frame ran / content was drawn.
     A cycle that only cleared (a garbaged frame, e.g. the first switch to
     a tab whose faces are not realized yet) must NOT present, or the user
     sees a blank flash before the follow-up cycle paints the real
     content.  The native backends do not flash there because their
     window-system coalesces backing-store flushes.  */
  bool cycle_saw_clear;
  bool cycle_saw_draw;

  /* Whether F was cleared and nothing but the echo area has been drawn
     since.  */
  bool blank;

  /* Expose substitute: last known pixel height of the minibuffer window.
     When it changes, update_begin clears the affected bottom strip (NS
     relies on its drawRect: expose path for the uncovered pixels; the
     gfx backend has none).  */
  int last_mini_height;

  /* Scroll-bar gutter rects queued during the layout phase (no cycle
     open yet) and flushed to background when the next cycle opens.  */
  struct { int x, y, w, h; } pending_clears[GFX_MAX_PENDING_CLEARS];
  int n_pending_clears;

  /* The internal border is to be drawn: redisplay asks for it before
     it opens the update cycle, which then draws it.  */
  bool border_pending;

  struct gfx_frame_state *next;
};

static struct gfx_frame_state *gfx_frames = NULL;

/* Whether to draw like nsterm.m where it and xterm.c differ.  */
#ifdef HAVE_NS
enum { GFX_NS_STYLE = 1 };
#else
enum { GFX_NS_STYLE = 0 };
#endif

bool gfx_suspended;

static struct gfx_frame_state *
gfx_state (struct frame *f)
{
  struct gfx_frame_state *st;
  for (st = gfx_frames; st; st = st->next)
    if (st->f == f)
      return st;
  st = xzalloc (sizeof *st);
  st->f = f;
  st->next = gfx_frames;
  gfx_frames = st;
  return st;
}

void
gfx_free_frame_state (struct frame *f)
{
  struct gfx_frame_state **p = &gfx_frames;
  while (*p)
    {
      if ((*p)->f == f)
        {
          struct gfx_frame_state *dead = *p;
          *p = dead->next;
          xfree (dead);
          return;
        }
      p = &(*p)->next;
    }
}

/* Driver available and enabled on F?  Every entry point checks this: the
   patched rif is terminal-wide, but only frames the GPU backend is
   enabled on have driver data.  */
static bool
gfx_ready (struct frame *f)
{
  return gfx_drv && !gfx_suspended && gfx_drv->frame_ready (f);
}

/* Is the GPU backend enabled on F?  For the terminal's own code.  */
bool
gfx_frame_gpu_p (struct frame *f)
{
  return gfx_ready (f);
}

/* COLOR with F's background opacity for KIND folded into its top byte
   (see GFX_COLOR_OPACITY).  */
static unsigned long
gfx_bg (struct frame *f, unsigned long color, enum gfx_bg_kind kind)
{
  if (!gfx_drv->background_alpha)
    return color;
  float a = gfx_drv->background_alpha (f, kind);
  if (a >= 1.0f)
    return color;
  unsigned long byte = lroundf (a * 255.0f);
  byte = byte < 1 ? 1 : byte > 254 ? 254 : byte;
  return (color & 0xFFFFFF) | (byte << 24);
}

unsigned long
gfx_background_color (struct frame *f)
{
  return gfx_bg (f, gfx_drv->frame_background (f), GFX_BG_DEFAULT);
}

/* COLOR for a border between windows of F.  */
static unsigned long
gfx_border_color (struct frame *f, unsigned long color)
{
  return (f->borders_respect_alpha_background
	  ? gfx_bg (f, color, GFX_BG_GLYPHS) : color);
}

/* Like gfx_bg, for a glyph string's face background BG: the default
   face's background counts as GFX_BG_DEFAULT, anything else as
   GFX_BG_GLYPHS.  */
static unsigned long
gfx_face_bg (struct frame *f, unsigned long bg)
{
  struct face *def_face = FACE_FROM_ID_OR_NULL (f, DEFAULT_FACE_ID);
  unsigned long def_bg = (def_face ? def_face->background
                          : gfx_drv->frame_background (f));
  bool def = (bg & 0xFFFFFF) == (def_bg & 0xFFFFFF);
  return gfx_bg (f, bg, def ? GFX_BG_DEFAULT : GFX_BG_GLYPHS);
}

/* Open a render cycle and flush any queued scroll-bar gutter clears (they
   were queued during layout, when no cycle was open).  Every place the
   policy opens a cycle goes through here.  */
static void
gfx_begin_frame (struct frame *f)
{
  struct gfx_frame_state *st = gfx_state (f);
  gfx_drv->begin_frame (f);
  if (st->n_pending_clears > 0)
    {
      unsigned long bg = gfx_background_color (f);
      for (int i = 0; i < st->n_pending_clears; i++)
        gfx_drv->fill_rect (f, st->pending_clears[i].x,
                            st->pending_clears[i].y,
                            st->pending_clears[i].w,
                            st->pending_clears[i].h, bg);
      st->n_pending_clears = 0;
    }
}

void
gfx_queue_clear (struct frame *f, int x, int y, int w, int h)
{
  if (w <= 0 || h <= 0 || !gfx_ready (f)) return;
  struct gfx_frame_state *st = gfx_state (f);
  if (st->n_pending_clears < GFX_MAX_PENDING_CLEARS)
    {
      st->pending_clears[st->n_pending_clears].x = x;
      st->pending_clears[st->n_pending_clears].y = y;
      st->pending_clears[st->n_pending_clears].w = w;
      st->pending_clears[st->n_pending_clears].h = h;
      st->n_pending_clears++;
    }
}

/* -----------------------------------------------------------------------
   Relief / box drawing.
   ----------------------------------------------------------------------- */

/* Fallback shade when the driver has no appearance-aware relief colors.  */
static unsigned long
gfx_shade_color (unsigned long c, double level, bool lighten)
{
  double r = (c >> 16) & 0xff, g = (c >> 8) & 0xff, b = c & 0xff;
  if (lighten) { r += (255 - r) * level; g += (255 - g) * level; b += (255 - b) * level; }
  else         { r *= (1.0 - level);     g *= (1.0 - level);     b *= (1.0 - level); }
  return ((unsigned long) r << 16) | ((unsigned long) g << 8) | (unsigned long) b;
}

static void
gfx_relief_colors (struct glyph_string *s, unsigned long *light,
                   unsigned long *dark)
{
  if (gfx_drv->relief_colors)
    {
      gfx_drv->relief_colors (s, light, dark);
      return;
    }
  struct face *face = s->face;
  unsigned long base = face->use_box_color_for_shadows_p
                       ? face->box_color : face->background;
  if (s->hl == DRAW_CURSOR)
    base = gfx_drv->cursor_color (s->f);
  *light = gfx_shade_color (base, 0.4, true);
  *dark  = gfx_shade_color (base, 0.4, false);
}

/* Draw a relief inside the rect with axis-aligned edges.  Raised: light
   top/left + dark bottom/right; sunken: the inverse.  Ports the pixel
   policy shared by ns_draw_relief and x_draw_relief_rect: the light
   region is painted first so the corners shared with the dark region end
   up dark, and when an edge is thicker than one pixel its outermost line
   is drawn in the dark relief colour (the "draw the outermost line using
   the black relief" hack in both native backends).  The diagonal corner
   taper (bezel/trapezoid) and the corner erase those backends add are
   not expressible with fill_rect and stay as a sub-pixel residual.  */
static void
gfx_draw_relief (struct glyph_string *s, int x, int y, int w, int h,
                 int hth, int vth, bool raised_p,
                 bool top_p, bool bot_p, bool left_p, bool right_p)
{
  struct frame *f = s->f;
  unsigned long light, dark;
  gfx_relief_colors (s, &light, &dark);
  unsigned long tl = raised_p ? light : dark;
  unsigned long br = raised_p ? dark  : light;
  /* Light (top/left) region first, then the dark (bottom/right) region,
     matching the native draw order so the overlapping corners go dark.  */
  if (top_p)
    gfx_drv->fill_rect (f, x, y, w, hth, tl);
  if (left_p)
    gfx_drv->fill_rect (f, x, y, vth, h, tl);
  if (bot_p)
    gfx_drv->fill_rect (f, x, y + h - hth, w, hth, br);
  if (right_p)
    gfx_drv->fill_rect (f, x + w - vth, y, vth, h, br);
  /* Outermost top/left line in the dark relief colour when the edge is
     thicker than one pixel (no-op for the common 1px relief).  */
  if (top_p && hth > 1)
    gfx_drv->fill_rect (f, x, y, w, 1, br);
  if (left_p && vth > 1)
    gfx_drv->fill_rect (f, x, y, 1, h, br);
}

/* Draw the face box / relief around glyph string S (mode line, buttons,
   etc.).  Ports ns_dumpglyphs_box_or_relief + ns_draw_box/ns_draw_relief
   with simple rectangle edges (good enough for the typical 1px relief).  */
static void
gfx_draw_glyph_string_box (struct glyph_string *s)
{
  struct face *face = s->face;
  if (!face || face->box == FACE_NO_BOX || s->for_overlaps) return;

  int hth = abs (face->box_horizontal_line_width);
  int vth = abs (face->box_vertical_line_width);
  if (hth == 0 && vth == 0) return;

  /* The glyph that carries the right box flag, as in
     x_draw_glyph_string_box: the only glyph of an image or static
     composition string, the last glyph of an automatic composition,
     else the last glyph of the string.  */
  struct glyph *last_glyph;
  if (s->cmp || s->img)
    last_glyph = s->first_glyph;
  else if (s->first_glyph->type == COMPOSITE_GLYPH
           && s->first_glyph->u.cmp.automatic)
    {
      struct glyph *end = s->row->glyphs[s->area] + s->row->used[s->area];
      struct glyph *g = s->first_glyph;
      for (last_glyph = g++;
           g < end && g->u.cmp.automatic && g->u.cmp.id == s->cmp_id
             && g->slice.cmp.to < s->cmp_to;
           last_glyph = g++)
        ;
    }
  else
    last_glyph = s->first_glyph + s->nchars - 1;
  int last_x = (s->row->full_width_p && !s->w->pseudo_window_p)
               ? WINDOW_RIGHT_EDGE_X (s->w)
               : window_box_right (s->w, s->area);
  int right_x = (s->row->full_width_p && s->extends_to_end_of_line_p
                 ? last_x - 1
                 : min (last_x, s->x + s->background_width) - 1);
  /* A mouse-face run gets box edges at its own boundaries, like NS.  */
  bool left_p  = (s->first_glyph->left_box_line_p
                  || (s->hl == DRAW_MOUSE_FACE
                      && (s->prev == NULL || s->prev->hl != s->hl)));
  bool right_p = (last_glyph->right_box_line_p
                  || (s->hl == DRAW_MOUSE_FACE
                      && (s->next == NULL || s->next->hl != s->hl)));

  int x = s->x, y = s->y, w = right_x - s->x + 1, h = s->height;
  if (w <= 0 || h <= 0) return;

  if (face->box == FACE_SIMPLE_BOX)
    {
      unsigned long c = face->box_color;
      gfx_drv->fill_rect (s->f, x, y, w, hth, c);              /* top */
      gfx_drv->fill_rect (s->f, x, y + h - hth, w, hth, c);    /* bottom */
      if (left_p)
        gfx_drv->fill_rect (s->f, x, y, vth, h, c);            /* left */
      if (right_p)
        gfx_drv->fill_rect (s->f, x + w - vth, y, vth, h, c);  /* right */
    }
  else
    gfx_draw_relief (s, x, y, w, h, hth, vth,
                     face->box == FACE_RAISED_BOX,
                     true, true, left_p, right_p);
}

/* Draw the relief around image glyph string S (tab/tool bar buttons and
   images with :relief).  Port of ns_draw_image_relief.  */
static void
gfx_draw_image_relief (struct glyph_string *s)
{
  int x1, y1, thick;
  bool raised_p, top_p, bot_p, left_p, right_p;
  int extra_x, extra_y;
  int x = s->x;
  int y = s->ybase - image_ascent (s->img, s->face, &s->slice);

  if (s->face->box != FACE_NO_BOX
      && s->first_glyph->left_box_line_p
      && s->slice.x == 0)
    x += max (s->face->box_vertical_line_width, 0);

  if (s->slice.x == 0)
    x += s->img->hmargin;
  if (s->slice.y == 0)
    y += s->img->vmargin;

  if (s->hl == DRAW_IMAGE_SUNKEN || s->hl == DRAW_IMAGE_RAISED)
    {
      if (s->face->id == TAB_BAR_FACE_ID)
        thick = (tab_bar_button_relief < 0
                 ? DEFAULT_TAB_BAR_BUTTON_RELIEF
                 : min (tab_bar_button_relief, 1000000));
      else
        thick = (tool_bar_button_relief < 0
                 ? DEFAULT_TOOL_BAR_BUTTON_RELIEF
                 : min (tool_bar_button_relief, 1000000));
      raised_p = s->hl == DRAW_IMAGE_RAISED;
    }
  else
    {
      thick = eabs (s->img->relief);
      raised_p = s->img->relief > 0;
    }

  x1 = x + s->slice.width - 1;
  y1 = y + s->slice.height - 1;

  extra_x = extra_y = 0;
  if (s->face->id == TAB_BAR_FACE_ID)
    {
      if (CONSP (Vtab_bar_button_margin)
          && FIXNUMP (XCAR (Vtab_bar_button_margin))
          && FIXNUMP (XCDR (Vtab_bar_button_margin)))
        {
          extra_x = XFIXNUM (XCAR (Vtab_bar_button_margin)) - thick;
          extra_y = XFIXNUM (XCDR (Vtab_bar_button_margin)) - thick;
        }
      else if (FIXNUMP (Vtab_bar_button_margin))
        extra_x = extra_y = XFIXNUM (Vtab_bar_button_margin) - thick;
    }
  if (s->face->id == TOOL_BAR_FACE_ID)
    {
      if (CONSP (Vtool_bar_button_margin)
          && FIXNUMP (XCAR (Vtool_bar_button_margin))
          && FIXNUMP (XCDR (Vtool_bar_button_margin)))
        {
          extra_x = XFIXNUM (XCAR (Vtool_bar_button_margin));
          extra_y = XFIXNUM (XCDR (Vtool_bar_button_margin));
        }
      else if (FIXNUMP (Vtool_bar_button_margin))
        extra_x = extra_y = XFIXNUM (Vtool_bar_button_margin);
    }

  top_p = bot_p = left_p = right_p = false;

  if (s->slice.x == 0)
    x -= thick + extra_x, left_p = true;
  if (s->slice.y == 0)
    y -= thick + extra_y, top_p = true;
  if (s->slice.x + s->slice.width == s->img->width)
    x1 += thick + extra_x, right_p = true;
  if (s->slice.y + s->slice.height == s->img->height)
    y1 += thick + extra_y, bot_p = true;

  if (thick > 0)
    gfx_draw_relief (s, x, y, x1 - x + 1, y1 - y + 1,
                     thick, thick, raised_p, top_p, bot_p, left_p, right_p);
}

/* -----------------------------------------------------------------------
   Underline metrics.
   ----------------------------------------------------------------------- */

/* Return the thickness of the lines that decorate S.  SCALED_P says
   whether it depends on the font.  */
static int
gfx_line_thickness (struct glyph_string *s, bool scaled_p)
{
  struct font *font = scaled_p ? font_for_underline_metrics (s) : NULL;
  return font && font->underline_thickness > 0 ? font->underline_thickness : 1;
}

/* Compute the underline offset below the baseline and its thickness,
   like ns_draw_text_decoration.  */
static void
gfx_underline_metrics (struct glyph_string *s, int *position, int *thickness)
{
  /* Match a previous underlined run so a continued underline stays
     seamless.  */
  if (s->prev
      && s->prev->face->underline != FACE_UNDERLINE_WAVE
      && s->prev->face->underline >= FACE_UNDERLINE_SINGLE
      && s->prev->underline_thickness > 0
      && (s->prev->face->underline_at_descent_line_p
          == s->face->underline_at_descent_line_p)
      && (s->prev->face->underline_pixels_above_descent_line
          == s->face->underline_pixels_above_descent_line))
    {
      *thickness = s->prev->underline_thickness;
      *position  = s->prev->underline_position;
      return;
    }

  struct font *font = font_for_underline_metrics (s);
  int descent = s->y + s->height - s->ybase;
  Lisp_Object val = WINDOW_BUFFER_LOCAL_VALUE (Qunderline_minimum_offset,
                                               s->w);
  int minimum_offset = FIXNATP (val) ? min (XFIXNAT (val), INT_MAX) : 1;
  val = WINDOW_BUFFER_LOCAL_VALUE (Qx_underline_at_descent_line, s->w);
  bool at_descent_line = (!(NILP (val) || EQ (val, Qunbound))
                          || s->face->underline_at_descent_line_p);
  val = WINDOW_BUFFER_LOCAL_VALUE (Qx_use_underline_position_properties,
                                   s->w);
  bool use_position_properties = !(NILP (val) || EQ (val, Qunbound));
  int th = gfx_line_thickness (s, GFX_NS_STYLE || underline_line_scaling_flag);
  int pos;

  if (at_descent_line)
    pos = descent - th - s->face->underline_pixels_above_descent_line;
  else if (use_position_properties && font && font->underline_position >= 0)
    pos = font->underline_position;
  else if (font)
    pos = (font->descent + !GFX_NS_STYLE) / 2;
  else
    pos = minimum_offset;

  if (!s->face->underline_pixels_above_descent_line)
    pos = max (pos, minimum_offset);

  /* Keep the underline inside the cell.  NS computes DESCENT as
     unsigned, so a :position larger than the descent UNDERFLOWS and the
     first clamp snaps it to the row bottom; mirror that (pos < 0 below).
     The others then draw it across the glyphs.  */
  if ((GFX_NS_STYLE && pos < 0) || descent <= pos)
    {
      pos = descent - 1;
      th = 1;
    }
  else if (descent < pos + th)
    th = GFX_NS_STYLE ? 1 : descent - pos;

  *position = pos;
  *thickness = th;
}

/* -----------------------------------------------------------------------
   Composition glyph strings.
   ----------------------------------------------------------------------- */

/* Draw the outline of a rectangle in COLOR, with lines LINE_WIDTH
   pixels wide inside of it.  */
static void
gfx_draw_outline (struct frame *f, int x, int y, int width, int height,
                  int line_width, unsigned long color)
{
  int t = min (line_width, min (width, height));
  if (t <= 0)
    return;
  gfx_drv->fill_rect (f, x, y, width, t, color);
  gfx_drv->fill_rect (f, x, y + height - t, width, t, color);
  gfx_drv->fill_rect (f, x, y, t, height, color);
  gfx_drv->fill_rect (f, x + width - t, y, t, height, color);
}

/* Draw GLYPH of FONT at X, Y for S.  COLOR_FONT_P is what the driver's
   color_font_p says about FONT.  */
static void
gfx_draw_font_glyph (struct glyph_string *s, struct font *font,
                     bool color_font_p, unsigned int glyph, int x, int y,
                     unsigned long fg)
{
  /* Drawing it twice makes up for a missing bold font.  NS does that for
     compositions only.  */
  int times = (s->face && s->face->overstrike
               && (!GFX_NS_STYLE || s->first_glyph->type == COMPOSITE_GLYPH)
               ? 2 : 1);
  struct gfx_glyph *ge = (color_font_p ? NULL
                          : gfx_drv->get_glyph (font, glyph, fg));
  if (color_font_p || (ge && ge->width > 0))
    mtl_dgs_drawn_count++;
  for (int i = 0; i < times; i++)
    if (color_font_p)
      gfx_drv->draw_color_glyph (s->f, font, glyph, (float) (x + i),
                                 (float) y, fg);
    else if (ge && ge->width > 0)
      gfx_drv->draw_glyph (s->f, ge, (float) (x + i), (float) y, fg);
}

/* Draw glyph IDs s->char2b[FROM..TO) sequentially from (X, Y baseline),
   advancing by the integer widths that the font driver reports, like
   its draw method.  */
static void
gfx_draw_cmp_run (struct glyph_string *s, struct font *font,
                  unsigned long fg, int from, int to, int x, int y)
{
  bool color_font = gfx_drv->color_font_p (font);
  for (int k = from; k < to; k++)
    {
      unsigned int g = s->char2b[k];
      gfx_draw_font_glyph (s, font, color_font, g, x, y, fg);
      struct font_metrics metrics;
      font->driver->text_extents (font, &g, 1, &metrics);
      x += metrics.width;
    }
}

/* Draw a composition glyph string: combining accents, ligatures and
   shaped scripts (Arabic, Indic).  Mirrors
   ns_draw_composite_glyph_string_foreground but renders through the
   driver's glyph atlas instead of font->driver->draw.  char2b[] holds
   glyph IDs indexed by the composition/gstring index (see
   fill_composite_glyph_string / fill_gstring_glyph_string) and s->font
   is the composition's font (it can differ from the face font).  */
static void
gfx_draw_composite_glyph_string (struct glyph_string *s, unsigned long fg)
{
  int x;
  if (s->face && s->face->box != FACE_NO_BOX && s->first_glyph->left_box_line_p)
    x = s->x + max (s->face->box_vertical_line_width, 0);
  else
    x = s->x;

  if (!s->font || !gfx_drv->font_ready_p (s->font) || s->font_not_found_p)
    {
      /* Placeholder outline when the composition's font is missing.  */
      if (s->cmp_from == 0 && !GFX_NS_STYLE)
        gfx_draw_outline (s->f, x, s->y, s->width, s->height, 1, fg);
      else if (s->cmp_from == 0)
        {
          unsigned long cc = gfx_drv->cursor_color (s->f);
          gfx_drv->fill_rect (s->f, s->x, s->y, s->width - 1, 1, cc);
          gfx_drv->fill_rect (s->f, s->x, s->y + s->height - 2,
                              s->width - 1, 1, cc);
          gfx_drv->fill_rect (s->f, s->x, s->y, 1, s->height - 1, cc);
          gfx_drv->fill_rect (s->f, s->x + s->width - 2, s->y,
                              1, s->height - 1, cc);
        }
      return;
    }

  if (!s->first_glyph->u.cmp.automatic)
    {
      /* Static composition: each glyph at an explicit offset from the
         table.  */
      int y = s->ybase;
      int i, j;
      for (i = 0, j = s->cmp_from; i < s->nchars; i++, j++)
        if (COMPOSITION_GLYPH (s->cmp, j) != '\t')
          {
            int xx = x + s->cmp->offsets[j * 2];
            int yy = y - s->cmp->offsets[j * 2 + 1];
            gfx_draw_cmp_run (s, s->font, fg, j, j + 1, xx, yy);
          }
    }
  else
    {
      /* Automatic composition (shaping): LGLYPHs, some with adjustments.  */
      Lisp_Object gstring = composition_gstring_from_id (s->cmp_id);
      int y = s->ybase;
      int width = 0, i, j;

      for (i = j = s->cmp_from; i < s->cmp_to; i++)
        {
          Lisp_Object glyph = LGSTRING_GLYPH (gstring, i);
          if (NILP (LGLYPH_ADJUSTMENT (glyph)))
            width += LGLYPH_WIDTH (glyph);
          else
            {
              if (j < i)
                {
                  gfx_draw_cmp_run (s, s->font, fg, j, i, x, y);
                  x += width;
                }
              gfx_draw_cmp_run (s, s->font, fg, i, i + 1,
                                x + LGLYPH_XOFF (glyph),
                                y + LGLYPH_YOFF (glyph));
              x += LGLYPH_WADJUST (glyph);
              width = 0;
              j = i + 1;
            }
        }
      if (j < i)
        gfx_draw_cmp_run (s, s->font, fg, j, i, x, y);
    }
}

/* -----------------------------------------------------------------------
   Glyphless glyph strings.
   ----------------------------------------------------------------------- */

/* Draw the ASCII string STR[0..LEN) in S's font from (X, Y baseline),
   advancing by the integer widths the font driver reports, which are
   what redisplay placed the rows of a glyphless box with.  */
static void
gfx_draw_glyphless_row (struct glyph_string *s, unsigned long fg,
                        const char *str, int len, int x, int y)
{
  for (int j = 0; j < len; j++)
    {
      unsigned code = s->font->driver->encode_char (s->font, str[j]);
      if (code == FONT_INVALID_CODE)
        continue;
      struct gfx_glyph *ge = gfx_drv->get_glyph (s->font, code, fg);
      if (ge && ge->width > 0)
        gfx_drv->draw_glyph (s->f, ge, (float) x, (float) y, fg);
      struct font_metrics metrics;
      s->font->driver->text_extents (s->font, &code, 1, &metrics);
      x += metrics.width;
    }
}

/* Draw a glyphless glyph string: for each character its hex code or
   acronym in two rows inside a box, or an empty box.  Mirrors
   ns_draw_glyphless_glyph_string_foreground.  */
static void
gfx_draw_glyphless_glyph_string (struct glyph_string *s, unsigned long fg)
{
  struct glyph *glyph = s->first_glyph;
  bool font_ok = s->font && gfx_drv->font_ready_p (s->font);
  int x;

  if (s->face && s->face->box != FACE_NO_BOX && s->first_glyph->left_box_line_p)
    x = s->x + max (s->face->box_vertical_line_width, 0);
  else
    x = s->x;

  for (int i = 0; i < s->nchars; i++, glyph++)
    {
      char buf[8];
      const char *str = NULL;
      int len = glyph->u.glyphless.len;

      if (glyph->u.glyphless.method == GLYPHLESS_DISPLAY_ACRONYM)
        {
          if (len > 0
              && CHAR_TABLE_P (Vglyphless_char_display)
              && (CHAR_TABLE_EXTRA_SLOTS (XCHAR_TABLE (Vglyphless_char_display))
                  >= 1))
            {
              Lisp_Object acronym
                = (! glyph->u.glyphless.for_no_font
                   ? CHAR_TABLE_REF (Vglyphless_char_display,
                                     glyph->u.glyphless.ch)
                   : XCHAR_TABLE (Vglyphless_char_display)->extras[0]);
              if (CONSP (acronym))
                acronym = XCAR (acronym);
              if (STRINGP (acronym))
                str = SSDATA (acronym);
            }
        }
      else if (glyph->u.glyphless.method == GLYPHLESS_DISPLAY_HEX_CODE)
        {
          unsigned int ch = glyph->u.glyphless.ch;
          eassume (ch <= MAX_CHAR);
          snprintf (buf, 8, "%0*X", ch < 0x10000 ? 4 : 6, ch);
          str = buf;
        }

      if (str && font_ok)
        {
          /* All LEN characters of STR are ASCII.  */
          int upper_len = (len + 1) / 2;
          gfx_draw_glyphless_row (s, fg, str, upper_len,
                                  x + glyph->slice.glyphless.upper_xoff,
                                  s->ybase + glyph->slice.glyphless.upper_yoff);
          gfx_draw_glyphless_row (s, fg, str + upper_len, len - upper_len,
                                  x + glyph->slice.glyphless.lower_xoff,
                                  s->ybase + glyph->slice.glyphless.lower_yoff);
        }
      if (glyph->u.glyphless.method != GLYPHLESS_DISPLAY_THIN_SPACE)
        {
          /* On NS, the box keeps the face's foreground under the cursor
             and leaves a gap to the next one.  */
          unsigned long bc = (GFX_NS_STYLE && s->face
                              ? s->face->foreground : fg);
          int by = s->ybase - glyph->ascent;
          int bw = glyph->pixel_width - GFX_NS_STYLE;
          int bh = glyph->ascent + glyph->descent - GFX_NS_STYLE;
          gfx_drv->fill_rect (s->f, x, by, bw, 1, bc);
          gfx_drv->fill_rect (s->f, x, by + bh - 1, bw, 1, bc);
          gfx_drv->fill_rect (s->f, x, by, 1, bh, bc);
          gfx_drv->fill_rect (s->f, x + bw - 1, by, 1, bh, bc);
        }
      x += glyph->pixel_width;
    }
}

/* -----------------------------------------------------------------------
   Glyph string drawing (the heart of the policy).
   ----------------------------------------------------------------------- */

/* Set *FG and *BG to the colors of S drawn as the cursor: the
   background of the frame (like macfont_draw) or of the face (like
   xterm.c) on the cursor color, or the colors of the face swapped if its
   background is the cursor color.  */
static void
gfx_cursor_colors (struct glyph_string *s, unsigned long *fg,
                   unsigned long *bg)
{
  *fg = (!GFX_NS_STYLE && s->face
         ? s->face->background : gfx_drv->frame_background (s->f));
  *bg = gfx_drv->cursor_color (s->f);
  if (s->face && ((s->face->background ^ *bg) & 0xFFFFFF) == 0)
    {
      *fg = s->face->background;
      *bg = s->face->foreground;
    }
}

/* Draw the cursor on the stretch glyph string S, one column wide.  It is
   on the right edge of the stretch in R2L rows.  */
static void
gfx_draw_stretch_cursor (struct glyph_string *s, int y, int height)
{
  int left, area_width;
  window_box (s->w, TEXT_AREA, &left, NULL, &area_width, NULL);
  int x0 = max (s->x, left);
  int x1 = min (s->x + s->background_width, left + area_width);
  int width = min (FRAME_COLUMN_WIDTH (s->f), x1 - x0);
  unsigned long fg, bg;
  gfx_cursor_colors (s, &fg, &bg);
  if (width > 0)
    gfx_drv->fill_rect (s->f, s->row->reversed_p ? x1 - width : x0, y,
                        width, height, bg);
}

/* Fill the background of S, unless that is done already.  A string
   drawn as the cursor gets the cursor color, except for an image, which
   gets an outline (gfx_draw_glyph_string_impl), and a stretch, unless
   x-stretch-cursor is non-nil.  The fill is inset
   vertically by the box line width, exactly like the NS backend
   (ns_maybe_dumpglyphs_background): for a boxed face (e.g. the selected
   tab-bar tab) this leaves the box edge rows untouched so the relief
   drawn afterwards is not overwritten and then redrawn.  */
static void
gfx_draw_glyph_string_background (struct glyph_string *s)
{
  if (s->background_filled_p)
    return;

  struct frame *f = s->f;
  struct face *face = s->face;
  bool image = s->first_glyph && s->first_glyph->type == IMAGE_GLYPH;
  bool cursor = s->hl == DRAW_CURSOR && !image;
  bool stretch_cursor = (cursor && !x_stretch_cursor_p && s->first_glyph
                         && s->first_glyph->type == STRETCH_GLYPH);
  /* Images get the full cell height: NS fills s->height without the
     box inset there (ns_dumpglyphs_image notes the inset "was causing
     problems w/tabbar mode"), and the face box is drawn after the
     image anyway.  */
  int blw = (face && !image) ? max (face->box_horizontal_line_width, 0) : 0;
  int y = s->y + blw, h = s->height - 2 * blw;
  unsigned long fg, bg = gfx_face_bg (f, face ? face->background : 0xFFFFFF);
  if (cursor && !stretch_cursor)
    gfx_cursor_colors (s, &fg, &bg);
  gfx_drv->fill_rect (f, s->x, y, s->background_width, h, bg);
  /* A face stipple paints its set bits in the face's foreground over the
     background, as on X, stretch glyphs included (NS shows none on
     those).  Like NS, none under the cursor or an image.  The pattern
     is anchored to the frame, so stipple_p keeps scrolling_window from
     copying the row's pixels elsewhere, as on X.  */
  if (face && face->stipple && !image && (!cursor || stretch_cursor))
    {
      gfx_drv->draw_stipple (f, face->stipple, s->x, y,
                             s->background_width, h, face->foreground);
      s->row->stipple_p = true;
    }
  if (stretch_cursor)
    gfx_draw_stretch_cursor (s, y, h);
  s->background_filled_p = true;
}

/* Whether PAD, the glyph after G in its row, is the stretch glyph that
   redisplay appends to buffer text, with the position of G, to fill
   up the `min-width' of a `display' property.  */
static bool
gfx_min_width_padding_p (struct glyph *g, struct glyph *pad)
{
  return (pad->type == STRETCH_GLYPH
          && pad->charpos == g->charpos
          && BUFFERP (pad->object)
          && EQ (pad->object, g->object));
}

/* Return the padding of G, a glyph of ROW's AREA, if it is part of the
   cell of G's sprite, else NULL.  Padding narrower than half the glyph
   fills up a cell, which is how a terminal emulator fits a glyph from
   another font into its grid.  Wider padding is spacing, for example
   in a slot of two cells.  A box line between the two ends the
   cell.  */
static struct glyph *
gfx_sprite_padding (struct glyph_row *row, enum glyph_row_area area,
                    struct glyph *g)
{
  struct glyph *pad = g + 1;
  return (pad < row->glyphs[area] + row->used[area]
          && gfx_min_width_padding_p (g, pad)
          && 2 * pad->pixel_width < g->pixel_width
          && !g->right_box_line_p && !pad->left_box_line_p
          ? pad : NULL);
}

/* Draw the sprite of the character glyph G (see gfxsprite.c) in color
   FG and return true, or return false if the driver draws none.  G is
   a glyph of S's row, X its left edge and FACE the face it is drawn
   in.  The cell is as high as the background of G's string, the row
   without the horizontal lines of FACE's box, and as wide as G without
   a vertical box line, plus its padding (see gfx_sprite_padding).  S
   is the string of G or the string of that padding, and draws the
   columns of the cell that belong to its own glyph.  */
static bool
gfx_draw_sprite (struct glyph_string *s, struct glyph *g, int x,
                 struct face *face, unsigned long fg)
{
  struct frame *f = s->f;
  int box_h = face ? max (face->box_horizontal_line_width, 0) : 0;
  int box_v = (face && face->box != FACE_NO_BOX)
              ? max (face->box_vertical_line_width, 0) : 0;
  int left = g->left_box_line_p ? box_v : 0;
  int right = g->right_box_line_p ? box_v : 0;
  struct glyph *pad = gfx_sprite_padding (s->row, s->area, g);

  if (pad && s->first_glyph == pad)
    gfx_drv->clip_to_columns (f, x + g->pixel_width, pad->pixel_width);
  else if (pad)
    gfx_drv->clip_to_columns (f, x, g->pixel_width);

  bool drawn
    = gfx_drv->draw_sprite (f, g->u.ch, x + left, s->y + box_h,
                            g->pixel_width - left - right
                            + (pad ? pad->pixel_width : 0),
                            s->height - 2 * box_h, fg);
  if (drawn)
    mtl_dgs_drawn_count++;
  if (pad)
    gfx_drv->clip_to_glyph_string (s);
  return drawn;
}

/* Draw the characters of S in the color FG.  OVERHANG_P means to draw
   only what can reach out of the area of S.  */
static void
gfx_draw_char_glyph_string (struct glyph_string *s, unsigned long fg,
                            bool overhang_p)
{
  struct frame *f = s->f;
  struct face *face = s->face;
  /* A left box line is part of the first glyph's cell; the glyph
     itself starts to the right of it.  */
  int left_box = (face && face->box != FACE_NO_BOX
                  && s->first_glyph->left_box_line_p)
                 ? max (face->box_vertical_line_width, 0) : 0;

  /* The face's font does not have these characters.  NS draws glyph 0
     of the frame's font instead, which is s->font then.  */
  if (s->font_not_found_p && !GFX_NS_STYLE)
    {
      int x = s->x + left_box;
      for (int i = 0; i < s->nchars; i++)
        {
          int width = s->first_glyph[i].pixel_width;
          gfx_draw_outline (f, x, s->y, width, s->height, 1, fg);
          x += width;
        }
      return;
    }

  /* Use s->font, NOT face->font: char2b holds glyph IDs encoded for
     s->font.  For a mouse-face highlight over text in a non-default
     font (e.g. shr / variable-pitch links in elfeed), Emacs swaps
     s->face to the highlight face while leaving s->font (and char2b)
     as the original font; looking those glyph IDs up in face->font
     then renders garbage.  The NS and X backends draw with s->font
     for the same reason.  */
  struct font *sfont = s->font ? s->font : (face ? face->font : NULL);
  if (!sfont || !gfx_drv->font_ready_p (sfont))
    { mtl_dgs_nofont_count++; return; }

  /* Color fonts (Apple Color Emoji) can't go through the coverage
     atlas; the driver draws them as small color textures.  */
  bool color_font = gfx_drv->color_font_p (sfont);

  /* Advance using Emacs's own integer glyph grid
     (first_glyph[i].pixel_width), NOT the font's float advance.
     Re-advancing by the fractional advance drifts away from the
     layout Emacs computed: glyphs land at fractional positions
     (linear sampling blurs them) and progressively overlap/clip
     across the line.  Keeping integer pen positions also makes the
     1:1 blit pixel-crisp.  */
  int pen_x = s->x;
  /* Characters that have a sprite are drawn from their cell
     instead of from the font (see gfx_draw_sprite).  Raised or
     lowered text keeps the font's glyphs.  */
  bool sprites = gpu_builtin_box_drawing && s->first_glyph->voffset == 0;

  for (int i = 0; i < s->nchars; i++)
    {
      struct glyph *g = &s->first_glyph[i];
      bool sprite = (sprites && gfx_sprite_p (g->u.ch)
                     && (overhang_p
                         || gfx_draw_sprite (s, g, pen_x, face, fg)));
      /* char2b contains GLYPH IDs for the font backend -- NOT
         Unicode codepoints.  */
      if (!sprite)
        gfx_draw_font_glyph (s, sfont, color_font, s->char2b[i],
                             pen_x + (i == 0 ? left_box : 0), s->ybase, fg);
      pen_x += g->pixel_width;
    }
}

/* Draw what OTHER, a neighbor of S, draws into the area of S,
   highlighted like S.  */
static void
gfx_draw_overhang (struct glyph_string *s, struct glyph_string *other)
{
  enum draw_glyphs_face hl = other->hl;
  unsigned long fg = other->face ? other->face->foreground : 0, bg;

  gfx_drv->clip_to_glyph_string (s);
  gfx_drv->clip_to_columns (s->f, s->x, s->width);
  other->hl = s->hl;
  if (other->hl == DRAW_CURSOR)
    gfx_cursor_colors (other, &fg, &bg);
  if (other->first_glyph->type == CHAR_GLYPH)
    gfx_draw_char_glyph_string (other, fg, true);
  else if (other->first_glyph->type == COMPOSITE_GLYPH)
    gfx_draw_composite_glyph_string (other, fg);
  other->hl = hl;
}

/* Draw the underline, overline and strike-through of S in color FG
   unless its face specifies another.  NS draws them in the background
   color of the frame where the cursor is.  */
static void
gfx_draw_text_decoration (struct glyph_string *s, unsigned long fg)
{
  struct frame *f = s->f;
  struct face *face = s->face;
  int x = s->x, width = s->width;

  if (GFX_NS_STYLE && s->hl == DRAW_CURSOR)
    fg = gfx_drv->frame_background (f);

  /* A string that only repairs an overlap gets no underline, overline
     or strike-through, like NS.  */
  if (s->for_overlaps)
    return;

  /* Underline.  Wave FIRST: FACE_UNDERLINE_WAVE is above
     FACE_UNDERLINE_SINGLE in the enum, so the >= SINGLE branch would
     otherwise swallow it (NS checks wave first too).  */
  if (face && face->underline == FACE_UNDERLINE_WAVE)
    {
      /* The zigzag of ns_draw_underwave: 3 pixels high from the
         baseline down, repeating every 4 pixels of the frame's x axis,
         which keeps it continuous across glyph strings.  */
      unsigned long uc = face->underline_defaulted_p
                         ? fg : face->underline_color;
      gfx_drv->clip_to_columns (f, x, width);
      for (int cx = x - (x % 4 + 4) % 4; cx < x + width; cx += 4)
        gfx_drv->draw_sprite (f, GFX_SPRITE_UNDERWAVE, cx, s->ybase, 4, 3, uc);
      gfx_drv->clip_to_glyph_string (s);
    }
  else if (face && face->underline >= FACE_UNDERLINE_SINGLE)
    {
      int position, thickness;
      gfx_underline_metrics (s, &position, &thickness);
      s->underline_thickness = thickness;
      s->underline_position  = position;
      unsigned long uc = face->underline_defaulted_p
                         ? fg : face->underline_color;
      if (face->underline == FACE_UNDERLINE_DOTS
          || face->underline == FACE_UNDERLINE_DASHES)
        {
          /* Port of ns_draw_dash: [SEGMENT on, SEGMENT off] anchored at
             the absolute x (phase = x in NS), so the pattern stays
             continuous across adjacent glyph strings.  Dots use a
             segment of THICKNESS, dashes 3*THICKNESS.  */
          int seg = (face->underline == FACE_UNDERLINE_DOTS
                     ? thickness : thickness * 3);
          int cycle = seg * 2;
          int x0 = x, x1 = x + width;
          int cx = x0 - (((x0 % cycle) + cycle) % cycle);
          for (; cx < x1; cx += cycle)
            {
              int from = max (cx, x0);
              int to = min (cx + seg, x1);
              if (to > from)
                gfx_drv->fill_rect (f, from, s->ybase + position,
                                    to - from, thickness, uc);
            }
        }
      else
        {
          gfx_drv->fill_rect (f, x, s->ybase + position,
                              width, thickness, uc);
          /* Second line above the first for double underline.  */
          if (face->underline == FACE_UNDERLINE_DOUBLE_LINE)
            {
              int p2 = position - thickness - 1;
              gfx_drv->fill_rect (f, x, s->ybase + p2,
                                  width, thickness, uc);
            }
        }
    }

  /* Overline: a line at the top of the string (NS ignores overline_margin
     too).  */
  if (face && face->overline_p)
    {
      unsigned long oc = face->overline_color_defaulted_p
                         ? fg : face->overline_color;
      int h = gfx_line_thickness (s, !GFX_NS_STYLE
                                     && overline_line_scaling_flag);
      gfx_drv->fill_rect (f, x, s->y, width, h, oc);
    }

  /* Strike-through: a line centered on the first glyph's body.  Using
     s->y/s->height would mis-center it when the row is taller than this
     string (e.g. a bigger font elsewhere on the line).  */
  if (face && face->strike_through_p)
    {
      int glyph_y = s->ybase - s->first_glyph->ascent;
      int glyph_height = s->first_glyph->ascent + s->first_glyph->descent;
      int h = gfx_line_thickness (s, !GFX_NS_STYLE
                                     && strike_through_line_scaling_flag);
      int dy = (glyph_height - h) / 2;
      unsigned long sc = face->strike_through_color_defaulted_p
                         ? fg : face->strike_through_color;
      gfx_drv->fill_rect (f, x, glyph_y + dy, width, h, sc);
    }
}

static void
gfx_draw_glyph_string_impl (struct glyph_string *s)
{
  mtl_dgs_call_count++;

  struct frame *f = s->f;
  if (!gfx_ready (f) || !gfx_drv->in_cycle (f))
    { mtl_dgs_nofd_count++; return; }

  struct face *face = s->face;
  unsigned long fg = face ? face->foreground : 0x000000;

  if (s->hl == DRAW_CURSOR)
    {
      unsigned long bg;
      gfx_cursor_colors (s, &fg, &bg);
    }

  /* Text drawn only to repair an overlap with a neighboring row gets
     no background, like NS.  */
  if (s->for_overlaps && s->first_glyph
      && (s->first_glyph->type == CHAR_GLYPH
          || s->first_glyph->type == COMPOSITE_GLYPH
          || s->first_glyph->type == GLYPHLESS_GLYPH))
    s->background_filled_p = true;
  /* A neighbor may have drawn its overhang into the cell of the cursor,
     in other colors.  */
  else if (!GFX_NS_STYLE && s->hl == DRAW_CURSOR && s->first_glyph
           && s->first_glyph->type == CHAR_GLYPH)
    s->background_filled_p = false;

  gfx_draw_glyph_string_background (s);

  if (!s->first_glyph) return;

  /* A view of the window system that lies over the frame.  */
  if (s->first_glyph->type == XWIDGET_GLYPH)
    {
      x_draw_xwidget_glyph_string (s);
      if (face && face->box != FACE_NO_BOX)
        gfx_draw_glyph_string_box (s);
      return;
    }

  /* Inline images via the driver's texture pipeline.  */
  if (s->first_glyph->type == IMAGE_GLYPH)
    {
      struct image *img = s->img;
      if (img)
        {
          int tw = 0, th = 0;
          void *tex = gfx_drv->image_texture (f, img, &tw, &th);
          int x = s->x;
          int y = s->ybase - image_ascent (img, s->face, &s->slice);
          /* Start to the right of a left box line, like NS.  */
          if (face && face->box != FACE_NO_BOX
              && s->first_glyph->left_box_line_p && s->slice.x == 0)
            x += max (face->box_vertical_line_width, 0);
          if (s->slice.x == 0) x += s->img->hmargin;
          if (s->slice.y == 0) y += s->img->vmargin;
          /* The texture holds the full image; sample only this glyph
             string's slice (insert-sliced-image).  */
          if (tex && tw > 0 && th > 0)
            gfx_drv->draw_texture (f, tex,
                                   (float) x, (float) y,
                                   (float) s->slice.width,
                                   (float) s->slice.height,
                                   s->slice.x / (float) tw,
                                   s->slice.y / (float) th,
                                   (s->slice.x + s->slice.width)
                                     / (float) tw,
                                   (s->slice.y + s->slice.height)
                                     / (float) th,
                                   1.0f);
          else if (!GFX_NS_STYLE)
            /* The image could not be loaded.  */
            gfx_draw_outline (f, x, y, s->slice.width, s->slice.height, 1, fg);
          /* The rectangle for the cursor, like NS: the whole cell unless
             the image fills it.  */
          x = s->x, y = s->y;
          int width = s->background_width, height = s->height;
          if (face && face->box != FACE_NO_BOX
              && s->first_glyph->left_box_line_p && s->slice.x == 0)
            x += max (face->box_vertical_line_width, 0);
          if (s->slice.y != 0 && face)
            y += max (face->box_horizontal_line_width, 0);
          if (height <= s->slice.height && !img->hmargin && !img->vmargin
              && !img->mask && s->width == s->background_width)
            {
              y = s->ybase - image_ascent (img, s->face, &s->slice);
              width = s->slice.width;
              height = s->slice.height;
            }
          gfx_draw_text_decoration (s, fg);
          /* Relief around tab/tool bar buttons and :relief images.  */
          if (s->img->relief
              || s->hl == DRAW_IMAGE_RAISED || s->hl == DRAW_IMAGE_SUNKEN)
            gfx_draw_image_relief (s);
          /* The box cursor is an outline, like on NS, because an opaque
             image hides the background.  */
          if (s->hl == DRAW_CURSOR)
            gfx_draw_outline (f, x, y, width, height,
                              max (eabs (img->relief), 1),
                              gfx_drv->cursor_color (f));
        }
      /* The face box is drawn after the image, like NS ("draw box if not
         done already" at the end of ns_draw_glyph_string).  */
      if (face && face->box != FACE_NO_BOX)
        gfx_draw_glyph_string_box (s);
      return;
    }

  /* The face box goes under the text and the decorations, like NS: with
     a negative line width the box lines share pixels with them.  A
     glyphless string gets its box on top, below.  */
  if (s->first_glyph->type != GLYPHLESS_GLYPH)
    gfx_draw_glyph_string_box (s);

  /* Stretch glyphs have no text, but still get the decorations below
     (e.g. an underlined :extend face filling to the line end).  One
     that pads a character to the cell of its sprite shows its columns
     of that sprite.  */
  if (s->first_glyph->type == STRETCH_GLYPH)
    {
      struct glyph *g = (s->first_glyph > s->row->glyphs[s->area]
                         ? s->first_glyph - 1 : NULL);
      if (g && gpu_builtin_box_drawing
          && g->type == CHAR_GLYPH && g->voffset == 0
          && gfx_sprite_p (g->u.ch)
          && gfx_sprite_padding (s->row, s->area, g))
        {
          struct face *gface = (s->hl == DRAW_MOUSE_FACE ? face
                                : FACE_FROM_ID_OR_NULL (f, g->face_id));
          gfx_draw_sprite (s, g, s->x - g->pixel_width, gface,
                           gface ? gface->foreground : fg);
        }
    }
  else if (s->first_glyph->type == COMPOSITE_GLYPH)
    {
      /* Combining accents, ligatures, shaped scripts.  */
      gfx_draw_composite_glyph_string (s, fg);
    }
  else if (s->first_glyph->type == GLYPHLESS_GLYPH)
    {
      /* Like NS, these get the face box but no underline, overline or
         strike-through.  */
      gfx_draw_glyphless_glyph_string (s, fg);
      if (face && face->box != FACE_NO_BOX)
        gfx_draw_glyph_string_box (s);
      return;
    }
  else
    gfx_draw_char_glyph_string (s, fg, false);

  gfx_draw_text_decoration (s, fg);
}

/* Draw S clipped to its clip rectangle.  If S draws into the
   background of its successors, fill their backgrounds first, so that
   they do not paint over its ink when their turn comes, like
   ns_draw_glyph_string.  */
static void
gfx_draw_glyph_string_clipped (struct glyph_string *s)
{
  /* The driver clips to one rectangle.  A string that repairs the
     overlaps with both the row above and the row below is therefore
     drawn once for each, which leaves its own row alone, like the two
     clip rectangles NS draws it with.  */
  if ((s->for_overlaps & OVERLAPS_BOTH) == OVERLAPS_BOTH)
    {
      unsigned overlaps = s->for_overlaps;
      s->for_overlaps = overlaps & ~OVERLAPS_SUCC;
      gfx_draw_glyph_string_clipped (s);
      s->for_overlaps = overlaps & ~OVERLAPS_PRED;
      gfx_draw_glyph_string_clipped (s);
      s->for_overlaps = overlaps;
      return;
    }

  if (s->next && s->right_overhang && !s->for_overlaps
      && gfx_drv->in_cycle (s->f))
    {
      int width = 0;
      for (struct glyph_string *next = s->next;
           next && width < s->right_overhang;
           width += next->width, next = next->next)
        if (next->first_glyph->type != IMAGE_GLYPH)
          {
            gfx_drv->clip_to_glyph_string (next);
            gfx_draw_glyph_string_background (next);
          }
    }

  gfx_drv->clip_to_glyph_string (s);
  gfx_draw_glyph_string_impl (s);

  if (!s->for_overlaps && gfx_drv->in_cycle (s->f))
    {
      for (struct glyph_string *prev = s->prev; prev; prev = prev->prev)
        if (prev->hl != s->hl
            && prev->x + prev->width + prev->right_overhang > s->x)
          gfx_draw_overhang (s, prev);
      for (struct glyph_string *next = s->next; next; next = next->next)
        if (next->hl != s->hl
            && next->x - next->left_overhang < s->x + s->width)
          {
            gfx_draw_overhang (s, next);
            next->clip_head = s->next;
          }
    }
  gfx_drv->clear_clip (s->f);
}

/* The redisplay engine also draws OUTSIDE the update_begin/end cycle:
   mouse-face highlight (note_mouse_highlight -> show_mouse_face) and
   other immediate draws call draw_glyph_string directly, with no render
   cycle open.  The NS backend draws immediately via lockFocus; we open a
   self-contained cycle, draw, COMMIT to the render target, but DEFER the
   on-screen present: a mouse move runs clear_mouse_face and
   show_mouse_face, which are several draws, and a present for each would
   flash the states in between.  gfx_flush_display shows the whole
   sequence in one composite.  After a mouse movement nothing calls that,
   so ask for a present as well.  */
void
gfx_draw_glyph_string (struct glyph_string *s)
{
  if (!gfx_ready (s->f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->draw_glyph_string)
        gfx_fallback.rif->draw_glyph_string (s);
      return;
    }

  if (!MINI_WINDOW_P (s->w))
    gfx_state (s->f)->blank = false;
  if (gfx_drv->in_cycle (s->f))
    {
      gfx_state (s->f)->cycle_saw_draw = true;
      gfx_draw_glyph_string_clipped (s);
    }
  else
    {
      GFX_SEQ ("immediate glyph draw x=%d y=%d w=%d", s->x, s->y, s->width);
      gfx_begin_frame (s->f);
      gfx_draw_glyph_string_clipped (s);
      gfx_drv->end_frame (s->f, false);
      gfx_drv->present_later (s->f);
    }
}

/* Redisplay is about to change the text of UPDATED_ROW in W.  Don't let
   what the cell of the cursor showed before fade out over it.  */
static void
gfx_note_row_change (struct window *w, struct glyph_row *updated_row)
{
  gfx_end_cursor_fade_in (WINDOW_XFRAME (w), WINDOW_LEFT_EDGE_X (w),
                          WINDOW_TO_FRAME_PIXEL_Y (w, w->output_cursor.y),
                          WINDOW_PIXEL_WIDTH (w), updated_row->height);
}

void
gfx_clear_end_of_line (struct window *w, struct glyph_row *updated_row,
                       enum glyph_row_area updated_area, int to_x)
{
  gfx_note_row_change (w, updated_row);
  gui_clear_end_of_line (w, updated_row, updated_area, to_x);
}

/* Write LEN glyphs of UPDATED_ROW's UPDATED_AREA from START, like
   gui_write_glyphs.  A glyph and its `min-width' padding are written
   together: each of the two shows a part of the glyph's sprite, which
   depends on both (see gfx_sprite_padding).  */
void
gfx_write_glyphs (struct window *w, struct glyph_row *updated_row,
                  struct glyph *start, enum glyph_row_area updated_area,
                  int len)
{
  struct glyph *first = updated_row->glyphs[updated_area];
  struct glyph *end = first + updated_row->used[updated_area];
  bool pairs = (gpu_builtin_box_drawing && len > 0
                && gfx_ready (XFRAME (w->frame)));
  bool before = (pairs && start > first
                 && gfx_min_width_padding_p (start - 1, start));
  bool after = (pairs && start + len < end
                && gfx_min_width_padding_p (start + len - 1, start + len));
  int hpos = w->output_cursor.hpos + len;
  int x = w->output_cursor.x;

  gfx_note_row_change (w, updated_row);
  if (before)
    w->output_cursor.x -= start[-1].pixel_width;
  gui_write_glyphs (w, updated_row, start - before, updated_area,
                    len + before + after);
  w->output_cursor.hpos = hpos;
  if (after)
    {
      /* gui_write_glyphs left the cursor behind the padding, whose
         string can extend to the end of the line.  */
      for (int i = 0; i < len; i++)
        x += start[i].pixel_width;
      w->output_cursor.x = x;
    }
}

/* -----------------------------------------------------------------------
   Frame clearing.
   ----------------------------------------------------------------------- */

void
gfx_clear_frame (struct frame *f)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.clear_frame)
        gfx_fallback.clear_frame (f);
      return;
    }

  /* clear_garbaged_frames calls this BEFORE update_begin (no cycle), e.g.
     when the minibuffer resizes back after a two-line message.  The
     redraw that follows assumes the frame is really clear and only paints
     rows with content, so without this fill stale pixels would stay
     behind.
     Run it as a committed immediate cycle with a deferred present, like
     gfx_draw_glyph_string.  */
  bool immediate = !gfx_drv->in_cycle (f);
  GFX_SEQ ("clear_frame (immediate=%d)", immediate);
  gfx_state (f)->cycle_saw_clear = true;
  gfx_state (f)->blank = true;
  if (immediate) gfx_begin_frame (f);

  gfx_drv->fill_rect (f, 0, 0, FRAME_PIXEL_WIDTH (f), FRAME_PIXEL_HEIGHT (f),
                      gfx_background_color (f));

  if (immediate)
    gfx_drv->end_frame (f, false);
}

void
gfx_clear_frame_area (struct frame *f, int x, int y, int width, int height)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->clear_frame_area)
        gfx_fallback.rif->clear_frame_area (f, x, y, width, height);
      return;
    }
  gfx_drv->fill_rect (f, x, y, width, height, gfx_background_color (f));
}

/* Draw the internal border of F.  A render cycle must be open.  */
static void
gfx_draw_internal_border (struct frame *f)
{
  int border = FRAME_INTERNAL_BORDER_WIDTH (f);
  if (border <= 0 || !FRAME_LIVE_P (f)) return;

  /* Port of ns_clear_under_internal_border: the border is painted with
     the internal-border face background (child-frame-border for child
     frames), honoring face remapping, and skips the top margin rows
     (menu/tool/tab bars).  */
  int width = FRAME_PIXEL_WIDTH (f);
  int height = FRAME_PIXEL_HEIGHT (f);
  int margin = FRAME_TOP_MARGIN_HEIGHT (f);
  int bottom_margin = FRAME_BOTTOM_MARGIN_HEIGHT (f);
  int face_id =
    (FRAME_PARENT_FRAME (f)
     ? (!NILP (Vface_remapping_alist)
        ? lookup_basic_face (NULL, f, CHILD_FRAME_BORDER_FACE_ID)
        : CHILD_FRAME_BORDER_FACE_ID)
     : (!NILP (Vface_remapping_alist)
        ? lookup_basic_face (NULL, f, INTERNAL_BORDER_FACE_ID)
        : INTERNAL_BORDER_FACE_ID));
  struct face *face = FACE_FROM_ID_OR_NULL (f, face_id);
  if (!face)
    face = FACE_FROM_ID_OR_NULL (f, DEFAULT_FACE_ID);
  unsigned long bg = face ? face->background
                          : gfx_drv->frame_background (f);
  bg = gfx_bg (f, bg, GFX_BG_FRINGE);

  gfx_drv->fill_rect (f, 0, margin, width, border, bg);
  gfx_drv->fill_rect (f, 0, 0, border, height, bg);
  gfx_drv->fill_rect (f, width - border, 0, border, height, bg);
  gfx_drv->fill_rect (f, 0, height - bottom_margin - border,
                      width, border, bg);
}

void
gfx_clear_under_internal_border (struct frame *f)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->clear_under_internal_border)
        gfx_fallback.rif->clear_under_internal_border (f);
      return;
    }

  if (gfx_drv->in_cycle (f))
    gfx_draw_internal_border (f);
  else
    gfx_state (f)->border_pending = true;
}

/* -----------------------------------------------------------------------
   Render cycle hooks.
   ----------------------------------------------------------------------- */

void
gfx_flush_display (struct frame *f)
{
  /* Present the current cycle if one is in progress.  Do NOT start a new
     one here: nothing would end it.  */
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->flush_display)
        gfx_fallback.rif->flush_display (f);
      return;
    }
  GFX_SEQ ("flush_display (in_cycle=%d pending=%d)",
           (int) gfx_drv->in_cycle (f), (int) gfx_drv->pending_present (f));
  if (gfx_drv->in_cycle (f))
    gfx_drv->end_frame (f, true);
  else if (gfx_drv->pending_present (f))
    /* Present the deferred immediate draws (mouse-face highlight, etc.)
       that were committed to the render target without presenting.  */
    gfx_drv->present (f);
}

void
gfx_update_begin (struct frame *f)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.update_begin)
        gfx_fallback.update_begin (f);
      return;
    }
  struct gfx_frame_state *st = gfx_state (f);

  /* Guard: if a cycle is already open (e.g. from a re-entrant redisplay),
     end it cleanly before starting a new one.  */
  if (gfx_drv->in_cycle (f))
    gfx_drv->end_frame (f, true);
  GFX_SEQ ("update_begin");
  st->cycle_saw_clear = false;
  st->cycle_saw_draw  = false;
  gfx_begin_frame (f);

  /* Expose substitute: when the minibuffer (echo area) changes height,
     the bottom of the layout shifts but the engine does not repaint every
     uncovered pixel -- it relies on an expose pass that NS gets via
     drawRect: and the gfx backend does not have.  (Seen as a stale
     wrap-arrow shard in the echo fringe after a multi-line message shrank
     back.)  Clear the affected bottom strip at the start of this same
     update; the update then redraws the real rows on top, all within one
     present, so nothing flashes.  A frame that uses the minibuffer
     window of another frame has no such strip.  */
  if (FRAME_HAS_MINIBUF_P (f))
    {
      struct window *mini = XWINDOW (FRAME_MINIBUF_WINDOW (f));
      int mh = WINDOW_PIXEL_HEIGHT (mini);
      if (st->last_mini_height > 0 && mh != st->last_mini_height)
        {
          int maxh = mh > st->last_mini_height ? mh : st->last_mini_height;
          int y0 = FRAME_PIXEL_HEIGHT (f) - maxh - FRAME_LINE_HEIGHT (f);
          if (y0 < 0) y0 = 0;
          gfx_drv->fill_rect (f, 0, y0, FRAME_PIXEL_WIDTH (f),
                              FRAME_PIXEL_HEIGHT (f) - y0,
                              gfx_background_color (f));
        }
      st->last_mini_height = mh;
    }

  if (st->border_pending)
    {
      st->border_pending = false;
      gfx_draw_internal_border (f);
    }
}

/* Return whether F was cleared and not redrawn yet.  */
static bool
gfx_clear_only_p (struct frame *f)
{
  struct gfx_frame_state *st = gfx_state (f);
  return st->cycle_saw_clear && !st->cycle_saw_draw;
}

/* Return whether F was cleared and its windows have not been redrawn
   yet.  */
bool
gfx_blank_p (struct frame *f)
{
  return gfx_state (f)->blank;
}

/* Present drawing on F that was kept back, unless redisplay has yet to
   redraw the whole frame.  */
void
gfx_present_held (struct frame *f)
{
  if (gfx_drv->pending_present (f)
      && !FRAME_GARBAGED_P (f) && !gfx_clear_only_p (f))
    gfx_drv->present (f);
}

void
gfx_update_end (struct frame *f)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.update_end)
        gfx_fallback.update_end (f);
      return;
    }

  MOUSE_HL_INFO (f)->mouse_face_defer = false;

  /* Echo area updates also run outside of redisplay, where the selected
     window can be a temporary one.  */
  if (redisplaying_p)
    gfx_update_window_marks (f, false);

  /* A cycle that only cleared the garbaged frame (no content drawn)
     commits to the render target but defers the present: presenting it
     would flash a blank frame for the tens of ms the follow-up cycle
     needs to realize faces/fonts and repaint (seen on the first switch
     to a new tab).  The deferred present is picked up by the next cycle
     or by flush_display.  The cycle of redraw_frame counts as one that
     cleared the frame, although redraw_frame does not clear a child
     frame.  */
  if (FRAME_GARBAGED_P (f))
    gfx_state (f)->cycle_saw_clear = true;
  bool clear_only = gfx_clear_only_p (f);
  GFX_SEQ ("update_end%s", clear_only ? " (clear-only, present deferred)" : "");

  /* gfx_frame_up_to_date redraws a mouse highlight that the update
     overwrote; show both in one present.  Not every update is followed
     by a call of that hook.  */
  bool wait = !clear_only && f == MOUSE_HL_INFO (f)->mouse_face_mouse_frame;
  gfx_drv->end_frame (f, !clear_only && !wait);
  if (wait)
    gfx_drv->present_later (f);
}

void
gfx_frame_up_to_date (struct frame *f)
{
  /* Called when the frame display is fully up to date.  If a cycle was
     begun but not ended (unusual), end it now.  */
  if (!gfx_ready (f))
    {
      if (gfx_fallback.frame_up_to_date)
        gfx_fallback.frame_up_to_date (f);
      return;
    }
  if (gfx_drv->in_cycle (f))
    gfx_drv->end_frame (f, true);

  FRAME_MOUSE_UPDATE (f);
  gfx_present_held (f);
}

/* -----------------------------------------------------------------------
   Scrolling.
   ----------------------------------------------------------------------- */

void
gfx_scroll_run (struct window *w, struct run *run)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->scroll_run_hook)
        gfx_fallback.rif->scroll_run_hook (w, run);
      return;
    }

  /* Move the already-rendered block of pixels inside the render target,
     the same geometry the NS backend uses (ns_scroll_run): the text area
     box of W including fringes, clamped so we never copy over the mode
     line or what is above the text area.  */
  int x, y, width, height, from_y, to_y, bottom_y;
  window_box (w, ANY_AREA, &x, &y, &width, &height);
  from_y = WINDOW_TO_FRAME_PIXEL_Y (w, run->current_y);
  to_y   = WINDOW_TO_FRAME_PIXEL_Y (w, run->desired_y);
  bottom_y = y + height;

  if (to_y < from_y)
    height = (from_y + run->height > bottom_y) ? bottom_y - from_y : run->height;
  else
    height = (to_y + run->height > bottom_y) ? bottom_y - to_y : run->height;
  if (to_y < y)
    {
      height -= y - to_y;
      from_y += y - to_y;
      to_y = y;
    }

  if (height <= 0) return;

  /* The cursor is part of the rendered pixels; erase it so the copy does
     not carry it along.  It is drawn again when the window update ends.  */
  gui_clear_cursor (w);
  gfx_end_cursor_fade_in (f, x, min (from_y, to_y), width,
                          height + eabs (to_y - from_y));

  gfx_drv->copy_region (f, x, from_y, width, height, x, to_y);
}

void
gfx_shift_glyphs_for_insert (struct frame *f, int x, int y,
                             int w, int h, int by)
{
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->shift_glyphs_for_insert)
        gfx_fallback.rif->shift_glyphs_for_insert (f, x, y, w, h, by);
      return;
    }
  if (by == 0) return;
  gfx_drv->copy_region (f, x, y, w, h, x + by, y);
}

void
gfx_after_update_window_line (struct window *w, struct glyph_row *desired_row)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->after_update_window_line_hook)
        gfx_fallback.rif->after_update_window_line_hook (w, desired_row);
      return;
    }

  /* Arm fringe drawing for this row.  This flag is what makes
     draw_window_fringes call draw_fringe_bitmap later; without it the
     fringe bitmaps (buffer-boundary angles, empty-line marks, truncation
     and continuation arrows) are never drawn.  Both x_after_update_window_line
     and ns_after_update_window_line do exactly this.  */
  if (!desired_row->mode_line_p && !w->pseudo_window_p)
    desired_row->redraw_fringe_bitmaps_p = 1;

  /* When a window has disappeared, repaint the internal-border strips at
     this row so no rest of a full-width row stays visible there.  Mirrors
     the same block in the X and NS backends, drawn through the driver.  */
  int width, height;
  if (windows_or_buffers_changed
      && desired_row->full_width_p
      && (width = FRAME_INTERNAL_BORDER_WIDTH (f), width != 0)
      && (height = desired_row->visible_height, height > 0))
    {
      int y = WINDOW_TO_FRAME_PIXEL_Y (w, max (0, desired_row->y));
      int face_id =
        (FRAME_PARENT_FRAME (f)
         ? (!NILP (Vface_remapping_alist)
            ? lookup_basic_face (NULL, f, CHILD_FRAME_BORDER_FACE_ID)
            : CHILD_FRAME_BORDER_FACE_ID)
         : (!NILP (Vface_remapping_alist)
            ? lookup_basic_face (NULL, f, INTERNAL_BORDER_FACE_ID)
            : INTERNAL_BORDER_FACE_ID));
      struct face *face = FACE_FROM_ID_OR_NULL (f, face_id);
      unsigned long bg = face ? face->background
                              : gfx_drv->frame_background (f);
      bg = gfx_bg (f, bg, GFX_BG_FRINGE);
      gfx_drv->fill_rect (f, 0, y, width, height, bg);
      gfx_drv->fill_rect (f, FRAME_PIXEL_WIDTH (f) - width, y,
                          width, height, bg);
    }
}

/* -----------------------------------------------------------------------
   Cursor.
   ----------------------------------------------------------------------- */

/* Hide the animated cursor if it is the one of W.  A frame has one, that
   of its selected window.  */
static void
gfx_hide_animated_cursor (struct window *w)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (w == XWINDOW (f->selected_window))
    gfx_note_cursor (f, 0, 0, 0, 0, 0);
}

void
gfx_draw_window_cursor (struct window *w,
                        struct glyph_row *row, int x, int y,
                        enum text_cursor_kinds cursor_type,
                        int cursor_width, bool on_p, bool active_p)
{
  (void) x; (void) y; (void) active_p;

  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->draw_window_cursor)
        gfx_fallback.rif->draw_window_cursor (w, row, x, y, cursor_type,
                                              cursor_width, on_p, active_p);
      return;
    }
  if (!on_p)
    {
      /* The cursor is about to be erased, e.g. because the text around it
         scrolls.  */
      gfx_hide_animated_cursor (w);
      return;
    }

  w->phys_cursor_type = cursor_type;
  w->phys_cursor_on_p = on_p;

  if (cursor_type == NO_CURSOR)
    {
      w->phys_cursor_width = 0;
      gfx_hide_animated_cursor (w);
      return;
    }

  /* Resolve the glyph and geometry exactly like the NS backend so the
     cursor box lines up with the character cell.  See
     ns_draw_window_cursor.  */
  struct glyph *phys_cursor_glyph = get_phys_cursor_glyph (w);
  if (phys_cursor_glyph == NULL)
    {
      gfx_hide_animated_cursor (w);
      if (row->exact_window_width_line_p
          && (row->reversed_p
              ? w->phys_cursor.hpos < 0
              : w->phys_cursor.hpos >= row->used[TEXT_AREA]))
        {
          row->cursor_in_fringe_p = 1;
          draw_fringe_bitmap (w, row, row->reversed_p);
        }
      return;
    }

  int fx, fy, h, cursor_height;
  get_phys_cursor_geometry (w, row, phys_cursor_glyph, &fx, &fy, &h);

  if (cursor_type == BAR_CURSOR)
    {
      struct glyph *cursor_glyph;
      if (cursor_width < 1)
        cursor_width = max (FRAME_CURSOR_WIDTH (f), 1);
      if (cursor_width < w->phys_cursor_width)
        w->phys_cursor_width = cursor_width;
      /* For R2L glyphs draw the bar on the right edge.  */
      cursor_glyph = get_phys_cursor_glyph (w);
      if ((cursor_glyph->resolved_level & 1) != 0)
        fx = (WINDOW_TEXT_TO_FRAME_PIXEL_X (w, w->phys_cursor.x)
              + cursor_glyph->pixel_width - w->phys_cursor_width);
    }
  else if (cursor_type == HBAR_CURSOR)
    {
      cursor_height = (cursor_width < 1) ? lrint (0.25 * h) : cursor_width;
      if (cursor_height > row->height)
        cursor_height = row->height;
      if (h > cursor_height)
        fy += h - cursor_height;
      h = cursor_height;
    }

  /* Prevent the cursor from being drawn outside the text area and the
     visible part of ROW.  */
  int area_x, area_y, area_width;
  window_box (w, TEXT_AREA, &area_x, &area_y, &area_width, NULL);
  /* Like gfx_draw_stretch_cursor.  */
  if (phys_cursor_glyph->type == STRETCH_GLYPH && row->reversed_p
      && cursor_type != BAR_CURSOR)
    fx = max (fx, (min (WINDOW_TEXT_TO_FRAME_PIXEL_X (w, w->phys_cursor.x)
                        + phys_cursor_glyph->pixel_width, area_x + area_width)
                   - w->phys_cursor_width));
  int row_y = max (WINDOW_TO_FRAME_PIXEL_Y (w, max (0, row->y)), area_y);
  int x1 = min (fx + w->phys_cursor_width, area_x + area_width);
  int y1 = min (fy + h, row_y + row->visible_height);
  fx = max (fx, area_x);
  fy = max (fy, row_y);
  int cwidth = max (0, x1 - fx);
  h = max (0, y1 - fy);

  unsigned long cc = gfx_drv->cursor_color (f);
  if (!GFX_NS_STYLE && (cursor_type == BAR_CURSOR || cursor_type == HBAR_CURSOR))
    {
      /* A bar in the color of the background would be invisible.  */
      struct face *face = FACE_FROM_ID_OR_NULL (f, phys_cursor_glyph->face_id);
      if (face && ((face->background ^ cc) & 0xFFFFFF) == 0)
        cc = face->foreground;
    }

  /* Focus changes and mouse highlights draw the cursor outside the
     update cycle.  */
  bool immediate = !gfx_drv->in_cycle (f);
  if (immediate) gfx_begin_frame (f);

  /* The cursor effects follow one cursor per frame, that of the selected
     window.  When an animated overlay draws it, skip the static one here
     to avoid a double cursor.  */
  bool animated = (w == XWINDOW (f->selected_window)
                   && gfx_note_cursor (f, fx, fy, cwidth, h, cc));

  if (!animated)
    switch (cursor_type)
      {
      case DEFAULT_CURSOR:
      case NO_CURSOR:
        break;
      case FILLED_BOX_CURSOR:
        /* Draw the glyph again as the cursor, see gfx_cursor_colors,
           gfx_draw_stretch_cursor and gfx_draw_outline.  */
        draw_phys_cursor_glyph (w, row, DRAW_CURSOR);
        break;
      case HOLLOW_BOX_CURSOR:
        gfx_draw_outline (f, fx, fy, cwidth, h, 1, cc);
        break;
      case HBAR_CURSOR:
      case BAR_CURSOR:
        gfx_drv->fill_rect (f, fx, fy, cwidth, h, cc);
        break;
      }

  if (immediate)
    {
      gfx_drv->end_frame (f, false);
      gfx_drv->present_later (f);
    }
}

/* -----------------------------------------------------------------------
   Window borders, dividers, fringes.
   ----------------------------------------------------------------------- */

void
gfx_draw_vertical_window_border (struct window *w, int x, int y0, int y1)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->draw_vertical_window_border)
        gfx_fallback.rif->draw_vertical_window_border (w, x, y0, y1);
      return;
    }
  bool immediate = !gfx_drv->in_cycle (f);
  if (immediate) gfx_begin_frame (f);
  struct face *face = FACE_FROM_ID_OR_NULL (f, VERTICAL_BORDER_FACE_ID);
  unsigned long color = face ? face->foreground
                             : gfx_drv->frame_foreground (f);
  gfx_drv->fill_rect (f, x, y0, 1, y1 - y0 + 1, gfx_border_color (f, color));
  if (immediate)
    gfx_drv->end_frame (f, false);
}

void
gfx_draw_window_divider (struct window *w, int x0, int x1, int y0, int y1)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->draw_window_divider)
        gfx_fallback.rif->draw_window_divider (w, x0, x1, y0, y1);
      return;
    }

  /* Bottom dividers are drawn outside the update cycle (the vertical
     ones come in-cycle); open a self-contained one or the fill is
     silently dropped.  */
  bool immediate = !gfx_drv->in_cycle (f);
  if (immediate) gfx_begin_frame (f);

  struct face *face = FACE_FROM_ID_OR_NULL (f, WINDOW_DIVIDER_FACE_ID);
  struct face *face_first
    = FACE_FROM_ID_OR_NULL (f, WINDOW_DIVIDER_FIRST_PIXEL_FACE_ID);
  struct face *face_last
    = FACE_FROM_ID_OR_NULL (f, WINDOW_DIVIDER_LAST_PIXEL_FACE_ID);
  unsigned long fg = gfx_drv->frame_foreground (f);
  unsigned long color = gfx_border_color (f, face ? face->foreground : fg);
  unsigned long color_first
    = gfx_border_color (f, face_first ? face_first->foreground : fg);
  unsigned long color_last
    = gfx_border_color (f, face_last ? face_last->foreground : fg);

  if ((y1 - y0 > x1 - x0) && (x1 - x0 >= 3))
    {
      /* Vertical divider >= 3px wide: distinct first/last columns.  */
      gfx_drv->fill_rect (f, x0, y0, 1, y1 - y0, color_first);
      gfx_drv->fill_rect (f, x0 + 1, y0, x1 - x0 - 2, y1 - y0, color);
      gfx_drv->fill_rect (f, x1 - 1, y0, 1, y1 - y0, color_last);
    }
  else if ((x1 - x0 > y1 - y0) && (y1 - y0 >= 3))
    {
      /* Horizontal divider >= 3px high: distinct first/last rows.  */
      gfx_drv->fill_rect (f, x0, y0, x1 - x0, 1, color_first);
      gfx_drv->fill_rect (f, x0, y0 + 1, x1 - x0, y1 - y0 - 2, color);
      gfx_drv->fill_rect (f, x0, y1 - 1, x1 - x0, 1, color_last);
    }
  else
    gfx_drv->fill_rect (f, x0, y0, x1 - x0, y1 - y0, color);

  if (immediate)
    gfx_drv->end_frame (f, false);
}

void
gfx_draw_fringe_bitmap (struct window *w, struct glyph_row *row,
                        struct draw_fringe_bitmap_params *p)
{
  struct frame *f = WINDOW_XFRAME (w);
  if (!gfx_ready (f))
    {
      if (gfx_fallback.rif && gfx_fallback.rif->draw_fringe_bitmap)
        gfx_fallback.rif->draw_fringe_bitmap (w, row, p);
      return;
    }

  /* Like gfx_draw_glyph_string: fringe updates can arrive outside the
     update_begin/end cycle (e.g. clearing the continuation arrow when
     the echo area shrinks back to one line).  Wrap the draw in its own
     committed cycle with a deferred present.  */
  bool immediate = !gfx_drv->in_cycle (f);
  if (immediate) gfx_begin_frame (f);

  struct face *face = p->face;
  unsigned long bg = face ? face->background
                          : gfx_drv->frame_background (f);

  /* Clip every fringe draw to the row's visible band, like the GC clip
     x_draw_fringe_bitmap sets via x_clip_to_row (and the NS focus rect).
     The empty-line indicator is defined 72px tall with a 3px period, so
     a single call asks to draw the full 72px; without this clip the
     bitmap spills past the row bottom -- harmless mid-buffer (the next
     row repaints over it) but at the last row it bleeds over the mode
     line and overwrites the bottom buffer-boundary marker.  */
  int cy0 = p->by;
  int cy1 = p->by + p->ny;

  /* Clear the fringe background (and the wider bx area) unless this is
     an overlay bitmap.  Mirrors ns_draw_fringe_bitmap.  */
  if (!p->overlay_p)
    {
      bg = gfx_bg (f, bg, GFX_BG_FRINGE);
      if (p->bx >= 0)
        gfx_drv->fill_rect (f, p->bx, p->by, p->nx, p->ny, bg);
      int fy0 = max (p->y, cy0), fy1 = min (p->y + p->h, cy1);
      if (fy1 > fy0)
        gfx_drv->fill_rect (f, p->x, fy0, p->wd, fy1 - fy0, bg);
    }

  if (p->bits && p->wd > 0 && p->h > 0)
    {
      unsigned long color;
      if (!p->cursor_p)
        color = face ? face->foreground : gfx_drv->frame_foreground (f);
      else if (p->overlay_p)
        color = bg;
      else
        color = gfx_drv->cursor_color (f);

      /* The params carry the CLIPPED display width; the bits stay
         left-aligned within the bitmap's own width.  Fetch it so a
         fringe narrower than the bitmap shows its left-aligned part
         (the native backends draw the full bitmap and clip).  */
      int fbw = fringe_bitmap_width (p->which);
      int bw = fbw >= p->wd ? fbw : p->wd;

      /* Clip the bitmap rows to the visible band, shifting the source
         offset (dh) and height together so the periodic phase stays
         aligned.  */
      int top = max (p->y, cy0), bot = min (p->y + p->h, cy1);
      int dh = p->dh + (top - p->y);
      int h  = bot - top;
      if (h > 0)
        gfx_drv->draw_bitmap (f, p->bits, dh, bw, p->wd, h, p->x, top,
                              color);
    }

  if (immediate)
    gfx_drv->end_frame (f, false);
}

void
gfx_define_fringe_bitmap (int which, unsigned short *bits, int h, int wd)
{
  /* Bitmap definitions are GLOBAL: keep the platform backend's registry
     alive for the frames that still render through it.  */
  if (gfx_fallback.rif && gfx_fallback.rif->define_fringe_bitmap)
    gfx_fallback.rif->define_fringe_bitmap (which, bits, h, wd);
}

void
gfx_destroy_fringe_bitmap (int which)
{
  if (gfx_fallback.rif && gfx_fallback.rif->destroy_fringe_bitmap)
    gfx_fallback.rif->destroy_fringe_bitmap (which);
}

/* The overhangs depend on the font metrics only, so the native
   function serves both renderers.  */
void
gfx_compute_glyph_string_overhangs (struct glyph_string *s)
{
  if (gfx_fallback.rif && gfx_fallback.rif->compute_glyph_string_overhangs)
    gfx_fallback.rif->compute_glyph_string_overhangs (s);
}

void
gfx_warm_glyph_cache (struct frame *f)
{
  if (!gfx_ready (f) || !gfx_drv->warm_glyph_cache) return;
  gfx_drv->warm_glyph_cache (f);
}

#endif /* HAVE_MTL || HAVE_GFX_GL */
