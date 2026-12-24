/* gfxfns.c --- Lisp interface to the effects of the GPU display backend.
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

#include <config.h>

#if defined HAVE_MTL || defined HAVE_GFX_GL

#include <unistd.h>

#include "lisp.h"
#include "dispextern.h"
#include "frame.h"
#include "blockinput.h"
#include "termhooks.h"

#include "gfxcanvas.h"
#include "gfxcomp.h"
#include "gfxdrv.h"

/* Redraw the frames that have overlays.  */
static void
gfx_garbage_frames (void)
{
  Lisp_Object tail, frame;
  FOR_EACH_FRAME (tail, frame)
    if (gfx_frame_comp (XFRAME (frame)))
      SET_FRAME_GARBAGED (XFRAME (frame));
}

DEFUN ("gpu-cursor-mode", Fgpu_cursor_mode, Sgpu_cursor_mode, 1, 1, 0,
       doc: /* Set how the cursor looks and moves to MODE.
MODE is an integer 0-9:
  0 = block (static filled rectangle)
  1 = spring (critically-damped spring)
  2 = torpedo (trail of past positions)
  3 = sonicboom (expanding ring on jump)
  4 = ripple (3 concentric expanding rings)
  5 = pixiedust (radial particle burst)
  6 = hollow (outline box)
  7 = beam (thin vertical bar)
  8 = smear (stretches from the old cell to the new one)
  9 = shader (the shader of `gpu-cursor-shader' draws the effect)  */)
  (Lisp_Object mode)
{
  CHECK_FIXNAT (mode);
  if (XFIXNAT (mode) > GFX_CURSOR_SHADER)
    error ("gpu-cursor-mode: mode must be 0-9");
  if (XFIXNAT (mode) == gfx_settings.cursor_mode)
    return mode;

  Lisp_Object tail, frame;
  gfx_comp_lock ();
  gfx_settings.cursor_mode = XFIXNAT (mode);
  /* A trail from before does not belong to the new mode.  */
  FOR_EACH_FRAME (tail, frame)
    {
      struct gfx_comp *c = gfx_frame_comp (XFRAME (frame));
      if (c)
	c->animator.trail_count = 0;
    }
  gfx_comp_unlock ();
  /* The mode decides whether redisplay draws the cursor.  */
  gfx_garbage_frames ();
  return mode;
}

DEFUN ("gpu-smear-duration", Fgpu_smear_duration, Sgpu_smear_duration,
       1, 1, 0,
       doc: /* Set the smear cursor's catch-up time in seconds (default 0.12).
Moves shorter than 100 pixels take less, down to half the time.  Zero
disables the smear.  */)
  (Lisp_Object secs)
{
  CHECK_NUMBER (secs);
  double d = XFLOATINT (secs);
  if (! (d >= 0.0 && d <= 2.0))
    error ("gpu-smear-duration: must be 0.0-2.0");
  gfx_comp_lock ();
  gfx_settings.smear_duration = d;
  gfx_comp_unlock ();
  return secs;
}

DEFUN ("gpu-cursor-shader", Fgpu_cursor_shader, Sgpu_cursor_shader, 3, 3, 0,
       doc: /* Let the fragment shader SOURCE draw the effect of cursor mode 9.
SOURCE is a string with a shader in the Metal Shading Language on macOS
and in GLSL ES 3.00 elsewhere, or nil for no shader.
`gpu--translate-shader' makes one from a shader file for Ghostty.
The shader runs for SECONDS after each move of the cursor.  It changes
no more than MARGIN pixels around the old and the new cell, or the whole
frame if MARGIN is nil.
Return t, or nil if no frame uses the GPU backend.  Signal an error if
SOURCE cannot be compiled.  */)
  (Lisp_Object source, Lisp_Object seconds, Lisp_Object margin)
{
  double duration = 0;
  int pixels = -1;
  if (!NILP (source))
    {
      CHECK_STRING (source);
      CHECK_NUMBER (seconds);
      duration = XFLOATINT (seconds);
      if (! (duration > 0.0 && duration <= 60.0))
	error ("gpu-cursor-shader: SECONDS must be above 0 and at most 60");
      if (!NILP (margin))
	pixels = check_integer_range (margin, 0, 100000);
    }
  if (!gfx_drv || !gfx_drv->set_shader)
    return Qnil;

  gfx_comp_lock ();
  gfx_settings.shader_duration = 0;
  gfx_comp_unlock ();
  block_input ();
  char *message = gfx_drv->set_shader (NILP (source) ? NULL : SSDATA (source));
  unblock_input ();
  if (message)
    {
      Lisp_Object text = build_string (message);
      xfree (message);
      xsignal2 (Qerror, build_string ("Cannot compile the shader"), text);
    }
  gfx_comp_lock ();
  gfx_settings.shader_duration = duration;
  gfx_settings.shader_margin = pixels;
  gfx_comp_unlock ();
  return Qt;
}

DEFUN ("gpu-trail-length", Fgpu_trail_length, Sgpu_trail_length, 1, 1, 0,
       doc: /* Set torpedo cursor trail length (1-40, default 20).  */)
  (Lisp_Object len)
{
  CHECK_FIXNAT (len);
  if (XFIXNAT (len) < 1 || XFIXNAT (len) > GFX_TRAIL_MAX)
    error ("gpu-trail-length: must be 1-%d", GFX_TRAIL_MAX);
  gfx_comp_lock ();
  gfx_settings.trail_length = XFIXNAT (len);
  gfx_comp_unlock ();
  return len;
}

DEFUN ("gpu-cursor-suppress-effects", Fgpu_cursor_suppress_effects,
       Sgpu_cursor_suppress_effects, 1, 1, 0,
       doc: /* Suppress motion cursor effects for the next redisplay when SUPPRESS.
When SUPPRESS is non-nil, the next cursor placement does not trigger the
burst effects (sonicboom, ripple, pixiedust), the torpedo trail and the
smear.  Set from `pre-command-hook', this lets the cursor move without
them while typing.  */)
  (Lisp_Object suppress)
{
  /* What the command does shows at once.  */
  gfx_end_cursor_fade (SELECTED_FRAME ());
  gfx_settings.suppress_effects = !NILP (suppress);
  return suppress;
}

DEFUN ("gpu-animations", Fgpu_animations, Sgpu_animations, 0, 1, 0,
       doc: /* Enable or disable the cursor effects of the GPU backend.
With ENABLE non-nil, turn on the animated cursor effects and particles,
drawn as an overlay.  With ENABLE nil, redisplay draws the cursor like
without the backend, and there is no overlay for it.
Returns t when animations are enabled, nil otherwise.  */)
  (Lisp_Object enable)
{
  bool on = !NILP (enable);
  if (on != gfx_settings.animations)
    {
      gfx_comp_lock ();
      gfx_settings.animations = on;
      gfx_comp_unlock ();
      /* Whether redisplay draws the cursor depends on it.  */
      gfx_garbage_frames ();
    }
  return on ? Qt : Qnil;
}

DEFUN ("gpu-animation-status", Fgpu_animation_status, Sgpu_animation_status,
       0, 0, 0,
       doc: /* Return an alist with the settings of the cursor effects.  */)
  (void)
{
  return list4 (Fcons (intern ("animations"),
		       gfx_settings.animations ? Qt : Qnil),
		Fcons (intern ("cursor-mode"),
		       make_fixnum (gfx_settings.cursor_mode)),
		Fcons (intern ("trail-length"),
		       make_fixnum (gfx_settings.trail_length)),
		Fcons (intern ("cursor-shader"),
		       gfx_settings.shader_duration > 0 ? Qt : Qnil));
}

DEFUN ("gpu-selected-window-border", Fgpu_selected_window_border,
       Sgpu_selected_window_border, 3, 3, 0,
       doc: /* Set the border drawn around the selected window of FRAME.
WIDTH is its width in pixels, or nil for no border.  COLOR is a color
name.  The border shows only while FRAME has the input focus; call this
again when the focus changes.  Return nil if FRAME does not use the GPU
backend, t otherwise.  */)
  (Lisp_Object frame, Lisp_Object width, Lisp_Object color)
{
  CHECK_LIVE_FRAME (frame);
  struct frame *f = XFRAME (frame);
  struct gfx_comp *comp = gfx_frame_comp (f);
  if (!comp)
    return Qnil;

  int w = NILP (width) ? 0 : check_integer_range (width, 0, INT_MAX);
  Emacs_Color c = { 0 };
  if (w > 0)
    {
      CHECK_STRING (color);
      if (!FRAME_TERMINAL (f)->defined_color_hook (f, SSDATA (color), &c,
						   true, false))
	error ("Undefined color: %s", SDATA (color));
    }
  struct gfx_scene *s = &comp->next;
  bool changed = w != s->border_width || c.pixel != s->border_color;
  s->border_width = w;
  s->border_color = c.pixel;
  gfx_update_window_marks (f, changed);
  return Qt;
}

DEFUN ("gpu-window-dim", Fgpu_window_dim, Sgpu_window_dim, 1, 2, 0,
       doc: /* Dim the windows other than the selected one by OPACITY.
OPACITY is the opacity of an overlay drawn on them, a number between
0.0 and 1.0; nil or zero means no dimming.  COLOR is the color of the
overlay, a color name.  If it is nil or omitted, the overlay has the
frame's background color, which fades the contents of the windows
toward the background.  Only the frame with the input focus is dimmed,
and never its minibuffer window; call this or
`gpu-selected-window-border' again when the focus changes.  */)
  (Lisp_Object opacity, Lisp_Object color)
{
  double d = 0;
  if (!NILP (opacity))
    {
      CHECK_NUMBER (opacity);
      d = XFLOATINT (opacity);
      if (! (d >= 0.0 && d <= 1.0))
	error ("gpu-window-dim: must be 0.0-1.0");
    }
  Lisp_Object tail, frame;
  long pixel = -1;
  if (d > 0 && !NILP (color))
    {
      CHECK_STRING (color);
      /* Without a frame that uses the backend there is nothing to dim,
	 and `gpu-enable' calls this again.  */
      FOR_EACH_FRAME (tail, frame)
	{
	  struct frame *f = XFRAME (frame);
	  Emacs_Color c;
	  if (!gfx_frame_comp (f))
	    continue;
	  if (!FRAME_TERMINAL (f)->defined_color_hook (f, SSDATA (color), &c,
						       true, false))
	    error ("Undefined color: %s", SDATA (color));
	  pixel = c.pixel & 0xFFFFFF;
	  break;
	}
    }
  gfx_settings.window_dim = d;
  gfx_settings.window_dim_color = pixel;

  FOR_EACH_FRAME (tail, frame)
    gfx_update_window_marks (XFRAME (frame), true);
  return opacity;
}

DEFUN ("gpu-window-flash", Fgpu_window_flash, Sgpu_window_flash, 1, 2, 0,
       doc: /* Let a window flash for SECONDS when it becomes the selected one.
The flash is an overlay in the frame's foreground color that starts
with OPACITY, a number between 0.0 and 1.0, and fades out.  SECONDS is
a number from 0 to 2; with zero or nil, or without OPACITY, no window
flashes.  The window is the one that `gpu-selected-window-border'
marks, so a flash starts only in the frame with the input focus and
using the minibuffer starts none.  A flash that is running keeps the
values it started with.  */)
  (Lisp_Object seconds, Lisp_Object opacity)
{
  double d = 0, o = 0;
  if (!NILP (seconds))
    {
      CHECK_NUMBER (seconds);
      d = XFLOATINT (seconds);
      if (! (d >= 0.0 && d <= 2.0))
	error ("gpu-window-flash: SECONDS must be 0.0-2.0");
    }
  if (!NILP (opacity))
    {
      CHECK_NUMBER (opacity);
      o = XFLOATINT (opacity);
      if (! (o >= 0.0 && o <= 1.0))
	error ("gpu-window-flash: OPACITY must be 0.0-1.0");
    }
  gfx_settings.window_flash = d;
  gfx_settings.window_flash_opacity = o;
  return seconds;
}

DEFUN ("gpu-child-frame-fade", Fgpu_child_frame_fade, Sgpu_child_frame_fade,
       1, 1, 0,
       doc: /* Let a child frame fade in over SECONDS when it is shown.
SECONDS is a number from 0 to 2; with zero or nil the frame shows at
once.  */)
  (Lisp_Object seconds)
{
  double d = 0;
  if (!NILP (seconds))
    {
      CHECK_NUMBER (seconds);
      d = XFLOATINT (seconds);
      if (!(d >= 0.0 && d <= 2.0))
	error ("gpu-child-frame-fade: must be 0.0-2.0");
    }
  gfx_settings.child_fade = d;
  return seconds;
}

DEFUN ("gpu-transition-start", Fgpu_transition_start, Sgpu_transition_start,
       1, 2, 0,
       doc: /* Crossfade the current frame content over the next redraw.
Snapshot what FRAME shows now and fade it out over DURATION seconds
while the new content appears underneath.  Driven by gpu.el's
buffer-switch hook; callable directly for custom effects.  FRAME
defaults to the selected frame.  Returns t if the snapshot was taken.  */)
  (Lisp_Object duration, Lisp_Object frame)
{
  if (NILP (frame))
    frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  CHECK_NUMBER (duration);
  block_input ();
  bool ok = gfx_start_fade (XFRAME (frame), XFLOATINT (duration));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-fade-cursor", Fgpu_fade_cursor, Sgpu_fade_cursor, 1, 1, 0,
       doc: /* Let the cursor of the selected frame fade to its next look.
What its place shows now fades out over SECONDS while the next redisplay
draws the cursor there or removes it.  The fade ends when the cursor
moves or a command runs.  Return t if it was started.  */)
  (Lisp_Object seconds)
{
  CHECK_NUMBER (seconds);
  block_input ();
  bool ok = gfx_start_cursor_fade (SELECTED_FRAME (), XFLOATINT (seconds));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-transition-active-p", Fgpu_transition_active_p,
       Sgpu_transition_active_p, 0, 1, 0,
       doc: /* Return t while a cross-fade of FRAME or its cursor is running.
FRAME defaults to the selected frame.  Test harnesses use it to wait
for a quiescent frame before capturing the screen.  */)
  (Lisp_Object frame)
{
  if (NILP (frame))
    frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  return gfx_fade_active_p (XFRAME (frame)) ? Qt : Qnil;
}

DEFUN ("gpu-canvas-set-source", Fgpu_canvas_set_source,
       Sgpu_canvas_set_source, 2, 2, 0,
       doc: /* Show the pictures of SOURCE in place of the pixels of CANVAS.
CANVAS is a canvas image specification.  SOURCE is a user pointer from a
dynamic module to a struct emacs_canvas_source, see canvas-source.h in the
sources of Emacs, or nil for CANVAS to show its own pixels again.

The thread that puts frames on the screen takes the pictures from SOURCE,
without redisplay and also while Lisp runs.  It stops looking for new ones
when none came for a moment; `canvas-refresh' makes it look again.  The
pictures are scaled like the pixels of CANVAS, but `:rotation' and `:flip'
do not apply to them.

Only frames for which `gpu-frame-enabled-p' returns t show the pictures;
others show the pixels of CANVAS.  Return t, or nil if the GPU has not
drawn any frame yet.  */)
  (Lisp_Object canvas, Lisp_Object source)
{
#ifdef HAVE_MODULES
  struct gfx_source *s = NULL;
  if (!gfx_drv)
    return Qnil;
  if (!NILP (source))
    {
      CHECK_TYPE (USER_PTRP (source), Quser_ptrp, source);
      struct emacs_canvas_source *src = XUSER_PTR (source)->p;
      if (!src || src->magic != EMACS_CANVAS_SOURCE_MAGIC
	  || src->size < sizeof *src || !src->memory
	  || (uintptr_t) src->memory % getpagesize () != 0
	  || src->memory_size % getpagesize () != 0)
	error ("Not a canvas source");
      s = gfx_source_new (src);
    }
  if (!canvas_set_source (canvas, s))
    {
      if (s)
	gfx_source_free (s);
      error ("Not a canvas");
    }
  return Qt;
#else
  return Qnil;
#endif
}

DEFUN ("gpu-latency-log", Fgpu_latency_log, Sgpu_latency_log, 1, 1, 0,
       doc: /* Start recording present latencies if ENABLE is non-nil, else stop.
Starting or stopping clears the log; `gpu-latency-samples' reads it.
Return ENABLE.  */)
  (Lisp_Object enable)
{
  block_input ();
  gfx_latency_log (!NILP (enable));
  unblock_input ();
  return enable;
}

DEFUN ("gpu-latency-mark", Fgpu_latency_mark, Sgpu_latency_mark, 0, 0, 0,
       doc: /* Take the current time as the time of an input event.
The latency log treats it like a key press.  This is for measuring from
Lisp.  */)
  (void)
{
  if (gfx_drv)
    gfx_latency_note_input (gfx_drv->now ());
  return Qnil;
}

DEFUN ("gpu-latency-samples", Fgpu_latency_samples, Sgpu_latency_samples,
       0, 0, 0,
       doc: /* Return the presents recorded by `gpu-latency-log' and clear the log.
The value is a list with one element (INPUT DRAW QUEUED PRESENTED
REASONS GPU-START GPU-END) per present of any frame, oldest first.  All
but REASONS are times in seconds on a common clock:

INPUT is the oldest key press or scroll event that redisplay had not
drawn anything after yet, or nil if there was none.  The first drawing
within a second of the event counts, on any frame; after a second the
event is dropped.
DRAW is when redisplay finished drawing the oldest change the present
shows, or nil for a present that shows no new drawing.
QUEUED is when the present was started, before its commands went to
the graphics processor.
PRESENTED is when it reached the screen, or nil if the system did not
report that.  On macOS it does not for a window that is not visible, nor
for the first present after about a second without one.

REASONS is a list of what, besides that drawing, made the present due:
`request': something other than drawing changed, such as the
selected-window border or a video.
`effect': a cursor effect was running.
`fade': the cross-fade or a window flash was running.
`video': a video had a new frame.
`canvas': the source of a canvas had a new picture.

GPU-START and GPU-END are when the graphics processor began and
finished the commands of the present, or nil if that is not known, as
with OpenGL.

The log keeps the last 4096 presents.  */)
  (void)
{
  struct gfx_latency_sample *v;
  int n = gfx_latency_take_samples (&v);
  Lisp_Object result = Qnil;
  static const char *const reason_names[]
    = { "request", "effect", "fade", "video", "canvas" };
  while (n-- > 0)
    {
      Lisp_Object reasons = Qnil;
      for (int i = countof (reason_names) - 1; i >= 0; i--)
	if (v[n].reasons & (1u << i))
	  reasons = Fcons (intern (reason_names[i]), reasons);
      result
	= Fcons (CALLN (Flist,
			v[n].input > 0 ? make_float (v[n].input) : Qnil,
			v[n].draw > 0 ? make_float (v[n].draw) : Qnil,
			make_float (v[n].queued),
			(v[n].presented > 0
			 ? make_float (v[n].presented) : Qnil),
			reasons,
			(v[n].gpu_start > 0
			 ? make_float (v[n].gpu_start) : Qnil),
			v[n].gpu_end > 0 ? make_float (v[n].gpu_end) : Qnil),
		 result);
    }
  xfree (v);
  return result;
}

void
syms_of_gfxfns (void)
{
  defsubr (&Sgpu_cursor_mode);
  defsubr (&Sgpu_smear_duration);
  defsubr (&Sgpu_cursor_shader);
  defsubr (&Sgpu_trail_length);
  defsubr (&Sgpu_cursor_suppress_effects);
  defsubr (&Sgpu_animations);
  defsubr (&Sgpu_animation_status);
  defsubr (&Sgpu_selected_window_border);
  defsubr (&Sgpu_window_dim);
  defsubr (&Sgpu_window_flash);
  defsubr (&Sgpu_child_frame_fade);
  defsubr (&Sgpu_transition_start);
  defsubr (&Sgpu_fade_cursor);
  defsubr (&Sgpu_transition_active_p);
  defsubr (&Sgpu_canvas_set_source);
  defsubr (&Sgpu_latency_log);
  defsubr (&Sgpu_latency_mark);
  defsubr (&Sgpu_latency_samples);
}

#endif /* HAVE_MTL || HAVE_GFX_GL */
