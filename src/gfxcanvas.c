/* Canvas images that the compositor thread draws.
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

#include <stdlib.h>

#include "lisp.h"
#include "dispextern.h"
#include "frame.h"
#include "window.h"
#include "blockinput.h"

#include "gfxcanvas.h"
#include "gfxdrv.h"

/* A source is looked at for this many seconds after its last picture.  */
static const double SOURCE_ACTIVE = 0.25;

/* The number of sources in use.  */
static int source_count;

struct gfx_source *
gfx_source_new (struct emacs_canvas_source *src)
{
  struct gfx_source *s = xzalloc (sizeof *s);
  s->src = src;
  s->refs = s->users = 1;
  gfx_comp_lock ();
  src->ref (src->data);
  source_count++;
  gfx_comp_unlock ();
  return s;
}

static void
source_unref (struct gfx_source *s)
{
  if (--s->refs > 0)
    return;
  if (s->driver_data)
    gfx_drv->free_source_memory (s->driver_data);
  s->src->unref (s->src->data);
  source_count--;
  free (s);
}

/* Drop the picture that S shows.  */
static void
source_drop_picture (struct gfx_source *s)
{
  struct gfx_canvas_picture *p = s->shown;
  s->shown = NULL;
  if (p)
    gfx_canvas_release (p);
}

/* S has one user less.  */
static void
source_leave (struct gfx_source *s)
{
  if (--s->users == 0)
    source_drop_picture (s);
  source_unref (s);
}

void
gfx_source_free (struct gfx_source *s)
{
  gfx_comp_lock ();
  source_leave (s);
  gfx_comp_unlock ();
}

void
gfx_source_wake (struct gfx_source *s)
{
  gfx_comp_lock ();
  s->active = gfx_drv->now () + SOURCE_ACTIVE;
  gfx_drv->wake ();
  gfx_comp_unlock ();
}

bool
gfx_all_frames_p (void)
{
  Lisp_Object tail, frame;
  FOR_EACH_FRAME (tail, frame)
    {
      struct frame *f = XFRAME (frame);
      if (FRAME_WINDOW_P (f) && !FRAME_TOOLTIP_P (f) && FRAME_VISIBLE_P (f)
	  && !gfx_frame_gpu_p (f))
	return false;
    }
  return true;
}

/* Remove the reference of PLACE to its source.  */
static void
place_clear (struct gfx_canvas_place *place)
{
  source_leave (place->source);
  place->source = NULL;
}

void
gfx_forget_canvases (struct gfx_comp *c)
{
  for (int i = 0; i < c->place_count; i++)
    place_clear (&c->places[i]);
  c->place_count = 0;
}

/* Set *PLACE to where GLYPH, an image in AREA of ROW in W, shows IMG.  X is
   the left edge of the glyph in the frame, and BOX that of the area.  The
   position is that of gfx_draw_glyph_string.  Return false if nothing of
   the image is visible.  */
static bool
place_glyph (struct gfx_canvas_place *place, struct window *w,
	     struct glyph_row *row, struct glyph *glyph, struct image *img,
	     int x, const struct gfx_rect *box)
{
  struct frame *f = WINDOW_XFRAME (w);
  struct face *face = FACE_FROM_ID_OR_NULL (f, glyph->face_id);
  struct glyph_slice slice = glyph->slice.img;
  int y = (WINDOW_TO_FRAME_PIXEL_Y (w, row->y) + row->ascent
	   + glyph->voffset - image_ascent (img, face, &slice));

  if (face && face->box != FACE_NO_BOX && glyph->left_box_line_p
      && slice.x == 0)
    x += max (face->box_vertical_line_width, 0);
  if (slice.x == 0)
    x += img->hmargin;
  if (slice.y == 0)
    y += img->vmargin;

  int left = max (x, box->x), top = max (y, box->y);
  int right = min (x + slice.width, box->x + box->width);
  int bottom = min (y + slice.height, box->y + box->height);
  if (left >= right || top >= bottom)
    return false;

  place->rect = (struct gfx_rect) { x - slice.x, y - slice.y,
				    img->width, img->height };
  place->clip = (struct gfx_rect) { left, top, right - left, bottom - top };
  return true;
}

/* Append the canvases with a source in W and the windows after it to the
   *COUNT ones in PLACES.  */
static void
place_windows (struct window *w, struct gfx_canvas_place *places, int *count)
{
  for (; w; w = NILP (w->next) ? NULL : XWINDOW (w->next))
    {
      if (WINDOWP (w->contents))
	{
	  place_windows (XWINDOW (w->contents), places, count);
	  continue;
	}
      if (!w->current_matrix)
	continue;

      struct frame *f = WINDOW_XFRAME (w);
      for (int area = LEFT_MARGIN_AREA; area < LAST_AREA; area++)
	{
	  struct gfx_rect box;
	  window_box (w, area, &box.x, &box.y, &box.width, &box.height);
	  for (int i = 0; i < w->current_matrix->nrows; i++)
	    {
	      struct glyph_row *row = w->current_matrix->rows + i;
	      if (!row->enabled_p || row->mode_line_p || row->tab_line_p)
		continue;
	      int x = box.x + (area == TEXT_AREA ? row->x : 0);
	      for (int j = 0; j < row->used[area]; j++)
		{
		  struct glyph *glyph = row->glyphs[area] + j;
		  if (glyph->type == IMAGE_GLYPH)
		    {
		      struct image *img = IMAGE_OPT_FROM_ID (f,
							     glyph->u.img_id);
		      struct gfx_source *s
			= img ? canvas_image_source (img) : NULL;
		      if (s && *count < GFX_PLACES_MAX
			  && place_glyph (&places[*count], w, row, glyph, img,
					  x, &box))
			places[(*count)++].source = s;
		    }
		  x += glyph->pixel_width;
		}
	    }
	}
    }
}

void
gfx_place_canvases (struct gfx_comp *c, struct frame *f)
{
  /* The matrices of a garbaged frame may be empty until redisplay has
     filled them.  */
  if ((source_count == 0 && c->place_count == 0) || FRAME_GARBAGED_P (f))
    return;

  struct gfx_canvas_place places[GFX_PLACES_MAX];
  int count = 0;
  place_windows (XWINDOW (f->root_window), places, &count);

  /* A picture that is on the screen stays there: with SHOWN 0 the next
     present, which is due, draws it again.  */
  for (int i = 0; i < count; i++)
    {
      places[i].source->refs++;
      places[i].source->users++;
      places[i].shown = 0;
    }
  gfx_forget_canvases (c);
  memcpy (c->places, places, count * sizeof *places);
  c->place_count = count;
}

bool
gfx_canvas_changed_p (struct gfx_comp *c)
{
  for (int i = 0; i < c->place_count; i++)
    {
      struct emacs_canvas_source *src = c->places[i].source->src;
      if (src->newest (src->data) != c->places[i].shown)
	return true;
    }
  return false;
}

double
gfx_canvas_active (struct gfx_comp *c)
{
  double active = 0;
  for (int i = 0; i < c->place_count; i++)
    active = max (active, c->places[i].source->active);
  return active;
}

struct gfx_canvas_picture *
gfx_canvas_take (struct gfx_canvas_place *place, double now)
{
  struct gfx_source *s = place->source;
  struct emacs_canvas_source *src = s->src;
  if (!s->shown || src->newest (src->data) != s->shown->picture.serial)
    {
      /* Not xmalloc, which is for the main thread.  */
      struct gfx_canvas_picture *p = malloc (sizeof *p);
      if (p && src->acquire (src->data, &p->picture))
	{
	  source_drop_picture (s);
	  p->source = s;
	  p->refs = 1;
	  s->refs++;
	  s->shown = p;
	  s->active = now + SOURCE_ACTIVE;
	}
      else
	free (p);
    }
  if (!s->shown)
    return NULL;
  place->shown = s->shown->picture.serial;
  s->shown->refs++;
  return s->shown;
}

void
gfx_canvas_release (struct gfx_canvas_picture *p)
{
  if (--p->refs > 0)
    return;
  struct gfx_source *s = p->source;
  s->src->release (s->src->data, p->picture.slot);
  free (p);
  source_unref (s);
}

#endif /* HAVE_MTL || HAVE_GFX_GL */
