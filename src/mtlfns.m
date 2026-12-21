/* Lisp interface to the Metal GPU display backend.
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

#ifdef HAVE_MTL

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <CoreServices/CoreServices.h>

#include "lisp.h"
#include "frame.h"
#include "window.h"
#include "buffer.h"
#include "dispextern.h"
#include "keyboard.h"
#include "blockinput.h"
#include "termhooks.h"
#include "fontset.h"
#include "font.h"
#include "character.h"
#include "coding.h"
#include "macfont.h"
#include "nsterm.h"

#include "mtlterm.h"

/* Forward declaration for syms */
void syms_of_mtlfns (void);

DEFUN ("gpu-backend-p", Fmtl_backend_p, Smtl_backend_p, 0, 0, 0,
       doc: /* Return t if Metal GPU backend is available on this system.  */)
  (void)
{
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice ();
  return dev ? Qt : Qnil;
}

DEFUN ("gpu-frame-enabled-p", Fmtl_frame_enabled_p, Smtl_frame_enabled_p,
       0, 1, 0,
       doc: /* Return t if Metal GPU rendering is enabled on FRAME.
FRAME defaults to the selected frame.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  return mtl_get_frame_data (XFRAME (frame)) ? Qt : Qnil;
}

DEFUN ("gpu-device-name", Fmtl_device_name, Smtl_device_name, 0, 0, 0,
       doc: /* Return the Metal GPU device name as a string.  */)
  (void)
{
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice ();
  if (!dev) return Qnil;
  return build_string ([[dev name] UTF8String]);
}

DEFUN ("gpu-enable-for-frame", Fmtl_enable_for_frame, Smtl_enable_for_frame,
       1, 1, 0,
       doc: /* Add Metal GPU rendering to an existing Emacs frame FRAME.
Adds a CAMetalLayer sublayer on top of the NS EmacsView and registers
Metal hooks so redisplay uses the GPU.  Returns t on success.
FRAME must be a live graphical NS frame.  */)
  (Lisp_Object frame)
{
  CHECK_LIVE_FRAME (frame);
  struct frame *f = XFRAME (frame);

  if (!FRAME_NS_P (f))
    error ("gpu-enable-for-frame: FRAME must be an NS (macOS) frame");

  if (!mtl_enable_frame (f))
    error ("gpu-enable-for-frame: failed to set up Metal layer (Metal not available?)");

  return Qt;
}

DEFUN ("gpu-capture-frame", Fmtl_capture_frame, Smtl_capture_frame, 1, 2, 0,
       doc: /* Save the Metal staticTexture for FRAME (or selected frame) to PATH.
Returns t on success.  The PNG shows exactly what Metal has rendered into
the intermediate texture, before cursor/animation overlay.  */)
  (Lisp_Object path, Lisp_Object frame)
{
  CHECK_STRING (path);
  if (NILP (frame))
    frame = selected_frame;
  CHECK_LIVE_FRAME (frame);
  struct frame *f = XFRAME (frame);

  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd || !fd.staticTexture) return Qnil;

  id<MTLTexture> src = fd.staticTexture;
  NSUInteger W = src.width, H = src.height;

  id<MTLDevice> dev = mtl_get_device();
  id<MTLCommandQueue> q = mtl_get_queue();
  if (!dev || !q) return Qnil;

  /* Blit from Private texture to Shared texture for CPU readback */
  MTLTextureDescriptor *td =
    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                       width:W height:H mipmapped:NO];
  td.usage = MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  id<MTLTexture> readback = [dev newTextureWithDescriptor:td];
  if (!readback) return Qnil;

  id<MTLCommandBuffer> cmd = [q commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
  [blit copyFromTexture:src
            sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake(0,0,0)
             sourceSize:MTLSizeMake(W,H,1)
              toTexture:readback
     destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0,0,0)];
  [blit endEncoding];
  [cmd commit];
  [cmd waitUntilCompleted];

  /* Read pixels (BGRA) and swap to RGBA for PNG */
  NSUInteger bpr = W * 4;
  uint8_t *px = malloc (bpr * H);
  if (!px)
    {
      [readback release];
      return Qnil;
    }
  [readback getBytes:px bytesPerRow:bpr
          fromRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0];
  [readback release];

  /* BGRA → RGBA */
  for (NSUInteger i = 0; i < W * H; i++)
    { uint8_t b=px[i*4]; px[i*4]=px[i*4+2]; px[i*4+2]=b; }

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(px, W, H, 8, bpr, cs,
    (CGBitmapInfo)(kCGImageAlphaPremultipliedLast));
  CGColorSpaceRelease(cs);
  CGImageRef img = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  NSString *nspath = [NSString stringWithUTF8String:SSDATA(path)];
  NSURL *url = [NSURL fileURLWithPath:nspath];
  CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
    (__bridge CFURLRef)url, kUTTypePNG, 1, NULL);
  bool ok = false;
  if (dst)
    {
      CGImageDestinationAddImage(dst, img, NULL);
      ok = CGImageDestinationFinalize(dst);
      CFRelease(dst);
    }
  CGImageRelease(img); free(px);

  return ok ? Qt : Qnil;
}

/* -----------------------------------------------------------------------
   Animation configuration Lisp functions
   ----------------------------------------------------------------------- */

DEFUN ("gpu-cursor-mode", Fmtl_cursor_mode, Smtl_cursor_mode, 1, 1, 0,
       doc: /* Set the Metal cursor animation mode.
MODE is an integer 0-8:
  0 = block (static filled rectangle)
  1 = spring (critically-damped spring)
  2 = torpedo (trail of past positions)
  3 = sonicboom (expanding ring on jump)
  4 = ripple (3 concentric expanding rings)
  5 = pixiedust (radial particle burst)
  6 = hollow (outline box)
  7 = beam (thin vertical bar)
  8 = smear (stretches from the old cell to the new one)  */)
  (Lisp_Object mode)
{
  CHECK_FIXNAT (mode);
  NSUInteger m = (NSUInteger)XFIXNAT (mode);
  if (m > 8) error ("gpu-cursor-mode: mode must be 0-8");
  if (m == g_mtl_cursor_mode)
    return mode;

  /* Each MtlAnimator caches the mode at init.  */
  Lisp_Object tail, frame;
  mtl_comp_lock ();
  g_mtl_cursor_mode = (MtlCursorMode)m;
  FOR_EACH_FRAME (tail, frame)
    {
      struct frame *f = XFRAME (frame);
      if (!FRAME_LIVE_P (f) || !FRAME_NS_P (f))
        continue;
      MtlFrameData *fd = mtl_get_frame_data (f);
      if (fd && fd.animator)
        {
          fd.animator.cursorMode = g_mtl_cursor_mode;
          fd.animator.trailCount = 0;   /* drop any stale trail from old mode */
          /* The mode decides whether redisplay draws the cursor.  */
          SET_FRAME_GARBAGED (f);
        }
    }
  mtl_comp_unlock ();
  return mode;
}

DEFUN ("gpu-smear-duration", Fmtl_smear_duration, Smtl_smear_duration,
       1, 1, 0,
       doc: /* Set the smear cursor's catch-up time in seconds (default 0.12).
Moves shorter than 100 pixels take less, down to half the time.  Zero
disables the smear.  */)
  (Lisp_Object secs)
{
  CHECK_NUMBER (secs);
  double d = XFLOATINT (secs);
  if (d < 0.0 || d > 2.0) error ("gpu-smear-duration: must be 0.0-2.0");
  mtl_comp_lock ();
  g_mtl_smear_duration = (float) d;
  mtl_comp_unlock ();
  return secs;
}

DEFUN ("gpu-selected-window-border", Fmtl_selected_window_border,
       Smtl_selected_window_border, 3, 3, 0,
       doc: /* Set the border drawn around the selected window of FRAME.
WIDTH is its width in pixels, or nil for no border.  COLOR is a color
name.  The border shows only while FRAME has the input focus; call this
again when the focus changes.  Return nil if FRAME does not use the GPU
backend, t otherwise.  */)
  (Lisp_Object frame, Lisp_Object width, Lisp_Object color)
{
  CHECK_LIVE_FRAME (frame);
  struct frame *f = XFRAME (frame);
  MtlFrameData *fd = mtl_get_frame_data (f);
  if (!fd) return Qnil;

  int w = NILP (width) ? 0 : check_integer_range (width, 0, INT_MAX);
  Emacs_Color c = { 0 };
  if (w > 0)
    {
      CHECK_STRING (color);
      if (!FRAME_TERMINAL (f)->defined_color_hook (f, SSDATA (color), &c,
                                                   true, false))
        error ("Undefined color: %s", SDATA (color));
    }
  bool changed = w != fd.borderWidth || c.pixel != fd.borderColor;
  fd.borderWidth = w;
  fd.borderColor = c.pixel;
  mtl_update_window_border (f, changed);
  return Qt;
}

DEFUN ("gpu-window-dim", Fmtl_window_dim, Smtl_window_dim, 1, 2, 0,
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
  long pixel = -1;
  if (d > 0 && !NILP (color))
    {
      NSColor *col;
      CHECK_STRING (color);
      if (ns_lisp_to_color (color, &col))
        error ("Undefined color: %s", SDATA (color));
      pixel = [col unsignedLong] & 0xFFFFFF;
    }
  g_mtl_window_dim = (float) d;
  g_mtl_window_dim_color = pixel;

  Lisp_Object tail, frame;
  FOR_EACH_FRAME (tail, frame)
    mtl_update_window_border (XFRAME (frame), true);
  return opacity;
}

DEFUN ("gpu-window-flash", Fmtl_window_flash, Smtl_window_flash, 1, 2, 0,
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
  g_mtl_window_flash = (float) d;
  g_mtl_window_flash_opacity = (float) o;
  return seconds;
}

DEFUN ("gpu-child-frame-fade", Fmtl_child_frame_fade, Smtl_child_frame_fade,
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
  g_mtl_child_fade = d;
  return seconds;
}

DEFUN ("gpu-trail-length", Fmtl_trail_length, Smtl_trail_length, 1, 1, 0,
       doc: /* Set torpedo cursor trail length (1-40, default 20).  */)
  (Lisp_Object len)
{
  CHECK_FIXNAT (len);
  NSUInteger l = (NSUInteger)XFIXNAT (len);
  if (l < 1 || l > MTL_TRAIL_LEN)
    error ("gpu-trail-length: must be 1-%d", MTL_TRAIL_LEN);
  mtl_comp_lock ();
  g_mtl_trail_len = l;
  mtl_comp_unlock ();
  return len;
}

DEFUN ("gpu-cursor-suppress-effects", Fmtl_cursor_suppress_effects,
       Smtl_cursor_suppress_effects, 1, 1, 0,
       doc: /* Suppress motion cursor effects for the next redisplay when SUPPRESS.
When SUPPRESS is non-nil, the burst effects (sonicboom, ripple, pixiedust)
and the torpedo trail are not triggered by the next cursor placement.  This
lets Lisp distinguish typing from cursor movement: bind it from
`pre-command-hook' so that editing commands do not fire the effects while
movement commands still do.  */)
  (Lisp_Object suppress)
{
  g_mtl_cursor_suppress_effects = !NILP (suppress);
  return suppress;
}

DEFUN ("gpu-animations", Fmtl_animations, Smtl_animations, 0, 1, 0,
       doc: /* Enable or disable the Metal GPU animation layer.
With ENABLE non-nil, turn on the animated cursor effects and particles,
drawn as an overlay.  With ENABLE nil, the cursor is drawn directly into
the static texture like the NS backend and no cursor overlay is drawn.
Returns t when animations are enabled, nil otherwise.  */)
  (Lisp_Object enable)
{
  bool on = !NILP (enable);
  if (on != (bool) g_mtl_animations_enabled)
    {
      mtl_comp_lock ();
      g_mtl_animations_enabled = on;
      mtl_comp_unlock ();

      /* Whether redisplay draws the cursor depends on it.  */
      Lisp_Object tail, frame;
      FOR_EACH_FRAME (tail, frame)
        if (mtl_get_frame_data (XFRAME (frame)))
          SET_FRAME_GARBAGED (XFRAME (frame));
    }
  return on ? Qt : Qnil;
}

DEFUN ("gpu-draw-stats", Fmtl_draw_stats, Smtl_draw_stats, 0, 0, 0,
       doc: /* Return diagnostic counters for Metal glyph rendering.
Returns an alist with: total-calls, no-fd (no encoder), no-font,
glyphs-drawn, and these about the glyph atlas, the texture that holds
the rasterized glyphs, and the glyph caches:
`atlas-glyphs': the bitmaps in the atlas, glyphs and box-drawing
characters.
`atlas-fill': the part of its rows that is in use, from 0.0 to 1.0.
`atlas-overflows': how often it was full and started over, after which
every glyph is rasterized again when it is next drawn.
`atlas-rescales': how often it started over because a frame on a
display with another scale factor was drawn.
`glyphs-rasterized': the bitmaps put into an atlas since startup.
`cache-evictions': how often a glyph lost its cache entry to another.
`color-glyphs': the color glyphs, which have textures of their own.  */)
  (void)
{
  struct mtl_atlas_stats a = mtl_get_atlas_stats ();
  return CALLN (Flist,
    Fcons (intern ("total-calls"),   make_fixnum (mtl_dgs_call_count)),
    Fcons (intern ("no-fd"),         make_fixnum (mtl_dgs_nofd_count)),
    Fcons (intern ("no-font"),       make_fixnum (mtl_dgs_nofont_count)),
    Fcons (intern ("glyphs-drawn"),  make_fixnum (mtl_dgs_drawn_count)),
    Fcons (intern ("atlas-glyphs"),  make_fixnum (a.glyphs)),
    Fcons (intern ("atlas-fill"),
           make_float ((double) a.used_height / MTL_ATLAS_HEIGHT)),
    Fcons (intern ("atlas-overflows"), make_fixnum (a.overflows)),
    Fcons (intern ("atlas-rescales"), make_fixnum (a.rescales)),
    Fcons (intern ("glyphs-rasterized"), make_fixnum (a.rasterized)),
    Fcons (intern ("cache-evictions"), make_fixnum (a.evictions)),
    Fcons (intern ("color-glyphs"),  make_fixnum (a.color_glyphs)));
}

DEFUN ("gpu-animation-status", Fmtl_animation_status, Smtl_animation_status,
       0, 0, 0,
       doc: /* Return an alist with current Metal animation configuration.  */)
  (void)
{
  return list3 (
    Fcons (intern ("animations"),     g_mtl_animations_enabled ? Qt : Qnil),
    Fcons (intern ("cursor-mode"),    make_fixnum ((EMACS_INT)g_mtl_cursor_mode)),
    Fcons (intern ("trail-length"),   make_fixnum ((EMACS_INT)g_mtl_trail_len)));
}

/* ---------------------------------------------------------------------------
   Inline video
   --------------------------------------------------------------------------- */

DEFUN ("gpu-video-open", Fmtl_video_open, Smtl_video_open, 5, 7, 0,
       doc: /* Play video FILE over FRAME at X, Y sized WIDTH x HEIGHT pixels.
X and Y are frame-relative logical pixels (top-left origin).  The video
is decoded by AVFoundation straight into Metal textures and composited
over the frame content every present; redisplay underneath continues
normally.  If LOOP is non-nil, restart playback at the end.
FRAME defaults to the selected frame.  One video per frame: opening a
new one replaces the previous.  Returns t on success.  */)
  (Lisp_Object file, Lisp_Object x, Lisp_Object y, Lisp_Object width,
   Lisp_Object height, Lisp_Object loop, Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  struct frame *f = XFRAME (frame);
  CHECK_STRING (file);
  CHECK_FIXNUM (x); CHECK_FIXNUM (y);
  CHECK_FIXNUM (width); CHECK_FIXNUM (height);

  const char *raw = SSDATA (file);
  bool is_url = (strncmp (raw, "https://", 8) == 0
                 || strncmp (raw, "http://", 7) == 0);
  const char *path = is_url ? raw
                             : SSDATA (ENCODE_FILE (Fexpand_file_name (file, Qnil)));
  bool ok;
  block_input ();
  ok = mtl_video_open (f, path,
                       XFIXNUM (x), XFIXNUM (y),
                       XFIXNUM (width), XFIXNUM (height),
                       !NILP (loop));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-close", Fmtl_video_close, Smtl_video_close, 0, 1, 0,
       doc: /* Stop and remove the inline video on FRAME.
FRAME defaults to the selected frame.  Returns t if a video was open.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_close (XFRAME (frame));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-pause", Fmtl_video_pause, Smtl_video_pause, 1, 2, 0,
       doc: /* Pause (PAUSED non-nil) or resume the inline video on FRAME.
FRAME defaults to the selected frame.  Returns t if a video is open.  */)
  (Lisp_Object paused, Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_set_paused (XFRAME (frame), !NILP (paused));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-move", Fmtl_video_move, Smtl_video_move, 4, 6, 0,
       doc: /* Move/resize the inline video on FRAME to X, Y, WIDTH, HEIGHT.
Frame-relative logical pixels.  Optional CLIP is a list (LEFT TOP RIGHT
BOTTOM), also frame-relative, that confines the video to a window's
interior; nil removes clipping.  FRAME defaults to the selected frame.
Returns t if a video is open.  */)
  (Lisp_Object x, Lisp_Object y, Lisp_Object width, Lisp_Object height,
   Lisp_Object clip, Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  CHECK_FIXNUM (x); CHECK_FIXNUM (y);
  CHECK_FIXNUM (width); CHECK_FIXNUM (height);
  bool ok;
  block_input ();
  ok = mtl_video_set_rect (XFRAME (frame), XFIXNUM (x), XFIXNUM (y),
                           XFIXNUM (width), XFIXNUM (height));
  if (ok)
    {
      if (CONSP (clip))
        {
          int cl = XFIXNUM (Fnth (make_fixnum (0), clip));
          int ct = XFIXNUM (Fnth (make_fixnum (1), clip));
          int cr = XFIXNUM (Fnth (make_fixnum (2), clip));
          int cb = XFIXNUM (Fnth (make_fixnum (3), clip));
          mtl_video_set_clip (XFRAME (frame), cl, ct, cr - cl, cb - ct);
        }
      else
        mtl_video_set_clip (XFRAME (frame), 0, 0, 0, 0);
    }
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-duration", Fmtl_video_duration, Smtl_video_duration, 0, 1, 0,
       doc: /* Return the inline video duration on FRAME in seconds.
FRAME defaults to the selected frame.  Returns nil if there is no video
or its duration is not known yet (the item is still loading).  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  if (!FRAME_LIVE_P (XFRAME (frame))) return Qnil;
  double d;
  block_input ();
  d = mtl_video_duration (XFRAME (frame));
  unblock_input ();
  return d < 0 ? Qnil : make_float (d);
}

DEFUN ("gpu-video-position", Fmtl_video_position, Smtl_video_position, 0, 1, 0,
       doc: /* Return the inline video playback position on FRAME in seconds.
FRAME defaults to the selected frame.  Returns nil if there is no video.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  if (!FRAME_LIVE_P (XFRAME (frame))) return Qnil;
  double p;
  block_input ();
  p = mtl_video_position (XFRAME (frame));
  unblock_input ();
  return p < 0 ? Qnil : make_float (p);
}

DEFUN ("gpu-video-seek", Fmtl_video_seek, Smtl_video_seek, 1, 2, 0,
       doc: /* Seek the inline video on FRAME to SECONDS.
FRAME defaults to the selected frame.  The seeked frame is shown at once,
even when the video is paused.  Returns t if a video is open.  */)
  (Lisp_Object seconds, Lisp_Object frame)
{
  CHECK_NUMBER (seconds);
  if (NILP (frame)) frame = Fselected_frame ();
  if (!FRAME_LIVE_P (XFRAME (frame))) return Qnil;
  bool ok;
  block_input ();
  ok = mtl_video_seek (XFRAME (frame), XFLOATINT (seconds));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-playing-p", Fmtl_video_playing_p, Smtl_video_playing_p, 0, 1, 0,
       doc: /* Return t if the inline video on FRAME is playing.
Return nil if it is paused or there is no video.  FRAME defaults to the
selected frame.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  if (!FRAME_LIVE_P (XFRAME (frame))) return Qnil;
  int s;
  block_input ();
  s = mtl_video_playing (XFRAME (frame));
  unblock_input ();
  return s == 1 ? Qt : Qnil;
}

DEFUN ("gpu-video-size", Fmtl_video_size, Smtl_video_size, 0, 1, 0,
       doc: /* Return the natural size of the inline video on FRAME.
The value is a cons (WIDTH . HEIGHT) in pixels, or nil if there is no
video or its size is not known yet.  FRAME defaults to the selected
frame.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  if (!FRAME_LIVE_P (XFRAME (frame))) return Qnil;
  double w = 0, h = 0;
  bool ok;
  block_input ();
  ok = mtl_video_size (XFRAME (frame), &w, &h);
  unblock_input ();
  return ok ? Fcons (make_float (w), make_float (h)) : Qnil;
}

DEFUN ("gpu-video-set-speed", Fmtl_video_set_speed, Smtl_video_set_speed,
       1, 2, 0,
       doc: /* Set the playback rate of the inline video on FRAME to RATE.
RATE runs from 1/32 to 32; 1.0 is normal speed.  A paused video keeps
RATE for when it resumes.  FRAME defaults to the selected frame.
Returns t if a video is open.  */)
  (Lisp_Object rate, Lisp_Object frame)
{
  CHECK_NUMBER (rate);
  if (!(XFLOATINT (rate) >= 1.0 / 32 && XFLOATINT (rate) <= 32))
    args_out_of_range_3 (rate, make_float (1.0 / 32), make_fixnum (32));
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_set_speed (XFRAME (frame), XFLOATINT (rate));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-set-volume", Fmtl_video_set_volume, Smtl_video_set_volume,
       1, 2, 0,
       doc: /* Set the audio volume of the inline video on FRAME to VOLUME.
VOLUME runs from 0.0 (silent) to 1.0 (full).  FRAME defaults to the
selected frame.  Returns t if a video is open.  */)
  (Lisp_Object volume, Lisp_Object frame)
{
  CHECK_NUMBER (volume);
  if (!(XFLOATINT (volume) >= 0 && XFLOATINT (volume) <= 1))
    args_out_of_range_3 (volume, make_fixnum (0), make_fixnum (1));
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_set_volume (XFRAME (frame), XFLOATINT (volume));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-mute", Fmtl_video_mute, Smtl_video_mute, 1, 2, 0,
       doc: /* Mute (MUTED non-nil) or unmute the inline video on FRAME.
FRAME defaults to the selected frame.  Returns t if a video is open.  */)
  (Lisp_Object muted, Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_set_muted (XFRAME (frame), !NILP (muted));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-video-step", Fmtl_video_step, Smtl_video_step, 1, 2, 0,
       doc: /* Pause the inline video on FRAME and step N frames.
A negative N steps backward.  FRAME defaults to the selected frame.
Returns nil if there is no video, N is 0, or the video does not
support stepping in that direction, t otherwise.  */)
  (Lisp_Object n, Lisp_Object frame)
{
  int count = check_integer_range (n, INT_MIN, INT_MAX);
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  bool ok;
  block_input ();
  ok = mtl_video_step (XFRAME (frame), count);
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-transition-start", Fmtl_transition_start, Smtl_transition_start,
       1, 2, 0,
       doc: /* Crossfade the current frame content over the next redraw.
Snapshot what FRAME shows now and fade it out over DURATION seconds
while the new content appears underneath.  Driven by gpu.el's
buffer-switch hook; callable directly for custom effects.  FRAME
defaults to the selected frame.  Returns t if the snapshot was taken.  */)
  (Lisp_Object duration, Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  CHECK_NUMBER (duration);
  bool ok;
  block_input ();
  ok = mtl_transition_start (XFRAME (frame), (float) XFLOATINT (duration));
  unblock_input ();
  return ok ? Qt : Qnil;
}

DEFUN ("gpu-transition-active-p", Fmtl_transition_active_p,
       Smtl_transition_active_p, 0, 1, 0,
       doc: /* Return t while a buffer-switch cross-fade is running on FRAME.
FRAME defaults to the selected frame.  Test harnesses use it to wait
for a quiescent frame before capturing the screen.  */)
  (Lisp_Object frame)
{
  if (NILP (frame)) frame = Fselected_frame ();
  CHECK_LIVE_FRAME (frame);
  return mtl_transition_active_p (XFRAME (frame)) ? Qt : Qnil;
}

DEFUN ("gpu-latency-log", Fmtl_latency_log, Smtl_latency_log, 1, 1, 0,
       doc: /* Start recording present latencies if ENABLE is non-nil, else stop.
Starting or stopping clears the log; `gpu-latency-samples' reads it.
Return ENABLE.  */)
  (Lisp_Object enable)
{
  block_input ();
  mtl_latency_log (!NILP (enable));
  unblock_input ();
  return enable;
}

DEFUN ("gpu-latency-mark", Fmtl_latency_mark, Smtl_latency_mark, 0, 0, 0,
       doc: /* Take the current time as the time of an input event.
The latency log treats it like a key press.  This is for measuring from
Lisp.  */)
  (void)
{
  mtl_latency_note_input (CACurrentMediaTime ());
  return Qnil;
}

DEFUN ("gpu-latency-samples", Fmtl_latency_samples, Smtl_latency_samples,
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
report that.  It does not for a window that is not visible, nor for the
first present after about a second without one.

REASONS is a list of what, besides that drawing, made the present due:
`request': something other than drawing changed, such as the
selected-window border or a video.
`effect': a cursor effect was running.
`fade': the cross-fade or a window flash was running.
`video': a video had a new frame.

GPU-START and GPU-END are when the graphics processor began and
finished the commands of the present, or nil if that is not known.

The log keeps the last 4096 presents.  */)
  (void)
{
  struct mtl_latency_sample *v;
  unsigned n = mtl_latency_take_samples (&v);
  Lisp_Object result = Qnil;
  static const char *const reason_names[]
    = { "request", "effect", "fade", "video" };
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
syms_of_mtlfns (void)
{
  defsubr (&Smtl_backend_p);
  defsubr (&Smtl_frame_enabled_p);
  defsubr (&Smtl_device_name);
  defsubr (&Smtl_enable_for_frame);
  defsubr (&Smtl_cursor_mode);
  defsubr (&Smtl_window_flash);
  defsubr (&Smtl_child_frame_fade);
  defsubr (&Smtl_trail_length);
  defsubr (&Smtl_smear_duration);
  defsubr (&Smtl_selected_window_border);
  defsubr (&Smtl_window_dim);
  defsubr (&Smtl_cursor_suppress_effects);
  defsubr (&Smtl_animation_status);
  defsubr (&Smtl_animations);
  defsubr (&Smtl_capture_frame);
  defsubr (&Smtl_draw_stats);
  /* Inline video */
  defsubr (&Smtl_video_open);
  defsubr (&Smtl_video_close);
  defsubr (&Smtl_video_pause);
  defsubr (&Smtl_video_move);
  defsubr (&Smtl_video_duration);
  defsubr (&Smtl_video_position);
  defsubr (&Smtl_video_seek);
  defsubr (&Smtl_video_playing_p);
  defsubr (&Smtl_video_size);
  defsubr (&Smtl_video_set_speed);
  defsubr (&Smtl_video_set_volume);
  defsubr (&Smtl_video_mute);
  defsubr (&Smtl_video_step);
  defsubr (&Smtl_transition_start);
  defsubr (&Smtl_transition_active_p);
  defsubr (&Smtl_latency_log);
  defsubr (&Smtl_latency_mark);
  defsubr (&Smtl_latency_samples);

  DEFSYM (Qns_alpha_elements, "ns-alpha-elements");
  DEFSYM (Qns_alpha_all, "ns-alpha-all");
  DEFSYM (Qns_alpha_default, "ns-alpha-default");
  DEFSYM (Qns_alpha_glyphs, "ns-alpha-glyphs");
  DEFSYM (Qns_alpha_fringe, "ns-alpha-fringe");
  DEFSYM (Qns_background_blur, "ns-background-blur");

  DEFVAR_BOOL ("gpu-builtin-box-drawing", gpu_builtin_box_drawing,
    doc: /* Non-nil means the GPU backend draws box-drawing characters itself.
They then fill their character cell instead of showing the font's glyph.
This is a user option of gpu.el, whose documentation has the details.  */);
  gpu_builtin_box_drawing = true;
}

#endif /* HAVE_MTL */
