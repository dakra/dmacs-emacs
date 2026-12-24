/* gfxcanvas.h --- Canvas images that the compositor thread draws.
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

#ifndef EMACS_GFXCANVAS_H
#define EMACS_GFXCANVAS_H

#include "canvas-source.h"
#include "gfxcomp.h"

/* A canvas with a source keeps its place in the text, and redisplay draws
   its own pixels there.  The compositor thread draws the newest picture of
   the source over them.  The compositor lock guards what is here.  */

struct gfx_source
{
  struct emacs_canvas_source *src;

  /* The canvas and the places that show it, and the pictures.  */
  int refs;

  /* The canvas and the places alone.  */
  int users;

  /* The picture taken last, or NULL.  Dropped with the last user.  */
  struct gfx_canvas_picture *shown;

  /* Until this time the compositor thread keeps looking for new pictures
     by itself.  */
  double active;

  /* What the driver made of the source's memory, or NULL.  */
  void *driver_data;
};

struct gfx_canvas_picture
{
  struct emacs_canvas_picture picture;
  struct gfx_source *source;
  int refs;
};

/* For the main thread, without the compositor lock.  */

extern struct gfx_source *gfx_source_new (struct emacs_canvas_source *src);
extern void gfx_source_free (struct gfx_source *s);

/* S may have a new picture: look for one.  */
extern void gfx_source_wake (struct gfx_source *s);

/* Return true if the GPU draws all visible frames but tooltips, so that none
   shows the pixels of a canvas with a source.  */
extern bool gfx_all_frames_p (void);

/* Find the canvases with a source in F, whose overlays are C.  For the
   main thread, with the compositor lock held.  */
extern void gfx_place_canvases (struct gfx_comp *c, struct frame *f);

/* C shows no canvas any more.  The compositor lock is held.  */
extern void gfx_forget_canvases (struct gfx_comp *c);

/* With the compositor lock held.  */

/* Return whether a canvas in C has a picture that is not shown yet.  */
extern bool gfx_canvas_changed_p (struct gfx_comp *c);

/* Return until when the canvases in C are to be looked at.  */
extern double gfx_canvas_active (struct gfx_comp *c);

/* Return the newest picture for PLACE, or NULL if there is none.  Its
   pixels stay as they are until gfx_canvas_release.  */
extern struct gfx_canvas_picture *gfx_canvas_take (struct gfx_canvas_place *place,
						   double now);
extern void gfx_canvas_release (struct gfx_canvas_picture *p);

/* In image.c.  */
struct image;
extern struct gfx_source *canvas_image_source (struct image *img);
extern bool canvas_set_source (Lisp_Object spec, struct gfx_source *s);

#endif /* EMACS_GFXCANVAS_H */
