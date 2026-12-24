/* gfxcomp.h --- Effects of the GPU display backend.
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
along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.  */

#ifndef EMACS_GFXCOMP_H
#define EMACS_GFXCOMP_H

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

struct frame;
struct gfx_source;

/* A driver's compositor thread shows the render target of a frame with
   overlays on top: the cross-fade, the marks of the selected window and
   the cursor effects.  This interface has all of that but the drawing.

   The thread that draws prepares a scene and publishes it; the
   compositor thread advances the effects of the published scene and gets
   the overlays as quads.

   Lengths are in pixels of the frame, times in seconds on the clock of
   the driver, and colors are 0xRRGGBB.  */

/* How the cursor moves to another cell.  The numbers are those of the
   primitive gpu-cursor-mode.  */
enum gfx_cursor_mode
{
  GFX_CURSOR_BLOCK,		/* at once, without an effect */
  GFX_CURSOR_SPRING,		/* it glides there */
  GFX_CURSOR_TORPEDO,		/* it leaves a trail */
  GFX_CURSOR_SONICBOOM,		/* a ring expands from the new cell */
  GFX_CURSOR_RIPPLE,		/* three rings do */
  GFX_CURSOR_PIXIEDUST,		/* particles fly off the new cell */
  GFX_CURSOR_HOLLOW,		/* drawn as an outline, no effect */
  GFX_CURSOR_BEAM,		/* drawn as a thin bar, no effect */
  GFX_CURSOR_SMEAR,		/* it stretches there from the old cell */
  GFX_CURSOR_SHADER,		/* a shader draws the effect */
};

/* The most samples of a trail, and the most particles and rings.  */
enum { GFX_TRAIL_MAX = 40, GFX_PARTICLES_MAX = 80 };

/* What Lisp can set.  The compositor thread reads the first six
   members; change them only with the compositor lock held.  */
struct gfx_settings
{
  enum gfx_cursor_mode cursor_mode;
  int trail_length;

  /* Seconds that a smear takes to (nearly) end after a move of 100
     pixels or more.  */
  float smear_duration;

  /* Seconds that the shader of GFX_CURSOR_SHADER runs after a move, 0
     while the driver has none, and how many pixels around the old and the
     new cell it can change, or -1 for the whole frame.  */
  float shader_duration;
  int shader_margin;

  /* Whether there are cursor effects.  If not, redisplay draws the
     cursor in all modes.  */
  bool animations;

  /* Whether the next move of the cursor starts no trail, smear, rings
     or particles.  */
  bool suppress_effects;

  /* The opacity of the overlay on the windows other than the selected
     one, 0 for none, and its color, or -1 for the frame's background
     color.  */
  float window_dim;
  long window_dim_color;

  /* The seconds that a window flashes when it becomes the selected one,
     0 for no flash, and the opacity that the flash starts with.  */
  float window_flash;
  float window_flash_opacity;

  /* The seconds that a child frame takes to fade in when it is shown, 0
     for no fade.  */
  double child_fade;
};
extern struct gfx_settings gfx_settings;

struct gfx_rect
{
  int x, y, width, height;
};

/* The cursor of a frame's selected window.  */
struct gfx_cursor
{
  unsigned serial;		/* incremented when the rect changes */
  int x, y, width, height;
  unsigned long color;
  int style;			/* one of Ghostty's CURSORSTYLE_* */
  bool hidden;			/* nothing to show, e.g. blinked off */
  bool absent;			/* nothing to show when blinked on either */
  bool suppress;		/* the last move starts no effects */
};

/* What the overlays of a frame depend on.  */
struct gfx_scene
{
  float width, height;		/* of the frame */
  double interval;		/* least time between two presents */

  /* The snapshot of an earlier content fades out over the frame, or, if
     FADE_CURSOR, over the cell of the cursor only.  The duration is 0 if
     there is none.  FADE_SHOWN tells whether an overlay drew the cursor
     when the snapshot was taken.  */
  double fade_start, fade_duration;
  bool fade_cursor, fade_shown;

  /* The border around the selected window.  The width is 0 for no
     border; the rect is empty while the frame marks no window.  */
  int border_width;
  unsigned long border_color;
  struct gfx_rect border;

  /* The overlay of opacity DIM covers DIMMED but for LIT, the selected
     window.  Both are empty while the frame has nothing to dim.  */
  float dim;
  unsigned long dim_color;
  struct gfx_rect dimmed, lit;

  /* The overlay that fades out on the window that became the selected
     one.  */
  struct gfx_rect flash;
  double flash_start, flash_duration;
  float flash_opacity;
  unsigned long flash_color;

  struct gfx_cursor cursor;

  /* For the shader: the colors of the frame, whether it has the input
     focus, and since when.  */
  unsigned long foreground, background;
  bool focused;
  double focus_time;

  /* See struct gfx_latency_sample.  */
  double latency_input, latency_draw;
};

/* One moving square or expanding ring of a cursor effect.  */
struct gfx_particle
{
  float x, y;			/* the center */
  float vx, vy;			/* the velocity */
  float age;			/* 0 when it appears, 1 when it is gone */
  float size;			/* side of a square, line width of a ring */
  float radius;			/* of a ring */
  float growth;			/* how fast RADIUS grows, 0 for a square */
  unsigned long color;
};

struct gfx_spring
{
  float pos, vel;
};

/* What the shader is told about a cursor.  */
struct gfx_shader_cursor
{
  float x, y, width, height;
  unsigned long color;
  int style;
};

/* The cursor effects of a frame.  */
struct gfx_animator
{
  /* The cell of the cursor, and its color.  */
  float x, y, width, height;
  unsigned long color;
  bool hidden;

  /* The opacity of the cursor if an overlay draws it.  */
  float opacity;

  /* Whether the next placement starts no effects.  */
  bool suppress;

  /* GFX_CURSOR_SPRING: the position on the way to the cell.  */
  struct gfx_spring spring_x, spring_y;

  /* GFX_CURSOR_SMEAR: the four corners, clockwise from the top left one,
     the time constant with which each approaches the cell, and whether
     any has yet to arrive.  */
  float smear_x[4], smear_y[4], smear_tau[4];
  bool smearing;

  /* GFX_CURSOR_TORPEDO: past positions and the seconds since then, in a
     ring buffer with the oldest at trail_head.  */
  float trail_x[GFX_TRAIL_MAX], trail_y[GFX_TRAIL_MAX];
  float trail_age[GFX_TRAIL_MAX];
  int trail_head, trail_count;

  struct gfx_particle particles[GFX_PARTICLES_MAX];
  int particle_count;

  /* GFX_CURSOR_SHADER: the cursor before and after its last move, when
     that was, whether the shader is running, the number of its presents,
     the time of the last one, and the time that it sees as 0.  */
  struct gfx_shader_cursor shader_old, shader_new;
  double shader_start;
  bool shading;
  int shader_frame;
  double shader_last, shader_epoch;
};

/* Where a frame shows a canvas image that has a source, see gfxcanvas.h.  */
struct gfx_canvas_place
{
  struct gfx_source *source;
  struct gfx_rect rect;		/* of the whole image */
  struct gfx_rect clip;		/* the part of it to show */
  uint64_t shown;		/* serial of the picture in the last present */
};

/* The most of them in a frame.  */
enum { GFX_PLACES_MAX = 16 };

/* What the driver keeps per frame, zero at first.  */
struct gfx_comp
{
  /* The scene to publish next.  It belongs to the thread that draws,
     what follows is guarded by the compositor lock.  */
  struct gfx_scene next;

  /* The scene published last, and whether it was not presented yet.  */
  struct gfx_scene scene;
  bool dirty;

  /* Whether it was published without new drawing since the last
     present.  */
  bool requested;

  /* When drawing was committed without being published, or 0.  The scene
     does not go with the render target until the next publish.  */
  double held;

  /* Whether the last present showed a running cursor effect, the
     cross-fade, a flash.  */
  bool effects, fading, flashing;

  struct gfx_animator animator;
  unsigned cursor_serial;	/* of the cursor that the animator has */
  double stepped;		/* when the animator advanced last */

  /* The video of gfxvideo.c in the frame, or NULL, and whether its picture
     or its place has changed since the last present.  */
  struct gfx_video *video;
  bool video_changed;

  struct gfx_canvas_place places[GFX_PLACES_MAX];
  int place_count;

  double wake;			/* no present before this time */
};

/* The lock for what the compositor thread and other threads share.  Do
   not take it in a callback that can run with a lock of the window system
   or the GPU driver held: the compositor thread may wait for that lock
   while it holds this one.  */
extern pthread_mutex_t gfx_comp_mutex;
extern void gfx_comp_lock (void);
extern void gfx_comp_unlock (void);

/* For the thread that draws.  */

/* Return what the functions here work on for F, or NULL if F is not drawn
   with a driver that has overlays.  */
extern struct gfx_comp *gfx_frame_comp (struct frame *f);

/* Tell the cursor effects of F where the cursor is, or with a WIDTH or
   HEIGHT that is not positive that there is none to show.  Return true
   if an overlay draws the cursor, and redisplay must not.  */
extern bool gfx_note_cursor (struct frame *f, int x, int y, int width,
			     int height, unsigned long color);

/* Bring the border of F's selected window, the dimming of the other ones
   and the flash up to date.  Present F if one of them changed, or if
   FORCE and F shows a border or dimmed windows, unless a render cycle is
   open.  */
extern void gfx_update_window_marks (struct frame *f, bool force);

/* Let what F shows now fade out over SECS seconds on top of what it shows
   next.  Return false if that is not possible.  */
extern bool gfx_start_fade (struct frame *f, float secs);
extern bool gfx_fade_active_p (struct frame *f);

/* Let what the cell of F's cursor shows now fade out over SECS seconds on
   top of what it shows next, unless the cursor moves.  Return false if
   that is not possible.  */
extern bool gfx_start_cursor_fade (struct frame *f, float secs);
extern void gfx_end_cursor_fade (struct frame *f);

/* Likewise, if that cell overlaps the rect at X, Y, in which the text is
   about to change.  */
extern void gfx_end_cursor_fade_in (struct frame *f, int x, int y, int width,
				    int height);

/* For the driver.  */

/* A render cycle of C's frame has ended.  */
extern void gfx_comp_drawn (struct gfx_comp *c);

/* Make C's next scene, that of frame F, the one to present.  The
   compositor lock is held.  */
extern void gfx_comp_publish (struct gfx_comp *c, struct frame *f);

/* Hold back presents of C, whose render target has drawing that is not
   to be shown yet.  The compositor lock is held.  */
extern void gfx_comp_hold (struct gfx_comp *c);

/* For the compositor thread, with the compositor lock held.  */

/* Return whether a present would differ from the last one.  */
extern bool gfx_comp_changed_p (struct gfx_comp *c);

/* Return when the scene of C can be presented at the earliest.  */
extern double gfx_comp_due (struct gfx_comp *c);

/* What, besides drawing, made a present due.  */
enum
{
  GFX_DUE_REQUEST = 1 << 0,	/* a publish without new drawing */
  GFX_DUE_EFFECT = 1 << 1,	/* a running cursor effect */
  GFX_DUE_FADE = 1 << 2,	/* a running cross-fade or flash */
  GFX_DUE_VIDEO = 1 << 3,	/* a new frame of a video */
  GFX_DUE_CANVAS = 1 << 4,	/* a new picture of a canvas's source */
};

/* Begin a present of C at the time NOW: advance the cursor effects, and
   return the GFX_DUE_* bits.  */
extern unsigned gfx_comp_step (struct gfx_comp *c, double now);

enum gfx_quad_kind
{
  GFX_QUAD_COLOR,		/* one color, blended with its opacity */
  GFX_QUAD_SNAPSHOT,		/* the snapshot of gfx_start_fade there,
				   likewise */
  GFX_QUAD_TARGET,		/* the render target there, which replaces
				   what is below */
};

struct gfx_quad
{
  enum gfx_quad_kind kind;
  float x[4], y[4];		/* clockwise from the top left corner */
  float r, g, b, a;		/* not premultiplied */
};

/* Call DRAW with DATA and each overlay of C at the time NOW, the lowest
   one first.  A quad consists of the triangles of its corners 0, 1, 2
   and 0, 2, 3.  Call this after gfx_comp_step, for each present: it also
   finds out whether a fade or a flash has ended.  */
extern void gfx_comp_draw (struct gfx_comp *c, double now,
			   void (*draw) (void *data,
					 const struct gfx_quad *quad),
			   void *data);

/* The uniform block of the shader in the layout std140.  The other half of
   it is gpu--shader-prefix in gpu.el.  Lengths are in device pixels with y
   growing downwards, and colors have no opacity.  */
struct gfx_shader_uniforms
{
  float resolution[3], time;
  float time_delta, frame_rate;
  int frame;
  float sample_rate;
  float channel_time[4][4];
  float channel_resolution[4][4];
  float mouse[4], date[4];
  /* The left and the bottom edge, width and height.  */
  float cursor[4], old_cursor[4];
  float cursor_color[4], old_cursor_color[4];
  int cursor_style, old_cursor_style, cursor_visible;
  float cursor_time;
  float focus_time;
  int focus;

  /* The driver sets these.  MIN_ALPHA is 1 for an opaque frame.  The
     position of a fragment in the frame is its x minus LEFT, and
     FLIP_HEIGHT minus its y, or its y if FLIP_HEIGHT is 0.  */
  float min_alpha, flip_height;
  float background[3], left;

  float foreground[4], text_cursor_color[4], cursor_text[4];
};

/* Return whether the shader runs in the present of C at the time NOW.  If
   so, set *U, and *AREA to the device pixels that the shader draws, after
   the render target and below the overlays.  The render target has WIDTH x
   HEIGHT of them.  Call this after gfx_comp_step.  */
extern bool gfx_comp_shader (struct gfx_comp *c, double now,
			     int width, int height,
			     struct gfx_shader_uniforms *u,
			     struct gfx_rect *area);

/* The present of C that began at NOW is done, and its latency was
   recorded.  */
extern void gfx_comp_presented (struct gfx_comp *c, double now);

/* The latency log.  */

/* One present.  Times are 0 if there is none or it is not known.  */
struct gfx_latency_sample
{
  double input;			/* oldest input event the present shows */
  double draw;			/* end of the oldest render cycle it shows */
  double queued;		/* the present was started */
  double presented;		/* it reached the screen */
  unsigned reasons;		/* GFX_DUE_* bits */
  double gpu_start;		/* the GPU began the present's commands */
  double gpu_end;		/* it finished them */
};

/* Start or stop the log.  */
extern void gfx_latency_log (bool on);

/* Take T as the time of an input event.  */
extern void gfx_latency_note_input (double t);

/* Store the recorded samples, oldest first, in a malloc'd array at *OUT,
   clear the log and return their number.  */
extern int gfx_latency_take_samples (struct gfx_latency_sample **out);

/* These can be called from any thread.  */
extern bool gfx_latency_on_p (void);
extern void gfx_latency_record (const struct gfx_latency_sample *s);

extern void syms_of_gfxfns (void);

#endif /* EMACS_GFXCOMP_H */
