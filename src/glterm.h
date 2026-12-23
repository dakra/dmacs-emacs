/* glterm.h --- OpenGL drawing driver for GNU Emacs.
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

#ifndef EMACS_GLTERM_H
#define EMACS_GLTERM_H

#ifdef HAVE_GFX_GL

#include <cairo.h>
#include "dispextern.h"
#include "termhooks.h"

/* The state of the glyph atlases, for gpu-draw-stats.  */
struct gl_atlas_stats
{
  int glyphs;			/* bitmaps in the atlases */
  double fill;			/* used part of the coverage atlas, 0 to 1 */
  int overflows;		/* how often the atlases started over */
  int rasterized;		/* bitmaps put into an atlas since startup */
};

extern bool gl_available_p (void);
extern const char *gl_renderer_name (void);
extern bool gl_enable_frame (struct frame *);
extern void gl_disable_frame (struct frame *);
extern void gl_display_closed (Display_Info *);
extern bool gl_comp_stop (double);
extern cairo_surface_t *gl_capture_frame (struct frame *);
extern struct gl_atlas_stats gl_get_atlas_stats (void);

/* For the window system code.  F draws with OpenGL, see
   gfx_frame_gpu_p.  */
extern void gl_clear_area (struct frame *, int, int, int, int);
extern void gl_invert_area (struct frame *, int, int, int, int);
extern void gl_expose_frame (struct frame *);
extern void gl_note_input (struct input_event *);
#ifdef HAVE_PGTK
extern bool gl_paint_widget (struct frame *, cairo_t *);
#endif

extern void syms_of_glfns (void);

#endif /* HAVE_GFX_GL */
#endif /* EMACS_GLTERM_H */
