/* glfns.c --- Lisp primitives of the OpenGL driver for GNU Emacs.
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

#ifdef HAVE_GFX_GL

#include "lisp.h"
#include "dispextern.h"
#include "frame.h"
#include "blockinput.h"
#include "coding.h"
#include TERM_HEADER

#include "gfxdrv.h"
#include "gfxvideo.h"
#include "glterm.h"

DEFUN ("gpu-backend-p", Fgl_backend_p, Sgl_backend_p, 0, 0, 0,
       doc: /* Return t if Emacs can draw with OpenGL on its display.
This is nil while Emacs has no graphical display, and when OpenGL is
drawn by the CPU, unless the environment variable EMACS_GPU_SOFTWARE has
a non-empty value.  */)
  (void)
{
  return gl_available_p () ? Qt : Qnil;
}

DEFUN ("gpu-frame-enabled-p", Fgl_frame_enabled_p, Sgl_frame_enabled_p,
       0, 1, 0,
       doc: /* Return t if FRAME is drawn with OpenGL.
FRAME defaults to the selected frame.  */)
  (Lisp_Object frame)
{
  return gfx_frame_gpu_p (decode_live_frame (frame)) ? Qt : Qnil;
}

DEFUN ("gpu-device-name", Fgl_device_name, Sgl_device_name, 0, 0, 0,
       doc: /* Return the name of the OpenGL renderer, or nil.  */)
  (void)
{
  const char *name = gl_renderer_name ();
  return name ? build_string (name) : Qnil;
}

DEFUN ("gpu-enable-for-frame", Fgl_enable_for_frame, Sgl_enable_for_frame,
       1, 1, 0,
       doc: /* Draw FRAME with OpenGL from now on.
Return t if that is the case.  Return nil if FRAME is a tooltip, or a
child frame whose parent frame is not drawn with OpenGL: it keeps its
usual renderer.  A child frame of a frame that is drawn with OpenGL uses
it as well from the next time that it is made visible.  */)
  (Lisp_Object frame)
{
  struct frame *f = decode_window_system_frame (frame);

  if (FRAME_TOOLTIP_P (f)
      || (FRAME_PARENT_FRAME (f)
	  && !gfx_frame_gpu_p (FRAME_PARENT_FRAME (f))))
    return Qnil;
  if (!gl_enable_frame (f))
    error ("OpenGL is not available on the display of this frame");
  return Qt;
}

DEFUN ("gpu-capture-frame", Fgl_capture_frame, Sgl_capture_frame, 1, 2, 0,
       doc: /* Save what OpenGL has drawn for FRAME to the PNG file PATH.
FRAME defaults to the selected frame.  Return t on success, and nil if
FRAME is not drawn with OpenGL or the file cannot be written.  */)
  (Lisp_Object path, Lisp_Object frame)
{
  CHECK_STRING (path);
  struct frame *f = decode_live_frame (frame);
  path = ENCODE_FILE (Fexpand_file_name (path, Qnil));

  block_input ();
  cairo_surface_t *surface = gl_capture_frame (f);
  bool saved = (surface
		&& (cairo_surface_write_to_png (surface, SSDATA (path))
		    == CAIRO_STATUS_SUCCESS));
  if (surface)
    cairo_surface_destroy (surface);
  unblock_input ();
  return saved ? Qt : Qnil;
}

DEFUN ("gpu-draw-stats", Fgl_draw_stats, Sgl_draw_stats, 0, 0, 0,
       doc: /* Return diagnostic counters for glyph rendering.
Returns an alist with: total-calls, no-fd (no render cycle), no-font,
glyphs-drawn, and these about the atlases, the textures that hold the
rasterized glyphs:
`atlas-glyphs': the bitmaps in the atlases.
`atlas-fill': the part of the coverage atlas in use, from 0.0 to 1.0.
`atlas-overflows': how often one was full and both started over.
`glyphs-rasterized': the bitmaps put into an atlas since startup.  */)
  (void)
{
  struct gl_atlas_stats a = gl_get_atlas_stats ();
  return list (Fcons (intern ("total-calls"),
		      make_fixnum (mtl_dgs_call_count)),
	       Fcons (intern ("no-fd"), make_fixnum (mtl_dgs_nofd_count)),
	       Fcons (intern ("no-font"), make_fixnum (mtl_dgs_nofont_count)),
	       Fcons (intern ("glyphs-drawn"),
		      make_fixnum (mtl_dgs_drawn_count)),
	       Fcons (intern ("atlas-glyphs"), make_fixnum (a.glyphs)),
	       Fcons (intern ("atlas-fill"), make_float (a.fill)),
	       Fcons (intern ("atlas-overflows"), make_fixnum (a.overflows)),
	       Fcons (intern ("glyphs-rasterized"),
		      make_fixnum (a.rasterized)));
}

void
syms_of_glfns (void)
{
#ifdef HAVE_PGTK
  /* gfxterm.c looks these variables up; xterm.c defines the symbols in
     the other build.  */
  DEFSYM (Qx_use_underline_position_properties,
	  "x-use-underline-position-properties");
  DEFSYM (Qx_underline_at_descent_line, "x-underline-at-descent-line");
#endif

  defsubr (&Sgl_backend_p);
  defsubr (&Sgl_frame_enabled_p);
  defsubr (&Sgl_device_name);
  defsubr (&Sgl_enable_for_frame);
  defsubr (&Sgl_capture_frame);
  defsubr (&Sgl_draw_stats);
  syms_of_gfxvideo ();

  DEFVAR_BOOL ("gpu-builtin-box-drawing", gpu_builtin_box_drawing,
    doc: /* Non-nil means the GPU backend draws box-drawing characters itself.
They then fill their character cell instead of showing the font's glyph.
This is a user option of gpu.el, whose documentation has the details.  */);
  gpu_builtin_box_drawing = true;
}

#endif /* HAVE_GFX_GL */
