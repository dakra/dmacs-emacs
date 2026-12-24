/* canvas-source.h --- Pictures of a canvas from outside of Emacs.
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

#ifndef EMACS_CANVAS_SOURCE_H
#define EMACS_CANVAS_SOURCE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* A source gives the pictures of a canvas image to the thread that puts
   the frames on the screen, without the Lisp thread: a video goes on
   while Emacs is busy.

   A dynamic module makes a struct emacs_canvas_source that stays where it
   is, wraps its address in a user-ptr and passes that to the primitive
   gpu-canvas-set-source.  Emacs calls the functions from any thread, one
   call at a time for a source.  They must return quickly, and must not use
   an emacs_env or wait for the Lisp thread.  */

struct emacs_canvas_picture
{
  /* Not 0, and another one for each picture.  */
  uint64_t serial;

  /* The top left pixel.  A pixel is a native-endian uint32_t 0xAARRGGBB,
     premultiplied, as in a canvas.  The pixels of the canvas are visible
     through a translucent picture.  */
  const void *pixels;
  int width, height;
  size_t stride;		/* bytes from a row to the next */

  /* For the source, which gets it back in RELEASE.  */
  uint32_t slot;
};

#define EMACS_CANVAS_SOURCE_MAGIC 0x63767331u	/* "cvs1" */

struct emacs_canvas_source
{
  uint32_t magic;		/* EMACS_CANVAS_SOURCE_MAGIC */
  uint32_t size;		/* sizeof (struct emacs_canvas_source) */
  void *data;			/* passed to the functions */

  /* The memory that all pictures are in, whole pages of it.  With Metal the
     GPU reads them from there, so their strides and their distances from
     MEMORY are multiples of 256.  */
  void *memory;
  size_t memory_size;

  /* Emacs begins and ends to use the source.  After the last UNREF it
     makes no call and reads no memory of it.  */
  void (*ref) (void *data);
  void (*unref) (void *data);

  /* Return the serial of the newest picture, 0 if there is none yet.  */
  uint64_t (*newest) (void *data);

  /* Store the newest picture in *PICTURE and return true, or return false
     if there is none.  Its pixels stay as they are until RELEASE is called
     with its slot.  Emacs holds one picture for as long as it shows it, and
     for a moment the one before.  */
  bool (*acquire) (void *data, struct emacs_canvas_picture *picture);
  void (*release) (void *data, uint32_t slot);
};

#endif /* EMACS_CANVAS_SOURCE_H */
