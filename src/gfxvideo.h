/* Videos in frames that draw with the OpenGL driver.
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

#ifndef EMACS_GFXVIDEO_H
#define EMACS_GFXVIDEO_H

#include <stdbool.h>

struct gfx_comp;

/* A frame can show one video.  libmpv plays it.  A thread per video
   draws the pictures with OpenGL, in a context of its own, and the
   compositor thread puts the newest one below the other overlays.  */

struct gfx_picture
{
  /* The names of a framebuffer object and of its texture in the context
     of the video.  The first row is the top one.  */
  unsigned int fbo, texture;
  int width, height;

  /* What the compositor thread draws the picture from, and what tells when
     the GPU has finished with that, or NULL.  They belong to the
     driver.  */
  void *image, *fence;

  /* How many presents use the picture.  Guarded by the compositor
     lock.  */
  int users;
};

/* What a driver provides.  */
struct gfx_video_driver
{
  /* Return a new OpenGL context, or NULL.  */
  void *(*new_context) (void);

  /* The thread of the video calls what follows.  The main thread calls
     'wake' as well, and 'leave' if that thread does not start.  */

  /* Make CONTEXT current.  */
  bool (*enter) (void *context);

  /* CONTEXT, which is current, is not needed any more.  */
  void (*leave) (void *context);

  /* Return the address of the OpenGL function NAME.  */
  void *(*get_proc_address) (const char *name);

  /* Return a file descriptor for the GPU that can decode videos, or -1.  */
  int (*open_device) (void);

  /* Make P, which no present uses, a framebuffer of WIDTH x HEIGHT
     pixels.  Return false if that is not possible.  */
  bool (*prepare_picture) (struct gfx_picture *p, int width, int height);

  /* Wait until the GPU has finished drawing P.  */
  void (*finish_picture) (struct gfx_picture *p);

  void (*free_picture) (struct gfx_picture *p);

  /* Have the compositor thread look at its frames.  The compositor lock
     is held.  */
  void (*wake) (void);
};

/* Remove the video of C, if there is one.  Return whether there was.  */
extern bool gfx_video_close (struct gfx_comp *c);

/* Remove all videos, and wait up to SECS seconds until their threads have
   ended.  Return false if one has not.  */
extern bool gfx_video_close_all (double secs);

/* For the compositor thread, with the compositor lock held.  */

/* Return the picture that the present of C which is being made shows, or
   NULL if it has none.  C's frame has SCALE device pixels per pixel.  The
   picture stays as it is until gfx_video_release.  */
extern struct gfx_picture *gfx_video_take (struct gfx_comp *c, double scale);
extern void gfx_video_release (struct gfx_picture *p);

/* If C shows a picture of a video, set PLACE to the position and the size
   of the whole picture and VISIBLE to the part of it to show, and return
   true.  */
struct gfx_rect;
extern bool gfx_video_place (struct gfx_comp *c, struct gfx_rect *place,
			     struct gfx_rect *visible);

extern void syms_of_gfxvideo (void);

#endif /* EMACS_GFXVIDEO_H */
