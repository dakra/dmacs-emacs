/* gfxdrv.h --- GPU drawing-driver abstraction for GNU Emacs.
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


   The redisplay-facing drawing POLICY (gfxterm.c) is platform
   neutral and calls into a small driver vtable for every pixel that hits
   the GPU.  The drivers are Metal (mtlterm.m, macOS) and OpenGL
   (glterm.c, X11 and Wayland with GTK 3).  A driver implements
   `struct gfx_driver' and sets `gfx_drv'.

   CONTRACT (read before changing a driver):

   - Coordinates: logical pixels, top-left origin, the same space the
     redisplay engine uses (struct glyph_string `x'/`y'/`ybase', window
     boxes, frame pixel sizes).  HiDPI scaling is the driver's business.

   - Colors: unsigned long 0x00RRGGBB, exactly what `struct face' carries
     in `foreground'/`background'.

   - Render cycle: drawing between begin_frame and end_frame accumulates
     into a persistent frame-sized render target ("static texture") whose
     content SURVIVES across cycles -- the engine repaints only dirty
     regions, so the driver must load, not clear, the previous content
     (clear only a brand-new or resized target).  end_frame (present_p =
     true) commits and presents; with present_p false it commits but only
     marks a present as pending (deferred presents are how the policy
     avoids flashing intermediate states: immediate draws outside the
     cycle, and clear-only cycles on garbaged frames).  present () shows
     the current target content on screen and clears the pending flag, or
     does nothing during a cycle, whose end presents anyway;
     present_later () has gfx_present_held called when Emacs next reads
     events outside redisplay, unless a present comes first.

   - The policy may call any drawing op only while in_cycle () is true;
     it opens a self-contained cycle for the engine's outside-the-cycle
     draws itself (see gfx_draw_glyph_string).

   - Glyphs: get_glyph rasterizes (and caches) GLYPH-ID -- a font-backend
     glyph index, NOT a character -- of FONT into the driver's atlas and
     returns its metrics; draw_glyph paints it with the top-left of the
     glyph box at (x, ybase - bearing_y).  Both get the color of the
     text, because the raster can depend on it (font smoothing).  Fonts
     arrive as the engine's `struct font *'; the driver extracts its
     native handle (a CTFont with Metal, a cairo font with OpenGL).

   - Textures (images, video frames): opaque `void *' handles owned by
     the driver, drawn as quads with a UV subrect (slices) and alpha.

   The Lisp-visible extras (inline video, frame capture) are platform
   capabilities, not part of this vtable; see mtlterm.h.  */

#ifndef EMACS_GFXDRV_H
#define EMACS_GFXDRV_H

#include <stdbool.h>

struct frame;
struct gfx_comp;
struct window;
struct font;
struct image;
struct glyph_string;
struct glyph_row;
struct draw_fringe_bitmap_params;
struct run;

/* One rasterized glyph in the driver's atlas.  bearing_y is the distance
   from the glyph box top to the baseline.  */
struct gfx_glyph
{
  unsigned long long cache_key;
  int  atlas_x, atlas_y;
  int  width, height;
  int  bearing_x, bearing_y;
  bool valid;
};

/* Background fills subject to the frame's `alpha-background'.  */
enum gfx_bg_kind
{
  GFX_BG_DEFAULT,               /* frame background, default-face text */
  GFX_BG_GLYPHS,                /* backgrounds of other faces */
  GFX_BG_FRINGE,                /* fringes and internal borders */
};

/* A fill color may carry an opacity in its top byte: 0 or 0xFF is
   opaque (plain 0xRRGGBB pixels and NS 0xFFRRGGBB pixels), anything
   in between is that many 255ths.  */
#define GFX_COLOR_OPACITY(c)                                    \
  ((((c) >> 24) & 0xFF) == 0 || (((c) >> 24) & 0xFF) == 0xFF     \
   ? 1.0f : (((c) >> 24) & 0xFF) / 255.0f)

struct gfx_driver
{
  const char *name;

  /* Non-zero once the driver has per-frame data for F (i.e. the GPU
     backend was enabled on it); every other op may assume it.  */
  bool (*frame_ready) (struct frame *f);

  /* --- Render cycle (see CONTRACT above) --- */
  void (*begin_frame) (struct frame *f);
  void (*end_frame) (struct frame *f, bool present_p);
  void (*present) (struct frame *f);
  void (*present_later) (struct frame *f);
  bool (*in_cycle) (struct frame *f);
  bool (*pending_present) (struct frame *f);

  /* --- Clipping --- */
  /* Clip subsequent draws to the engine's clip rect for S (the native
     get_glyph_string_clip_rect result; kept driver-side so the policy
     never touches NativeRectangle).  */
  void (*clip_to_glyph_string) (struct glyph_string *s);
  /* Narrow the clip that clip_to_glyph_string set to the columns from
     X up to X + W.  */
  void (*clip_to_columns) (struct frame *f, int x, int w);
  void (*clear_clip) (struct frame *f);

  /* --- Primitives --- */
  void (*fill_rect) (struct frame *f, int x, int y, int w, int h,
                     unsigned long color);
  /* Copy the (X, Y, W, H) region of the render target to (DST_X, DST_Y).
     Source and destination may overlap (scroll_run, shift-for-insert);
     the driver resolves that (e.g. bouncing through a scratch target).  */
  void (*copy_region) (struct frame *f, int x, int y, int w, int h,
                       int dst_x, int dst_y);

  /* --- Glyphs --- */
  bool (*font_ready_p) (struct font *font);
  struct gfx_glyph *(*get_glyph) (struct font *font, unsigned int glyph_id,
				  unsigned long color);
  void (*draw_glyph) (struct frame *f, struct gfx_glyph *g,
                      float x, float ybase, unsigned long color);
  /* Color fonts (e.g. Apple Color Emoji) bypass the coverage atlas.
     COLOR is that of the text, for what has no color in the font.  */
  bool (*color_font_p) (struct font *font);
  void (*draw_color_glyph) (struct frame *f, struct font *font,
                            unsigned int glyph_id, float x, float ybase,
                            unsigned long color);
  /* Pre-rasterize the printable ASCII of F's default face.  */
  void (*warm_glyph_cache) (struct frame *f);
  /* Draw the sprite C, a character for which gfx_sprite_p holds or
     GFX_SPRITE_UNDERWAVE, over the cell (X, Y, W, H) in COLOR.  The
     driver rasterizes it with gfx_sprite_render at the cell's size in
     device pixels and caches it.  Returns false, having drawn nothing,
     when it cannot.  */
  bool (*draw_sprite) (struct frame *f, int c, int x, int y, int w, int h,
                       unsigned long color);

  /* --- Images --- */
  /* Cached texture for IMG; W and H receive the size of the whole image
     in the units of draw_texture (for slice UVs).  NULL when the image
     has no pixmap.  */
  void *(*image_texture) (struct frame *f, struct image *img,
                          int *w, int *h);
  void (*draw_texture) (struct frame *f, void *texture,
                        float x, float y, float w, float h,
                        float u0, float v0, float u1, float v1,
                        float alpha);

  /* --- Fringe bitmaps --- */
  /* Draw the engine's unsigned-short bitmap rows as COLOR.  The order of
     the bits within BW (the bitmap's OWN width) is that which the window
     system's define_fringe_bitmap leaves in them; WD is the display
     width -- when the fringe is narrower than the bitmap, draw the
     LEFT-aligned portion (like the native backends, which clip the
     full bitmap).  */
  void (*draw_bitmap) (struct frame *f, unsigned short *bits, int dh,
                       int bw, int wd, int h, int x, int y,
                       unsigned long color);

  /* --- Face stipples --- */
  /* Paint the set bits of STIPPLE, the bitmap id of a face's `:stipple'
     on F's display, in COLOR over (X, Y, W, H), leaving the other pixels
     alone.  The pattern is tiled from F's origin, one bit per pixel.  */
  void (*draw_stipple) (struct frame *f, ptrdiff_t stipple,
                        int x, int y, int w, int h, unsigned long color);

  /* --- Colors --- */
  /* Relief light/dark for S's face: platform-appearance aware (on macOS
     NSColor highlight/shadowWithLevel: shift with dark mode; a plain
     blend toward white/black does NOT match what the native backend
     renders).  */
  void (*relief_colors) (struct glyph_string *s, unsigned long *light,
                         unsigned long *dark);
  unsigned long (*frame_foreground) (struct frame *f);
  unsigned long (*frame_background) (struct frame *f);
  unsigned long (*cursor_color) (struct frame *f);

  /* --- Overlays (optional, see gfxcomp.h) --- */
  /* The state of F's overlays, or NULL if F has no driver data.  If this
     op is NULL, there are no overlays and the ops below are not used.  */
  struct gfx_comp *(*comp) (struct frame *f);
  /* The time in seconds, on the clock of struct gfx_latency_sample.  */
  double (*now) (void);
  /* The frame with the input focus on F's display, or NULL.  */
  struct frame *(*focus_frame) (struct frame *f);
  /* Keep a copy of the current target content for GFX_QUAD_SNAPSHOT.
     Returns false when it cannot, as during a render cycle.  */
  bool (*take_snapshot) (struct frame *f);
  /* Take SOURCE, in the shading language of the driver, as the shader of
     GFX_CURSOR_SHADER, or have none if it is NULL.  Return NULL, or a
     message for the user in a string to xfree if SOURCE does not work.  */
  char *(*set_shader) (const char *source);
  /* Start or stop calling gfx_latency_note_input for key presses and
     scroll events (optional).  The driver starts by itself if
     gfx_latency_on_p when it sets gfx_drv.  */
  void (*watch_input) (bool on);
  /* What it takes to show the videos of gfxvideo.c (optional).  */
  const struct gfx_video_driver *video;

  /* --- Canvases with a source (see gfxcanvas.h) --- */
  /* Have the compositor thread look at its frames.  The compositor lock
     is held, also for the other op.  */
  void (*wake) (void);
  /* Free the driver_data of a source.  Can run on any thread.  */
  void (*free_source_memory) (void *data);

  /* --- Translucency (optional) --- */
  /* Opacity in [0, 1] for background fills of KIND on F.  */
  float (*background_alpha) (struct frame *f, enum gfx_bg_kind kind);
};

/* The active driver (set by the platform backend before any policy call).
   One driver per process.  */
extern struct gfx_driver *gfx_drv;

/* Original platform implementations, captured before the rif/terminal
   hooks were patched.  The patched hooks are TERMINAL-wide, but only
   frames the GPU backend is enabled on have driver data: every other
   frame on the terminal (tooltips, frames without gpu-enable-for-frame
   and their child frames) must keep rendering through the platform's
   own backend, or they come up blank.  */
struct gfx_fallback_fns
{
  struct redisplay_interface *rif;
  void (*update_begin) (struct frame *f);
  void (*update_end) (struct frame *f);
  void (*clear_frame) (struct frame *f);
  void (*frame_up_to_date) (struct frame *f);
};
extern struct gfx_fallback_fns gfx_fallback;

/* -----------------------------------------------------------------------
   Platform-neutral drawing policy (gfxterm.c): the redisplay_interface /
   terminal hook implementations shared by every gfx driver.
   ----------------------------------------------------------------------- */

extern void gfx_draw_glyph_string (struct glyph_string *s);
extern void gfx_write_glyphs (struct window *w, struct glyph_row *updated_row,
                              struct glyph *start,
                              enum glyph_row_area updated_area, int len);
extern void gfx_clear_end_of_line (struct window *w,
                                   struct glyph_row *updated_row,
                                   enum glyph_row_area updated_area,
                                   int to_x);
extern void gfx_clear_frame (struct frame *f);
extern void gfx_clear_frame_area (struct frame *f, int x, int y,
                                  int width, int height);
extern void gfx_clear_under_internal_border (struct frame *f);
extern void gfx_flush_display (struct frame *f);
extern void gfx_present_held (struct frame *f);
extern bool gfx_blank_p (struct frame *f);

/* The background color of F, with its opacity (see GFX_COLOR_OPACITY).  */
extern unsigned long gfx_background_color (struct frame *f);
extern bool gfx_frame_gpu_p (struct frame *f);

/* While true, the window system's own functions draw all frames.  */
extern bool gfx_suspended;
extern void gfx_update_begin (struct frame *f);
extern void gfx_update_end (struct frame *f);
extern void gfx_frame_up_to_date (struct frame *f);
extern void gfx_scroll_run (struct window *w, struct run *run);
extern void gfx_after_update_window_line (struct window *w,
                                          struct glyph_row *desired_row);
extern void gfx_draw_window_cursor (struct window *w,
                                    struct glyph_row *row, int x, int y,
                                    enum text_cursor_kinds cursor_type,
                                    int cursor_width, bool on_p,
                                    bool active_p);
extern void gfx_draw_vertical_window_border (struct window *w,
                                             int x, int y0, int y1);
extern void gfx_draw_window_divider (struct window *w,
                                     int x0, int x1, int y0, int y1);
extern void gfx_draw_fringe_bitmap (struct window *w, struct glyph_row *row,
                                    struct draw_fringe_bitmap_params *p);
extern void gfx_define_fringe_bitmap (int which, unsigned short *bits,
                                      int h, int wd);
extern void gfx_destroy_fringe_bitmap (int which);
extern void gfx_compute_glyph_string_overhangs (struct glyph_string *s);
extern void gfx_shift_glyphs_for_insert (struct frame *f, int x, int y,
                                         int w, int h, int by);
extern void gfx_warm_glyph_cache (struct frame *f);

/* Characters drawn from their cell instead of from a font
   (gfxsprite.c).  */
extern bool gfx_sprite_p (int c);
extern void gfx_sprite_render (int c, int w, int h, unsigned char *px);

/* The sprite of one period of a wavy underline, for a cell of 4 by 3
   pixels of the frame.  Its code lies above the character codes.  */
enum { GFX_SPRITE_UNDERWAVE = 0x400000 };

/* Queue a rect to be cleared to the frame background at the start of the
   next render cycle (scroll-bar gutters: their hooks run in the layout
   phase, before any cycle is open).  */
extern void gfx_queue_clear (struct frame *f, int x, int y, int w, int h);

/* Drop the policy's per-frame bookkeeping (call from the platform's
   frame-resource teardown).  */
extern void gfx_free_frame_state (struct frame *f);

/* Diagnostic counters (read by gpu-draw-stats).  */
extern int mtl_dgs_call_count;
extern int mtl_dgs_nofd_count;
extern int mtl_dgs_nofont_count;
extern int mtl_dgs_drawn_count;

#endif /* EMACS_GFXDRV_H */
