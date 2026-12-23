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

#include <config.h>

#ifdef HAVE_GFX_GL

#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "lisp.h"
#include "blockinput.h"
#include "coding.h"
#include "dispextern.h"
#include "frame.h"
#include "systhread.h"
#include "systime.h"

#include "gfxcomp.h"
#include "gfxdrv.h"
#include "gfxvideo.h"


/* The library, which is loaded when the first video is opened.  What is
   declared here is the part of version 2 of its interface that is used,
   see the files client.h, render.h and render_gl.h of mpv.  */

enum mpv_format
{
  MPV_FORMAT_FLAG = 3,
  MPV_FORMAT_INT64 = 4,
  MPV_FORMAT_DOUBLE = 5,
};

enum mpv_event_id
{
  MPV_EVENT_NONE = 0,
  MPV_EVENT_SET_PROPERTY_REPLY = 4,
  MPV_EVENT_COMMAND_REPLY = 5,
  MPV_EVENT_END_FILE = 7,
  MPV_EVENT_PLAYBACK_RESTART = 21,
  MPV_EVENT_PROPERTY_CHANGE = 22,
};

struct mpv_event
{
  int event_id, error;
  uint64_t reply_userdata;
  void *data;
};

struct mpv_event_property
{
  const char *name;
  int format;
  void *data;
};

enum { MPV_END_FILE_REASON_ERROR = 4 };

struct mpv_event_end_file
{
  int reason, error;
};

enum mpv_render_param_type
{
  MPV_RENDER_PARAM_API_TYPE = 1,
  MPV_RENDER_PARAM_OPENGL_INIT_PARAMS = 2,
  MPV_RENDER_PARAM_OPENGL_FBO = 3,
  MPV_RENDER_PARAM_SKIP_RENDERING = 13,
  MPV_RENDER_PARAM_DRM_DISPLAY_V2 = 16,
};

struct mpv_render_param
{
  int type;
  void *data;
};

struct mpv_opengl_init_params
{
  void *(*get_proc_address) (void *, const char *);
  void *get_proc_address_ctx;
};

struct mpv_opengl_fbo
{
  int fbo, w, h, internal_format;
};

struct mpv_opengl_drm_params_v2
{
  int fd, crtc_id, connector_id;
  void *atomic_request_ptr;
  int render_fd;
};

enum { MPV_RENDER_UPDATE_FRAME = 1 };

#define MPV_FUNCTIONS							\
  F (unsigned long, client_api_version, (void))				\
  F (const char *, error_string, (int))					\
  F (void *, create, (void))						\
  F (int, initialize, (void *))						\
  F (void, terminate_destroy, (void *))					\
  F (int, set_option_string, (void *, const char *, const char *))	\
  F (int, observe_property, (void *, uint64_t, const char *, int))	\
  F (int, set_property_async, (void *, uint64_t, const char *, int, void *)) \
  F (int, command_async, (void *, uint64_t, const char **))		\
  F (struct mpv_event *, wait_event, (void *, double))			\
  F (int, render_context_create,					\
     (void **, void *, struct mpv_render_param *))			\
  F (void, render_context_set_update_callback,				\
     (void *, void (*) (void *), void *))				\
  F (uint64_t, render_context_update, (void *))				\
  F (int, render_context_render, (void *, struct mpv_render_param *))	\
  F (void, render_context_free, (void *))

static struct
{
#define F(type, name, args) type (*name) args;
  MPV_FUNCTIONS
#undef F
} mpv;

/* Load the library if that was not done.  Return false if it is not
   there.  */
static bool
video_load_library (void)
{
  static bool loaded;
  if (loaded)
    return true;

  void *library = dlopen ("libmpv.so.2", RTLD_NOW | RTLD_LOCAL);
  if (!library)
    return false;

  loaded = true;
#define F(type, name, args)				\
  mpv.name = (type (*) args) dlsym (library, "mpv_" #name);	\
  loaded &= mpv.name != NULL;
  MPV_FUNCTIONS
#undef F
  loaded = loaded && mpv.client_api_version () >> 16 == 2;
  if (!loaded)
    dlclose (library);
  return loaded;
}


/* The videos.  */

/* One picture is shown and another one drawn.  The present of a third one
   may not have ended.  */
enum { VIDEO_PICTURES = 4 };

/* What mpv tells about, or is asked for, in the background.  */
enum video_request
{
  VIDEO_LOAD = 1, VIDEO_PAUSE, VIDEO_SEEK, VIDEO_DURATION, VIDEO_POSITION,
  VIDEO_WIDTH, VIDEO_HEIGHT, VIDEO_ROTATION, VIDEO_RATE, VIDEO_OTHER
};

struct gfx_video
{
  struct gfx_video *next;
  const struct gfx_video_driver *drv;

  /* The player.  The thread of the video loads the file, and destroys the
     player after the video was closed.  Everything else is up to the
     thread that runs Lisp.  */
  void *mpv;

  /* What it plays.  */
  char *file;

  /* What the player has told, and the video's size and times, which are
     negative as long as they are not known.  */
  bool mpv_paused;
  double duration, position;
  double rate;			/* pictures per second, or 0 */
  int64_t width, height, rotation;
  const char *error;

  /* What the player was asked for, and how many answers it owes.  */
  bool paused;
  int pause_requests;
  double seek_position;		/* negative if it does not seek */
  int seek_requests;

  /* The rest is guarded by the compositor lock.  */

  /* The frame of the video, or NULL if it was closed.  */
  struct gfx_comp *comp;

  /* The place of the video in the frame, and the part of the frame that
     it can cover, which is empty for all of it.  */
  struct gfx_rect place, clip;

  /* The size of the pictures to draw, in device pixels, or 0 while
     nothing of the video is visible.  */
  int picture_width, picture_height;

  /* Whether the player may have a new picture, and whether to draw the
     last one again.  */
  bool update, redraw;

  /* Whether there was a picture.  */
  bool started;

  /* The picture to show, or -1.  */
  int shown;
  struct gfx_picture pictures[VIDEO_PICTURES];

  /* The context that draws them, and the GPU that decodes them, which mpv
     may look at until the thread ends.  */
  void *context;
  struct mpv_opengl_drm_params_v2 device;

  /* Why there are no pictures, or NULL.  */
  const char *context_error;
};

/* The videos whose threads run.  Guarded by the compositor lock.  */
static struct gfx_video *videos;

/* Signaled with the compositor lock held when a thread of a video has
   something to do, and when it ends.  */
static pthread_cond_t video_cond = PTHREAD_COND_INITIALIZER;

/* The callback of mpv for the video DATA.  Nothing calls mpv with the
   compositor lock held.  */
static void
video_update (void *data)
{
  struct gfx_video *v = data;
  gfx_comp_lock ();
  v->update = true;
  pthread_cond_broadcast (&video_cond);
  gfx_comp_unlock ();
}

/* This takes the place of glFenceSync.  mpv 0.40 and 0.41 create a fence
   for every picture and do not delete it before the video is closed.  */
static void *
video_no_fence (unsigned int condition, unsigned int flags)
{
  return NULL;
}

/* Return the OpenGL function NAME for the video DATA.  */
static void *
video_get_proc_address (void *data, const char *name)
{
  struct gfx_video *v = data;
  return (strcmp (name, "glFenceSync") == 0
	  ? (void *) video_no_fence : v->drv->get_proc_address (name));
}

/* Return a new rendering context for V, whose OpenGL context is
   current, or NULL.  */
static void *
video_new_renderer (struct gfx_video *v)
{
  int fd = v->drv->open_device ();
  v->device = (struct mpv_opengl_drm_params_v2)
    { .fd = -1, .crtc_id = -1, .connector_id = -1, .render_fd = fd };
  struct mpv_opengl_init_params init
    = { .get_proc_address = video_get_proc_address,
	.get_proc_address_ctx = v };
  struct mpv_render_param params[] =
    {
      { MPV_RENDER_PARAM_API_TYPE, (void *) "opengl" },
      { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &init },
      { fd < 0 ? 0 : MPV_RENDER_PARAM_DRM_DISPLAY_V2, &v->device },
      { 0 }
    };
  void *renderer;
  return (mpv.render_context_create (&renderer, v->mpv, params) < 0
	  ? NULL : renderer);
}

/* Draw the pictures of V with RENDERER until V is closed.  The compositor
   lock is held.  */
static void
video_draw_pictures (struct gfx_video *v, void *renderer)
{
  while (v->comp)
    {
      int next = 0;
      while (next < VIDEO_PICTURES
	     && (next == v->shown || v->pictures[next].users > 0))
	next++;
      if (!(v->update || v->redraw) || next == VIDEO_PICTURES)
	{
	  pthread_cond_wait (&video_cond, &gfx_comp_mutex);
	  continue;
	}
      struct gfx_picture *p = v->pictures + next;
      int width = v->picture_width, height = v->picture_height;
      bool redraw = v->redraw && v->started && width > 0;
      v->update = v->redraw = false;
      gfx_comp_unlock ();

      bool new = (mpv.render_context_update (renderer)
		  & MPV_RENDER_UPDATE_FRAME);
      bool drawn = false;
      if (new || redraw)
	{
	  bool ready = (width > 0
			&& v->drv->prepare_picture (p, width, height));
	  int skip = !ready;
	  struct mpv_opengl_fbo fbo = { p->fbo, width, height };
	  struct mpv_render_param params[] =
	    {
	      { MPV_RENDER_PARAM_SKIP_RENDERING, &skip },
	      { MPV_RENDER_PARAM_OPENGL_FBO, &fbo },
	      { 0 }
	    };
	  /* This waits until it is time to show the picture.  */
	  drawn = mpv.render_context_render (renderer, params) >= 0 && ready;
	  if (drawn)
	    v->drv->finish_picture (p);
	}

      gfx_comp_lock ();
      v->started |= new;
      if (drawn || new)
	v->shown = drawn ? next : -1;
      if (drawn && v->comp)
	{
	  v->comp->video_changed = true;
	  v->drv->wake ();
	}
    }
}

/* The thread of the video ARG.  */
static void *
video_run (void *arg)
{
  struct gfx_video *v = arg;
  sys_thread_set_name ("gpu-video");

  bool current = v->drv->enter (v->context);
  void *renderer = current ? video_new_renderer (v) : NULL;
  if (renderer)
    {
      mpv.render_context_set_update_callback (renderer, video_update, v);
      /* A file that is loaded without a rendering context shows no
	 pictures.  */
      mpv.command_async (v->mpv, VIDEO_LOAD,
			 (const char *[]) { "loadfile", v->file, NULL });
    }

  gfx_comp_lock ();
  if (renderer)
    video_draw_pictures (v, renderer);
  else
    {
      v->context_error = "Cannot draw videos with OpenGL";
      while (v->comp)
	pthread_cond_wait (&video_cond, &gfx_comp_mutex);
    }
  gfx_comp_unlock ();

  if (renderer)
    mpv.render_context_free (renderer);

  gfx_comp_lock ();
  for (int i = 0; i < VIDEO_PICTURES; i++)
    while (v->pictures[i].users > 0)
      pthread_cond_wait (&video_cond, &gfx_comp_mutex);
  gfx_comp_unlock ();
  if (current)
    for (int i = 0; i < VIDEO_PICTURES; i++)
      v->drv->free_picture (v->pictures + i);
  v->drv->leave (v->context);
  mpv.terminate_destroy (v->mpv);
  if (v->device.render_fd >= 0)
    close (v->device.render_fd);

  gfx_comp_lock ();
  struct gfx_video **p = &videos;
  while (*p != v)
    p = &(*p)->next;
  *p = v->next;
  pthread_cond_broadcast (&video_cond);
  gfx_comp_unlock ();
  free (v->file);
  free (v);
  return NULL;
}

/* Remove V, which has a frame, from its frame.  The compositor lock is
   held.  */
static void
video_detach (struct gfx_video *v)
{
  v->comp->video = NULL;
  v->comp->video_changed = true;
  v->comp = NULL;
  v->drv->wake ();
  pthread_cond_broadcast (&video_cond);
}

bool
gfx_video_close (struct gfx_comp *c)
{
  if (!c->video)
    return false;
  gfx_comp_lock ();
  video_detach (c->video);
  gfx_comp_unlock ();
  return true;
}

bool
gfx_video_close_all (double secs)
{
  struct timespec end = timespec_add (current_timespec (),
				      dtotimespec (min (secs, 1e6)));
  gfx_comp_lock ();
  for (struct gfx_video *v = videos; v; v = v->next)
    if (v->comp)
      video_detach (v);
  while (videos && !pthread_cond_timedwait (&video_cond, &gfx_comp_mutex,
					    &end))
    ;
  bool ended = !videos;
  gfx_comp_unlock ();
  return ended;
}

/* Set the options of the new player PLAYER and start it.  Return false if
   that fails.  */
static bool
video_start_player (void *player, bool loop)
{
  /* mpv does not read its configuration files here.  Older versions do not
     know all of these options.  */
  static const char *const options[][2] =
    {
      { "vo", "libmpv" },
      /* If none of these works, there is no sound.  SDL, which mpv would
	 try next, crashes if two threads initialize it.  */
      { "ao", "pipewire,pulse,alsa,jack,sndio,oss" },
      { "hwdec", "auto-safe" },
      { "keepaspect", "no" },
      { "keep-open", "yes" },
      { "osd-level", "0" },
      { "audio-client-name", "GNU Emacs" },
      { "ytdl", "no" },
      { "load-scripts", "no" },
      { "load-auto-profiles", "no" },
      { "load-commands", "no" },
      { "load-console", "no" },
      { "load-context-menu", "no" },
      { "load-positioning", "no" },
      { "load-select", "no" },
      { "load-stats-overlay", "no" },
    };
  for (int i = 0; i < countof (options); i++)
    mpv.set_option_string (player, options[i][0], options[i][1]);
  if (loop)
    mpv.set_option_string (player, "loop-file", "inf");
  if (mpv.initialize (player) < 0)
    return false;

  mpv.observe_property (player, VIDEO_PAUSE, "pause", MPV_FORMAT_FLAG);
  mpv.observe_property (player, VIDEO_DURATION, "duration", MPV_FORMAT_DOUBLE);
  mpv.observe_property (player, VIDEO_POSITION, "time-pos", MPV_FORMAT_DOUBLE);
  mpv.observe_property (player, VIDEO_WIDTH, "dwidth", MPV_FORMAT_INT64);
  mpv.observe_property (player, VIDEO_HEIGHT, "dheight", MPV_FORMAT_INT64);
  mpv.observe_property (player, VIDEO_ROTATION, "video-out-params/rotate",
			MPV_FORMAT_INT64);
  mpv.observe_property (player, VIDEO_RATE, "container-fps",
			MPV_FORMAT_DOUBLE);
  return true;
}

/* Play FILE, a file name or URL, in the frame of C at PLACE, again and
   again if LOOP.  */
static bool
video_open (struct gfx_comp *c, const char *file, struct gfx_rect place,
	    bool loop)
{
  struct gfx_video *v = calloc (1, sizeof *v);
  char *copy = strdup (file);
  if (!v || !copy)
    memory_full (sizeof *v);
  v->drv = gfx_drv->video;
  v->file = copy;
  v->device.render_fd = -1;
  v->duration = v->position = v->seek_position = -1;
  v->comp = c;
  v->place = place;
  v->shown = -1;

  /* The threads of mpv inherit the signal mask.  Signals are for the
     threads of Emacs, except those that report a crash.  */
  sigset_t blocked, old;
  sigfillset (&blocked);
  sigdelset (&blocked, SIGABRT);
  sigdelset (&blocked, SIGBUS);
  sigdelset (&blocked, SIGFPE);
  sigdelset (&blocked, SIGILL);
  sigdelset (&blocked, SIGSEGV);
  pthread_sigmask (SIG_SETMASK, &blocked, &old);

  v->mpv = mpv.create ();
  bool ok = v->mpv && video_start_player (v->mpv, loop);
  if (ok)
    {
      v->context = v->drv->new_context ();
      ok = v->context != NULL;
    }
  if (ok)
    {
      gfx_comp_lock ();
      v->next = videos;
      videos = v;
      c->video = v;
      c->video_changed = true;

      pthread_attr_t attr;
      pthread_attr_init (&attr);
      pthread_attr_setdetachstate (&attr, PTHREAD_CREATE_DETACHED);
      /* The compilers of OpenGL drivers need more than some systems
	 give.  */
      pthread_attr_setstacksize (&attr, 8 << 20);
      pthread_t thread;
      ok = pthread_create (&thread, &attr, video_run, v) == 0;
      pthread_attr_destroy (&attr);
      if (ok)
	v->drv->wake ();
      else
	{
	  videos = v->next;
	  c->video = NULL;
	}
      gfx_comp_unlock ();
    }
  pthread_sigmask (SIG_SETMASK, &old, NULL);

  if (!ok)
    {
      if (v->context)
	v->drv->leave (v->context);
      if (v->mpv)
	mpv.terminate_destroy (v->mpv);
      free (v->file);
      free (v);
    }
  return ok;
}

/* Take note of what mpv has told about V since the last call.  */
static void
video_handle_events (struct gfx_video *v)
{
  for (;;)
    {
      struct mpv_event *e = mpv.wait_event (v->mpv, 0);
      switch (e->event_id)
	{
	case MPV_EVENT_NONE:
	  return;

	case MPV_EVENT_PROPERTY_CHANGE:
	  {
	    struct mpv_event_property *p = e->data;
	    bool known = p->format != 0;
	    switch (e->reply_userdata)
	      {
	      case VIDEO_PAUSE:
		v->mpv_paused = known && *(int *) p->data;
		break;
	      case VIDEO_DURATION:
		v->duration = known ? *(double *) p->data : -1;
		break;
	      case VIDEO_POSITION:
		v->position = known ? *(double *) p->data : -1;
		break;
	      case VIDEO_WIDTH:
		v->width = known ? *(int64_t *) p->data : 0;
		break;
	      case VIDEO_HEIGHT:
		v->height = known ? *(int64_t *) p->data : 0;
		break;
	      case VIDEO_ROTATION:
		v->rotation = known ? *(int64_t *) p->data : 0;
		break;
	      case VIDEO_RATE:
		v->rate = known ? *(double *) p->data : 0;
		break;
	      }
	  }
	  break;

	case MPV_EVENT_SET_PROPERTY_REPLY:
	  if (e->reply_userdata == VIDEO_PAUSE)
	    v->pause_requests--;
	  break;

	case MPV_EVENT_COMMAND_REPLY:
	  if (e->reply_userdata == VIDEO_SEEK)
	    {
	      v->seek_requests--;
	      if (e->error < 0 && v->seek_requests == 0)
		v->seek_position = -1;
	    }
	  break;

	case MPV_EVENT_PLAYBACK_RESTART:
	  if (v->seek_requests == 0)
	    v->seek_position = -1;
	  break;

	case MPV_EVENT_END_FILE:
	  {
	    struct mpv_event_end_file *end = e->data;
	    if (end->reason == MPV_END_FILE_REASON_ERROR)
	      v->error = mpv.error_string (end->error);
	  }
	  break;
	}
    }
}

static void
video_set (struct gfx_video *v, enum video_request request, const char *name,
	   enum mpv_format format, void *value)
{
  mpv.set_property_async (v->mpv, request, name, format, value);
}

static void
video_pause (struct gfx_video *v, bool paused)
{
  v->paused = paused;
  v->pause_requests++;
  video_set (v, VIDEO_PAUSE, "pause", MPV_FORMAT_FLAG, &(int) { paused });
}

static void
video_seek (struct gfx_video *v, double secs)
{
  if (v->duration >= 0)
    secs = min (secs, v->duration);
  v->seek_position = max (0, secs);
  v->seek_requests++;
  char target[FLOAT_TO_STRING_BUFSIZE];
  float_to_string (target, v->seek_position);
  mpv.command_async (v->mpv, VIDEO_SEEK,
		     (const char *[]) { "seek", target, "absolute+exact",
					NULL });
}

/* Return where V is, or is going to be, or a negative number.  */
static double
video_position (struct gfx_video *v)
{
  return v->seek_position >= 0 ? v->seek_position : v->position;
}

/* Pause V and move it by COUNT pictures.  Return false if that is not
   possible yet.  */
static bool
video_step (struct gfx_video *v, int count)
{
  double position = video_position (v);
  if (position < 0)
    return false;
  video_pause (v, true);
  gfx_comp_lock ();
  bool started = v->started;
  gfx_comp_unlock ();
  /* mpv can crash if one of these comes before the first picture.  It
     takes several steps back as one, and plays several steps forward at
     normal speed.  */
  if (started && (count == 1 || count == -1))
    mpv.command_async (v->mpv, VIDEO_OTHER,
		       (const char *[]) { (count > 0 ? "frame-step"
					   : "frame-back-step"), NULL });
  else
    video_seek (v, position + count / (v->rate > 0 ? v->rate : 25));
  return true;
}


/* For the compositor thread.  */

/* Return the common part of A and B.  */
static struct gfx_rect
video_intersect (struct gfx_rect a, struct gfx_rect b)
{
  int x = max (a.x, b.x), y = max (a.y, b.y);
  return (struct gfx_rect) {
    x, y, max (0, min (a.x + a.width, b.x + b.width) - x),
    max (0, min (a.y + a.height, b.y + b.height) - y)
  };
}

/* Return the part of the frame of V that V covers.  */
static struct gfx_rect
video_visible (struct gfx_video *v)
{
  struct gfx_rect frame = { 0, 0, v->comp->scene.width,
			    v->comp->scene.height };
  struct gfx_rect r = video_intersect (v->place, frame);
  if (v->clip.width > 0 && v->clip.height > 0)
    r = video_intersect (r, v->clip);
  return r;
}

bool
gfx_video_place (struct gfx_comp *c, struct gfx_rect *place,
		 struct gfx_rect *visible)
{
  struct gfx_video *v = c->video;
  if (!v || v->shown < 0)
    return false;
  *place = v->place;
  *visible = video_visible (v);
  return visible->width > 0 && visible->height > 0;
}

struct gfx_picture *
gfx_video_take (struct gfx_comp *c, double scale)
{
  struct gfx_video *v = c->video;
  if (!v)
    return NULL;

  struct gfx_rect visible = video_visible (v);
  int width = 0, height = 0;
  if (visible.width > 0 && visible.height > 0)
    {
      width = max (1, lrint (v->place.width * scale));
      height = max (1, lrint (v->place.height * scale));
    }
  if (width != v->picture_width || height != v->picture_height)
    {
      v->picture_width = width;
      v->picture_height = height;
      v->redraw = true;
      pthread_cond_broadcast (&video_cond);
    }
  if (width == 0 || v->shown < 0)
    return NULL;
  struct gfx_picture *p = v->pictures + v->shown;
  p->users++;
  return p;
}

void
gfx_video_release (struct gfx_picture *p)
{
  p->users--;
  pthread_cond_broadcast (&video_cond);
}


/* The primitives.  */

/* Return the video of FRAME, nil being the selected one, after taking note
   of what mpv has told about it, or NULL if it has none.  */
static struct gfx_video *
frame_video (Lisp_Object frame)
{
  struct gfx_comp *c = gfx_frame_comp (decode_live_frame (frame));
  struct gfx_video *v = c ? c->video : NULL;
  if (v)
    video_handle_events (v);
  return v;
}

DEFUN ("gpu-video-available-p", Fgpu_video_available_p,
       Sgpu_video_available_p, 0, 0, 0,
       doc: /* Return t if videos can be played.
That needs the library libmpv of the media player mpv, which this function
loads.  */)
  (void)
{
  return video_load_library () ? Qt : Qnil;
}

DEFUN ("gpu-video-open", Fgpu_video_open, Sgpu_video_open, 5, 7, 0,
       doc: /* Play the video FILE over FRAME at X, Y sized WIDTH x HEIGHT pixels.
X and Y are the position of the video's top left corner in FRAME.  FILE is
a file name or a URL that begins with "http://" or "https://".  Redisplay
goes on below the video.  If LOOP is non-nil, playback starts over at the
end.  FRAME defaults to the selected frame.  A frame has one video:
opening another one replaces it.

Return t on success, and nil if FILE is not readable or FRAME does not
draw with the GPU.  Whether FILE is a video turns out later, see
`gpu-video-error'.  Signal an error if videos cannot be played, see
`gpu-video-available-p'.  */)
  (Lisp_Object file, Lisp_Object x, Lisp_Object y, Lisp_Object width,
   Lisp_Object height, Lisp_Object loop, Lisp_Object frame)
{
  struct frame *f = decode_live_frame (frame);
  CHECK_STRING (file);
  struct gfx_rect place
    = { check_integer_range (x, INT_MIN / 2, INT_MAX / 2),
	check_integer_range (y, INT_MIN / 2, INT_MAX / 2),
	check_integer_range (width, 0, INT_MAX / 2),
	check_integer_range (height, 0, INT_MAX / 2) };
  if (!video_load_library ())
    error ("Playing videos needs libmpv, the library of the player mpv");

  bool url = (!strncmp (SSDATA (file), "https://", 8)
	      || !strncmp (SSDATA (file), "http://", 7));
  if (!url)
    file = ENCODE_FILE (Fexpand_file_name (file, Qnil));
  struct gfx_comp *c = gfx_frame_comp (f);
  if (!c)
    return Qnil;
  block_input ();
  gfx_video_close (c);
  bool ok = ((url || faccessat (AT_FDCWD, SSDATA (file), R_OK, AT_EACCESS) == 0)
	     && video_open (c, SSDATA (file), place, !NILP (loop)));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-close", Fgpu_video_close, Sgpu_video_close, 0, 1, 0,
       doc: /* Stop and remove the video on FRAME.
FRAME defaults to the selected frame.  Return t if there was a video.  */)
  (Lisp_Object frame)
{
  struct gfx_comp *c = gfx_frame_comp (decode_live_frame (frame));
  return c && gfx_video_close (c) ? Qt : Qnil;
}

DEFUN ("gpu-video-error", Fgpu_video_error, Sgpu_video_error, 0, 1, 0,
       doc: /* Return why the video on FRAME cannot be played, a string.
Return nil if there is no video, or no error so far.  FRAME defaults to the
selected frame.  */)
  (Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  gfx_comp_lock ();
  const char *error = v->context_error;
  gfx_comp_unlock ();
  if (!error)
    error = v->error;
  return error ? build_string (error) : Qnil;
}

DEFUN ("gpu-video-pause", Fgpu_video_pause, Sgpu_video_pause, 1, 2, 0,
       doc: /* Pause the video on FRAME if PAUSED is non-nil, else resume it.
FRAME defaults to the selected frame.  Return t if there is a video.  */)
  (Lisp_Object paused, Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  video_pause (v, !NILP (paused));
  return Qt;
}

DEFUN ("gpu-video-move", Fgpu_video_move, Sgpu_video_move, 4, 6, 0,
       doc: /* Move the video on FRAME to X, Y and resize it to WIDTH x HEIGHT.
These are pixels, from the top left corner of FRAME.  CLIP is a list (LEFT
TOP RIGHT BOTTOM), also in pixels of FRAME, of the area outside of which
the video is not shown, or nil to show all of it.  FRAME defaults to the
selected frame.  Return t if there is a video.  */)
  (Lisp_Object x, Lisp_Object y, Lisp_Object width, Lisp_Object height,
   Lisp_Object clip, Lisp_Object frame)
{
  struct gfx_rect place
    = { check_integer_range (x, INT_MIN / 2, INT_MAX / 2),
	check_integer_range (y, INT_MIN / 2, INT_MAX / 2),
	check_integer_range (width, 0, INT_MAX / 2),
	check_integer_range (height, 0, INT_MAX / 2) };
  struct gfx_rect area = { 0 };
  if (!NILP (clip))
    {
      int edges[4];
      for (int i = 0; i < 4; i++, clip = XCDR (clip))
	{
	  CHECK_CONS (clip);
	  edges[i] = check_integer_range (XCAR (clip), INT_MIN / 2,
					  INT_MAX / 2);
	}
      area = (struct gfx_rect) { edges[0], edges[1], edges[2] - edges[0],
				 edges[3] - edges[1] };
    }
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  if (memcmp (&place, &v->place, sizeof place)
      || memcmp (&area, &v->clip, sizeof area))
    {
      gfx_comp_lock ();
      v->place = place;
      v->clip = area;
      v->comp->video_changed = true;
      v->drv->wake ();
      gfx_comp_unlock ();
    }
  return Qt;
}

DEFUN ("gpu-video-duration", Fgpu_video_duration, Sgpu_video_duration, 0, 1, 0,
       doc: /* Return the duration of the video on FRAME in seconds.
Return nil if there is no video or its duration is not known (yet).  FRAME
defaults to the selected frame.  */)
  (Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  return v && v->duration >= 0 ? make_float (v->duration) : Qnil;
}

DEFUN ("gpu-video-position", Fgpu_video_position, Sgpu_video_position, 0, 1, 0,
       doc: /* Return the playback position of the video on FRAME in seconds.
Return nil if there is no video or its position is not known (yet).  FRAME
defaults to the selected frame.  */)
  (Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  double position = v ? video_position (v) : -1;
  return position >= 0 ? make_float (position) : Qnil;
}

DEFUN ("gpu-video-seek", Fgpu_video_seek, Sgpu_video_seek, 1, 2, 0,
       doc: /* Continue the video on FRAME at SECONDS after its beginning.
The picture there is shown also if the video is paused.  FRAME defaults to
the selected frame.  Return t, or nil if there is no video or it is not
loaded yet.  */)
  (Lisp_Object seconds, Lisp_Object frame)
{
  CHECK_NUMBER (seconds);
  struct gfx_video *v = frame_video (frame);
  if (!v || video_position (v) < 0)
    return Qnil;
  video_seek (v, XFLOATINT (seconds));
  return Qt;
}

DEFUN ("gpu-video-playing-p", Fgpu_video_playing_p, Sgpu_video_playing_p,
       0, 1, 0,
       doc: /* Return t if the video on FRAME is playing.
Return nil if it is paused or there is no video.  FRAME defaults to the
selected frame.  */)
  (Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  /* mpv pauses by itself at the end, and plays to step forward.  */
  return (v && !v->error && !v->paused
	  && (v->pause_requests > 0 || !v->mpv_paused)
	  ? Qt : Qnil);
}

DEFUN ("gpu-video-size", Fgpu_video_size, Sgpu_video_size, 0, 1, 0,
       doc: /* Return the natural size of the video on FRAME.
The value is a cons (WIDTH . HEIGHT) in pixels, or nil if there is no video
or its size is not known (yet).  FRAME defaults to the selected frame.  */)
  (Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  if (!v || v->width <= 0 || v->height <= 0)
    return Qnil;
  Lisp_Object width = make_int (v->width), height = make_int (v->height);
  return (v->rotation % 180 == 0
	  ? Fcons (width, height) : Fcons (height, width));
}

DEFUN ("gpu-video-set-speed", Fgpu_video_set_speed, Sgpu_video_set_speed,
       1, 2, 0,
       doc: /* Play the video on FRAME at RATE times its normal speed.
RATE is a number from 1/32 to 32.  FRAME defaults to the selected frame.
Return t if there is a video.  */)
  (Lisp_Object rate, Lisp_Object frame)
{
  CHECK_NUMBER (rate);
  double speed = XFLOATINT (rate);
  if (!(speed >= 1.0 / 32 && speed <= 32))
    args_out_of_range_3 (rate, make_float (1.0 / 32), make_fixnum (32));
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  video_set (v, VIDEO_OTHER, "speed", MPV_FORMAT_DOUBLE, &speed);
  return Qt;
}

DEFUN ("gpu-video-set-volume", Fgpu_video_set_volume, Sgpu_video_set_volume,
       1, 2, 0,
       doc: /* Set the volume of the video on FRAME to VOLUME.
VOLUME is a number from 0.0, silent, to 1.0.  FRAME defaults to the selected
frame.  Return t if there is a video.  */)
  (Lisp_Object volume, Lisp_Object frame)
{
  CHECK_NUMBER (volume);
  double percent = 100 * XFLOATINT (volume);
  if (!(percent >= 0 && percent <= 100))
    args_out_of_range_3 (volume, make_fixnum (0), make_fixnum (1));
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  video_set (v, VIDEO_OTHER, "volume", MPV_FORMAT_DOUBLE, &percent);
  return Qt;
}

DEFUN ("gpu-video-mute", Fgpu_video_mute, Sgpu_video_mute, 1, 2, 0,
       doc: /* Mute the video on FRAME if MUTED is non-nil, else unmute it.
FRAME defaults to the selected frame.  Return t if there is a video.  */)
  (Lisp_Object muted, Lisp_Object frame)
{
  struct gfx_video *v = frame_video (frame);
  if (!v)
    return Qnil;
  video_set (v, VIDEO_OTHER, "mute", MPV_FORMAT_FLAG,
	     &(int) { !NILP (muted) });
  return Qt;
}

DEFUN ("gpu-video-step", Fgpu_video_step, Sgpu_video_step, 1, 2, 0,
       doc: /* Pause the video on FRAME and move it N pictures forward.
If N is negative, move it backward.  FRAME defaults to the selected frame.
Return t, or nil if there is no video, it is not loaded yet or N is 0.  */)
  (Lisp_Object n, Lisp_Object frame)
{
  int count = check_integer_range (n, -1000, 1000);
  struct gfx_video *v = frame_video (frame);
  return v && count != 0 && video_step (v, count) ? Qt : Qnil;
}

void
syms_of_gfxvideo (void)
{
  defsubr (&Sgpu_video_available_p);
  defsubr (&Sgpu_video_open);
  defsubr (&Sgpu_video_close);
  defsubr (&Sgpu_video_error);
  defsubr (&Sgpu_video_pause);
  defsubr (&Sgpu_video_move);
  defsubr (&Sgpu_video_duration);
  defsubr (&Sgpu_video_position);
  defsubr (&Sgpu_video_seek);
  defsubr (&Sgpu_video_playing_p);
  defsubr (&Sgpu_video_size);
  defsubr (&Sgpu_video_set_speed);
  defsubr (&Sgpu_video_set_volume);
  defsubr (&Sgpu_video_mute);
  defsubr (&Sgpu_video_step);
}

#endif /* HAVE_GFX_GL */
