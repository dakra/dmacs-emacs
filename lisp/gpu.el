;;; gpu.el --- GPU display backend configuration for GNU Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;; Author: Andros Fenollosa
;; Version: 0.4.2
;; Package-Requires: ((emacs "30.1"))
;; Keywords: hardware, display, macos, metal, opengl, gpu
;; URL: https://github.com/tanrax/emacs-gpu

;; This file is part of GNU Emacs.

;; GNU Emacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation, either version 3 of the License,
;; or (at your option) any later version.

;;; Commentary:

;; This module provides user-facing configuration for the GPU display
;; backend (emacs-gpu).
;;
;; The backend draws frames with Metal on macOS, and with OpenGL in a
;; GTK build on GNU/Linux.  There, playing videos also needs libmpv, the
;; library of the media player mpv.
;;
;; Usage:
;;
;;   ;; Enable the backend on the current frame
;;   (gpu-enable)
;;
;;   ;; Configure cursor animation
;;   (setq gpu-cursor-animation 'spring)  ;; or 'torpedo, 'pixiedust, etc.
;;
;; Cursor modes:
;;   block       Static filled rectangle (fastest, default)
;;   spring      Critically-damped spring (smooth)
;;   torpedo     Trail of past positions
;;   sonicboom   Expanding ring on jump
;;   ripple      3 concentric expanding rings
;;   pixiedust   Radial particle burst
;;   hollow      Outline box
;;   beam        Thin vertical bar
;;   smear       Stretches from the old cell into the new one
;;   shader      The effect of the shader file in `gpu-cursor-shader'

;;; Code:

;; Primitives implemented in C (src/gfxfns.c, and src/mtlfns.m or
;; src/glfns.c and src/gfxvideo.c); declared here so the byte compiler
;; knows their arity when this file is built without the backend.
(declare-function gpu-backend-p "mtlfns.m" ())
(declare-function gpu-frame-enabled-p "mtlfns.m" (&optional frame))
(declare-function gpu-device-name "mtlfns.m" ())
(declare-function gpu-enable-for-frame "mtlfns.m" (frame))
(declare-function gpu-cursor-mode "gfxfns.c" (mode))
(declare-function gpu-trail-length "gfxfns.c" (length))
(declare-function gpu-cursor-shader "gfxfns.c" (source seconds margin))
(declare-function gpu-fade-cursor "gfxfns.c" (seconds))
(declare-function gpu-animations "gfxfns.c" (&optional enable))
(declare-function gpu-animation-status "gfxfns.c" ())
(declare-function gpu-draw-stats "mtlfns.m" ())

(defgroup gpu nil
  "GPU display backend for GNU Emacs."
  :group 'display
  :prefix "gpu-"
  :link '(url-link "https://github.com/tanrax/emacs-gpu"))

;; ---------------------------------------------------------------------------
;; Helper functions (must be defined before defcustom :set functions use them)

(defun gpu--cursor-mode-number (mode)
  "Convert cursor MODE symbol to integer for `gpu-cursor-mode'."
  (pcase mode
    ('block    0)
    ('spring   1)
    ('torpedo  2)
    ('sonicboom 3)
    ('ripple   4)
    ('pixiedust 5)
    ('hollow   6)
    ('beam     7)
    ('smear    8)
    ('shader   9)
    (_ 1)))

;; Old names (pre-0.2) for the customs defined below.
(define-obsolete-variable-alias 'mtl-animations-enabled 'gpu-animations-enabled "0.2")
(define-obsolete-variable-alias 'mtl-buffer-transitions 'gpu-buffer-transitions "0.2")
(define-obsolete-variable-alias 'mtl-buffer-transition-duration 'gpu-buffer-transition-duration "0.2")
(define-obsolete-variable-alias 'mtl-cursor-animation 'gpu-cursor-animation "0.2")
(define-obsolete-variable-alias 'mtl-enable-on-startup 'gpu-enable-on-startup "0.2")

;; ---------------------------------------------------------------------------
;; Customizable variables

(defcustom gpu-cursor-animation 'block
  "Cursor animation mode for the GPU backend.
Possible values:
  `block'      Static filled rectangle, no effect
  `spring'     Critically-damped spring physics
  `torpedo'    Trail of last N cursor positions
  `sonicboom'  Expanding ring when cursor jumps far
  `ripple'     Three concentric expanding rings
  `pixiedust'  Radial particle burst on jump
  `hollow'     Hollow outline box
  `beam'       Thin vertical bar
  `smear'      Stretches from the old cell into the new one
  `shader'     The effect of the shader in `gpu-cursor-shader'"
  :type '(choice (const :tag "Block (static, default)" block)
                 (const :tag "Spring (smooth)" spring)
                 (const :tag "Torpedo (trail)" torpedo)
                 (const :tag "Sonicboom (ring)" sonicboom)
                 (const :tag "Ripple (3 rings)" ripple)
                 (const :tag "Pixiedust (particles)" pixiedust)
                 (const :tag "Hollow (outline)" hollow)
                 (const :tag "Beam (bar)" beam)
                 (const :tag "Smear (stretch)" smear)
                 (const :tag "Shader (from a file)" shader))
  :set (lambda (sym val)
         (set-default sym val)
         ;; Propagate to the live driver so the change takes effect at
         ;; runtime, not only on the next `gpu-enable'.
         (when (fboundp 'gpu-cursor-mode)
           (gpu-cursor-mode (gpu--cursor-mode-number val)))
         (when (fboundp 'gpu--load-cursor-shader)
           (gpu--load-cursor-shader)))
  :group 'gpu)

(defcustom gpu-trail-length 20
  "Length of the cursor trail in torpedo mode (1-40)."
  :type 'integer
  :set #'set-default
  :group 'gpu)

(defcustom gpu-cursor-smear-duration 0.12
  "Seconds the `smear' cursor takes to contract into its new cell.
Moves shorter than 100 pixels take less, down to half the time for
moves of 10 pixels or less.  Zero disables the smear."
  :type 'number
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'gpu-smear-duration)
           (gpu-smear-duration val)))
  :group 'gpu)

;; ---------------------------------------------------------------------------
;; Cursor shaders

(defun gpu--set-cursor-shader (symbol value)
  "Set the option SYMBOL to VALUE and load the shader again."
  (set-default symbol value)
  (when (fboundp 'gpu--load-cursor-shader)
    (gpu--load-cursor-shader)))

(defcustom gpu-cursor-shader nil
  "File with the shader that draws the cursor effect, or nil for none.
It is used while `gpu-cursor-animation' is `shader'.

The file has the format of the option `custom-shader' of the terminal
Ghostty: GLSL with a function `mainImage', as on shadertoy.com.  The
shader can use all variables that Ghostty documents but `iPalette',
`iSelectionBackgroundColor' and `iSelectionForegroundColor'.  As in
Ghostty on macOS, the y coordinate grows downwards.

Loading a shader needs the programs `glslang' and `spirv-cross'.

The shader runs for a short time after the cursor has moved, see
`gpu-cursor-shader-duration'.  It costs nothing the rest of the time.
While it runs, new text can take one refresh of the display longer to
show."
  :type '(choice (const :tag "None" nil) file)
  :set #'gpu--set-cursor-shader
  :group 'gpu)

(defcustom gpu-cursor-shader-duration 0.5
  "Seconds that the shader in `gpu-cursor-shader' runs after a cursor move.
A number of at most 60.
What it shows then disappears, so this should not be less than the
duration of its effect, which is often a constant in the file.  A longer
time only uses more power."
  :type 'number
  :set #'gpu--set-cursor-shader
  :group 'gpu)

(defcustom gpu-cursor-shader-margin 150
  "Pixels around the way of the cursor that the cursor shader can change.
The shader runs in the rectangle that contains the old and the new place
of the cursor and this margin, which takes much less time than running
it in the whole frame.  If the value is nil, it runs in the whole frame,
as in Ghostty.  An effect such as a shaking screen needs that."
  :type '(choice (const :tag "Whole frame" nil) natnum)
  :set #'gpu--set-cursor-shader
  :group 'gpu)

(defconst gpu--shader-prefix "\
#version 430 core
layout (binding = 1, std140) uniform Globals
{
  vec3 iResolution;
  float iTime;
  float iTimeDelta;
  float iFrameRate;
  int iFrame;
  float iSampleRate;
  float iChannelTime[4];
  vec3 iChannelResolution[4];
  vec4 iMouse;
  vec4 iDate;
  vec4 iCurrentCursor;
  vec4 iPreviousCursor;
  vec4 iCurrentCursorColor;
  vec4 iPreviousCursorColor;
  int iCurrentCursorStyle;
  int iPreviousCursorStyle;
  int iCursorVisible;
  float iTimeCursorChange;
  float iTimeFocus;
  int iFocus;
  float gpu_min_alpha;
  float gpu_flip_height;
  vec3 iBackgroundColor;
  float gpu_left;
  vec3 iForegroundColor;
  vec3 iCursorColor;
  vec3 iCursorText;
};
#define CURSORSTYLE_BLOCK 0
#define CURSORSTYLE_BLOCK_HOLLOW 1
#define CURSORSTYLE_BAR 2
#define CURSORSTYLE_UNDERLINE 3
#define CURSORSTYLE_LOCK 4
#define texture2D texture
layout (binding = 0) uniform sampler2D iChannel0;
layout (location = 0) out vec4 gpu_color;
void mainImage (out vec4 fragColor, in vec2 fragCoord);
void main ()
{
  vec2 pos = gl_FragCoord.xy - vec2 (gpu_left, 0.0);
  if (gpu_flip_height > 0.0)
    pos.y = gpu_flip_height - pos.y;
  mainImage (gpu_color, pos);
  gpu_color.a = max (gpu_color.a, gpu_min_alpha);
}
#line 1
"
  "What comes before the text of a shader file.
The block Globals is struct gfx_shader_uniforms in gfxcomp.h.")

(defun gpu--shader-program (&rest names)
  "Return the file name of the first of the programs NAMES that exists."
  (or (seq-some #'executable-find names)
      (error "Loading a shader needs the program `%s'" (car names))))

(defun gpu--translate-shader (file)
  "Return the shader in FILE in the shading language of the GPU backend."
  (let ((glslang (gpu--shader-program "glslang" "glslangValidator"))
        (spirv-cross (gpu--shader-program "spirv-cross"))
        (spirv (make-temp-file "emacs-shader" nil ".spv"))
        (coding-system-for-read 'utf-8)
        (coding-system-for-write 'utf-8))
    (unwind-protect
        (with-temp-buffer
          (insert-file-contents file)
          (insert gpu--shader-prefix)
          (setq default-directory temporary-file-directory)
          (unless (eq 0 (call-process-region
                         nil nil glslang t t nil
                         "--stdin" "-S" "frag" "-V"
                         "--target-env" "vulkan1.2" "-o" spirv))
            (goto-char (point-min))
            (error "Shader %s: %s" (abbreviate-file-name file)
                   (if (re-search-forward "^ERROR: \\(?:stdin:\\)?\\(.*\\)" nil t)
                       (match-string 1)
                     (string-trim (buffer-string)))))
          (erase-buffer)
          (unless (eq 0 (apply #'call-process spirv-cross nil t nil
                               spirv "--output" spirv
                               (if (featurep 'ns)
                                   '("--msl" "--msl-decoration-binding")
                                 '("--es" "--version" "300"))))
            (error "Shader %s: %s" (abbreviate-file-name file)
                   (string-trim (buffer-string))))
          (erase-buffer)
          (insert-file-contents spirv)
          (buffer-string))
      (delete-file spirv))))

(defvar gpu--cursor-shader-loaded nil
  "The file, its time, the duration and margin that were loaded last.")

(defun gpu--load-cursor-shader ()
  "Load the shader in `gpu-cursor-shader' if it is used and not loaded.
Signal an error if that fails.  Do nothing if no frame uses the backend;
`gpu-enable' loads the shader for the first one."
  (when (and (fboundp 'gpu-cursor-shader)
             (eq gpu-cursor-animation 'shader)
             (seq-some #'gpu-frame-enabled-p (frame-list)))
    (if (null gpu-cursor-shader)
        (gpu-cursor-shader nil nil nil)
      (let* ((file (expand-file-name gpu-cursor-shader))
             (new (list file
                        (file-attribute-modification-time
                         (file-attributes file))
                        gpu-cursor-shader-duration
                        gpu-cursor-shader-margin)))
        (unless (and (equal new gpu--cursor-shader-loaded)
                     (alist-get 'cursor-shader (gpu-animation-status)))
          (gpu-cursor-shader nil nil nil)
          (when (gpu-cursor-shader (gpu--translate-shader file)
                                   gpu-cursor-shader-duration
                                   gpu-cursor-shader-margin)
            (setq gpu--cursor-shader-loaded new)))))))

(defun gpu--load-cursor-shader-later ()
  "Like `gpu--load-cursor-shader', but show an error as a warning."
  (condition-case err
      (gpu--load-cursor-shader)
    (error (display-warning 'gpu (error-message-string err)))))

;;;###autoload
(defun gpu-set-cursor-shader (file)
  "Use the shader in FILE for the cursor effect.
Set the options `gpu-cursor-animation' and `gpu-cursor-shader' for this
session."
  (interactive "fShader file: ")
  (setopt gpu-cursor-shader file)
  (setopt gpu-cursor-animation 'shader)
  (message "GPU cursor shader: %s" (abbreviate-file-name file)))

;; ---------------------------------------------------------------------------
;; Blinking

(defcustom gpu-cursor-blink-fade 0.2
  "Seconds that a blinking cursor takes to appear and to disappear.
If the value is nil, it does so at once.  A fade takes at most
`blink-cursor-interval'.  This has an effect only in `blink-cursor-mode'
and if `gpu-animations-enabled' is non-nil."
  :type '(choice (const :tag "No fade" nil) (number :tag "Seconds"))
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (set-default symbol value)
         (gpu--update-blink-fade))
  :group 'gpu)

(defun gpu--update-blink-fade ()
  "Apply `gpu-cursor-blink-fade'."
  (dolist (function '(blink-cursor-start blink-cursor-timer-function))
    (if gpu-cursor-blink-fade
        (advice-add function :before #'gpu--fade-cursor)
      (advice-remove function #'gpu--fade-cursor))))

(defun gpu--fade-cursor (&rest _)
  "Let the cursor fade when `blink-cursor-mode' is about to change it."
  (when (and gpu-cursor-blink-fade (fboundp 'gpu-fade-cursor)
             ;; The fade would cover a video that plays over point.
             (not (get-text-property (window-point) 'gpu-video
                                     (window-buffer))))
    (gpu-fade-cursor (min gpu-cursor-blink-fade blink-cursor-interval))))

(defcustom gpu-cursor-effects-while-typing nil
  "If non-nil, the cursor effects also fire while typing.
By default they are suppressed during text-editing commands (see
`gpu-cursor-typing-commands'), so only cursor movement and jumps
trigger the rings, bursts and trail.  This keeps the effects from
flashing on every inserted or deleted character."
  :type 'boolean
  :set #'set-default
  :group 'gpu)

(defcustom gpu-cursor-typing-commands
  '(self-insert-command
    org-self-insert-command
    newline newline-and-indent electric-newline-and-maybe-indent
    open-line
    delete-char delete-backward-char backward-delete-char
    backward-delete-char-untabify delete-forward-char
    yank yank-pop)
  "Commands treated as typing/editing for cursor effects.
When `gpu-cursor-effects-while-typing' is nil, the motion cursor
effects do not fire after these commands.  A command also counts as
typing when its symbol has a non-nil `gpu-typing-command' property."
  :type '(repeat function)
  :set #'set-default
  :group 'gpu)

(defcustom gpu-animations-enabled t
  "If non-nil, enable the GPU animation layer.
When nil, the cursor is drawn with the text, as the stock renderer
does, and has no animated effects or particles."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'gpu-animations)
           (gpu-animations val)))
  :group 'gpu)

(defcustom gpu-enable-on-startup nil
  "If non-nil, enable GPU rendering on new graphical frames."
  :type 'boolean
  :group 'gpu)

;; ---------------------------------------------------------------------------
;; Typing vs. movement detection for the cursor effects

(defun gpu--cursor-typing-p ()
  "Non-nil if `this-command' is a typing/editing command.
See `gpu-cursor-typing-commands'."
  (let ((cmd this-command))
    (and (symbolp cmd)
         (or (memq cmd gpu-cursor-typing-commands)
             (get cmd 'gpu-typing-command)))))

(defun gpu--cursor-pre-command ()
  "Tell the driver whether the upcoming command is typing or movement.
Runs from `pre-command-hook' so the next cursor placement knows whether
to fire the motion effects.  See `gpu-cursor-effects-while-typing'."
  (when (fboundp 'gpu-cursor-suppress-effects)
    (gpu-cursor-suppress-effects
     (and (not gpu-cursor-effects-while-typing)
          (gpu--cursor-typing-p)))))

;; ---------------------------------------------------------------------------
;; Public API

;;;###autoload
(defun gpu-enable (&optional frame)
  "Draw FRAME (default: selected frame) with the GPU from now on.
The window system still handles events, menus, and scroll bars."
  (interactive)
  (unless (fboundp 'gpu-backend-p)
    (error "gpu-enable: GPU backend not compiled in"))
  (unless (gpu-backend-p)
    (error "gpu-enable: GPU backend is not available on this system"))
  (let ((f (or frame (selected-frame))))
    (unless (framep f)
      (error "gpu-enable: argument is not a frame"))
    (gpu-enable-for-frame f)
    ;; Buffer-switch cross-fade.
    (when (fboundp 'gpu-transition-start)
      (add-hook 'pre-redisplay-functions #'gpu--transition-watch))
    (when (fboundp 'gpu-selected-window-border)
      (add-function :after after-focus-change-function
                    #'gpu--update-window-border)
      (add-hook 'enable-theme-functions #'gpu--update-window-border)
      (add-hook 'disable-theme-functions #'gpu--update-window-border)
      (gpu--update-window-dim)
      (gpu--update-window-border))
    (gpu--update-window-flash)
    (gpu--update-child-frame-fade)
    (gpu--update-blink-fade)
    ;; Cursor effects and the animation layer.
    (when (fboundp 'gpu-cursor-mode)
      (gpu-cursor-mode (gpu--cursor-mode-number gpu-cursor-animation))
      (gpu-trail-length gpu-trail-length)
      (when (fboundp 'gpu-smear-duration)
        (gpu-smear-duration gpu-cursor-smear-duration))
      (when (eq gpu-cursor-animation 'shader)
        ;; Translating the shader can take some tenths of a second.
        (run-with-idle-timer 0.2 nil #'gpu--load-cursor-shader-later))
      (gpu-animations gpu-animations-enabled)
      ;; Distinguish typing from cursor movement for the effects.
      (add-hook 'pre-command-hook #'gpu--cursor-pre-command))
    (when (called-interactively-p 'interactive)
      (if (gpu-frame-enabled-p f)
          (message "GPU enabled on frame: %s (device: %s%s)"
                   f (gpu-device-name)
                   (cond ((not (fboundp 'gpu-animations)) "")
                         (gpu-animations-enabled ", animations: on")
                         (t ", animations: off")))
        (message "The GPU backend does not draw this kind of frame")))))

;;;###autoload
(defun gpu-toggle-animations ()
  "Toggle the GPU animation layer on or off."
  (interactive)
  (setopt gpu-animations-enabled (not gpu-animations-enabled))
  (message "GPU animations %s" (if gpu-animations-enabled "enabled" "disabled")))

;;;###autoload
(defun gpu-status ()
  "Display current GPU backend status in the minibuffer."
  (interactive)
  (if (not (fboundp 'gpu-backend-p))
      (message "GPU backend not compiled in")
    (if (not (gpu-backend-p))
        (message "GPU backend not available on this system")
      (let ((status (and (fboundp 'gpu-animation-status)
                         (gpu-animation-status)))
            (stats (gpu-draw-stats)))
        (message "GPU: %s | %sAtlas: %d%% full, %d overflows%s"
                 (gpu-device-name)
                 (if status
                     (format "Animations: %s | Cursor: %s | "
                             (if (cdr (assq 'animations status)) "on" "off")
                             (nth (cdr (assq 'cursor-mode status))
                                  '(block spring torpedo sonicboom ripple
                                    pixiedust hollow beam smear shader)))
                   "")
                 (round (* 100 (alist-get 'atlas-fill stats)))
                 (alist-get 'atlas-overflows stats)
                 (if-let* ((n (alist-get 'atlas-rescales stats)))
                     (format ", %d scale resets" n)
                   ""))))))

;;;###autoload
(defun gpu-set-cursor (mode)
  "Interactively set cursor animation MODE."
  (interactive
   (list (intern (completing-read "Cursor mode: "
                                  '("block" "spring" "torpedo" "sonicboom"
                                    "ripple" "pixiedust" "hollow" "beam"
                                    "smear" "shader")
                                  nil t))))
  (setopt gpu-cursor-animation mode)
  (message "GPU cursor mode: %s" mode))

;; ---------------------------------------------------------------------------
;; Latency log

(declare-function gpu-latency-log "gfxfns.c" (enable))
(declare-function gpu-latency-samples "gfxfns.c" ())

(defun gpu--latency-line (label seconds)
  "Return a line LABEL summarizing the durations SECONDS, or nil if none."
  (when seconds
    (let* ((ms (sort (mapcar (lambda (s) (* 1000 s)) seconds) #'<))
           (n (length ms)))
      (format "%-20s %5d samples   median %6.1f   95%% %6.1f   max %6.1f ms"
              label n (nth (/ n 2) ms)
              (nth (1- (ceiling (* 0.95 n))) ms)
              (car (last ms))))))

;;;###autoload
(defun gpu-latency-report (&optional stop)
  "Show how long presents took to reach the screen since the last report.
The first call starts recording.  With prefix argument STOP, stop
recording after the report.

\"Input to screen\" counts from a key press or scroll event to the
present of the first drawing redisplay does after it, and \"Redisplay
to screen\" from the end of that drawing.  \"Frame interval\" is the
time between consecutive presents, of any frame, that are less than 0.1
seconds apart.  \"Present to GPU done\" counts from the start of a
present until the graphics processor had finished it, and \"GPU done
to screen\" from then until it was on the screen, as a rule at the
second or third refresh of the display after that.  Presents for which
the system reported no time on the screen are only counted.
\"Presents\" counts the presents by what made them due: drawing, after
an input event or not, and the reasons that `gpu-latency-samples'
describes.  A present with several reasons counts for each."
  (interactive "P")
  (let ((untimed 0) (causes nil) input draw interval last gpu shown)
    (pcase-dolist (`(,i ,d ,q ,p ,reasons ,_gpu-start ,g)
                   (gpu-latency-samples))
      (dolist (cause (append (and d (list (if i "after input"
                                            "other drawing")))
                             reasons))
        (incf (alist-get cause causes 0 nil #'equal)))
      (if (not p)
          (setq untimed (1+ untimed))
        (when i (push (- p i) input))
        (when d (push (- p d) draw))
        (when g
          (push (- g q) gpu)
          (push (- p g) shown))
        (when (and last (< (- p last) 0.1)) (push (- p last) interval))
        (setq last p)))
    (gpu-latency-log (not stop))
    (let ((lines (delq nil (list
                            (gpu--latency-line "Input to screen:" input)
                            (gpu--latency-line "Redisplay to screen:" draw)
                            (gpu--latency-line "Present to GPU done:" gpu)
                            (gpu--latency-line "GPU done to screen:" shown)
                            (gpu--latency-line "Frame interval:" interval)
                            (and (> untimed 0)
                                 (format "%-20s %5d presents"
                                         "No time reported:" untimed))
                            (and causes
                                 (format "%-20s %s" "Presents:"
                                         (mapconcat
                                          (lambda (cause)
                                            (format "%s %d" (car cause)
                                                    (cdr cause)))
                                          (sort causes :key #'cdr
                                                :reverse t)
                                          ", ")))))))
      (message "%s" (cond (lines (string-join lines "\n"))
                          (stop "No presents recorded")
                          (t "Recording presents"))))))

;; ---------------------------------------------------------------------------
;; Selected-window border

(declare-function gpu-selected-window-border "gfxfns.c" (frame width color))

(defun gpu--set-window-border (symbol value)
  "Set SYMBOL to VALUE and update the selected-window border."
  (set-default symbol value)
  (gpu--update-window-border))

(defcustom gpu-window-border-width 2
  "Width in pixels of the border around the selected window, or nil for none.
The border is drawn over the edge of the window, and only in the frame
that has the input focus."
  :type '(choice (const :tag "No border" nil)
                 (natnum :tag "Pixels"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-border
  :group 'gpu)

(defcustom gpu-window-border-color 'link
  "Color of the border around the selected window.
The value is either a color name or a face whose foreground is used."
  :type '(choice (face :tag "Foreground of face")
                 (color :tag "Color"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-border
  :group 'gpu)

(declare-function gpu-window-dim "gfxfns.c" (opacity &optional color))

(defun gpu--set-window-dim (symbol value)
  "Set SYMBOL to VALUE and update the dimming of the other windows."
  (set-default symbol value)
  (gpu--update-window-dim))

(defcustom gpu-inactive-window-dim nil
  "How much to dim the windows other than the selected one, or nil.
A number between 0.0 and 1.0: the opacity of an overlay on those
windows, whose color is `gpu-inactive-window-dim-color'.  On a
translucent frame it also makes them more opaque.  Only the frame that
has the input focus is dimmed, and its minibuffer window never is."
  :type '(choice (const :tag "No dimming" nil)
                 (number :tag "Opacity"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-dim
  :group 'gpu)

(defcustom gpu-inactive-window-dim-color nil
  "Color of the overlay that dims the windows other than the selected one.
If nil, it is the frame's background color, which fades the contents of
those windows toward the background.  A color name such as \"black\"
gives an overlay of that color.  See `gpu-inactive-window-dim'."
  :type '(choice (const :tag "Frame background" nil)
                 (color :tag "Color"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-dim
  :group 'gpu)

(defun gpu--update-window-dim ()
  "Apply the window dimming options."
  (when (fboundp 'gpu-window-dim)
    (with-demoted-errors "GPU window dim: %S"
      (gpu-window-dim gpu-inactive-window-dim
                      gpu-inactive-window-dim-color))))

(declare-function gpu-window-flash "gfxfns.c" (seconds &optional opacity))

(defun gpu--set-window-flash (symbol value)
  "Set SYMBOL to VALUE and update the flash of the selected window."
  (set-default symbol value)
  (gpu--update-window-flash))

(defcustom gpu-window-flash 0.4
  "Seconds a window flashes when it becomes the selected one, or nil.
A number of at most 2.  The flash is an overlay in the frame's
foreground color that starts with the opacity
`gpu-window-flash-opacity' and fades out; on a translucent frame it also
makes the window more opaque for that time.  The window is the one that
the selected-window border marks: a flash starts only in the frame that
has the input focus, and the window that the minibuffer was entered
from does not flash when the minibuffer is left."
  :type '(choice (const :tag "No flash" nil)
                 (number :tag "Seconds"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-flash
  :group 'gpu)

(defcustom gpu-window-flash-opacity 0.1
  "Opacity that the flash of a newly selected window starts with.
A number between 0.0 and 1.0.  See `gpu-window-flash'."
  :type 'number
  :initialize #'custom-initialize-default
  :set #'gpu--set-window-flash
  :group 'gpu)

(defun gpu--update-window-flash ()
  "Apply the window flash options."
  (when (fboundp 'gpu-window-flash)
    (with-demoted-errors "GPU window flash: %S"
      (gpu-window-flash gpu-window-flash gpu-window-flash-opacity))))

(declare-function gpu-child-frame-fade "gfxfns.c" (seconds))

(defun gpu--set-child-frame-fade (symbol value)
  "Set SYMBOL to VALUE and update the fade of child frames."
  (set-default symbol value)
  (gpu--update-child-frame-fade))

(defcustom gpu-child-frame-fade-in 0.1
  "Seconds a child frame takes to fade in when it is shown.
A number of at most 2; if nil, child frames show at once.  On macOS the
fade advances only while Emacs is idle, so a child frame shown before a
long computation appears only after it."
  :type '(choice (const :tag "No fade" nil)
                 (number :tag "Seconds"))
  :initialize #'custom-initialize-default
  :set #'gpu--set-child-frame-fade
  :group 'gpu)

(defun gpu--update-child-frame-fade ()
  "Apply `gpu-child-frame-fade-in'."
  (when (fboundp 'gpu-child-frame-fade)
    (with-demoted-errors "GPU child frame fade: %S"
      (gpu-child-frame-fade gpu-child-frame-fade-in))))

(defcustom gpu-builtin-box-drawing t
  "Whether the GPU backend draws box-drawing characters itself.
This covers the box-drawing characters and block elements (U+2500 to
U+259F), the braille patterns and the powerline separators U+E0B0 to
U+E0B3.  They are drawn to fill their character cell, so that they join
those in the neighboring cells and lines whatever the font and the line
height.  If nil, they are drawn from the font like other text.

Only characters that a font provides are affected, and the font still
determines their width.  Raised or lowered text and composed characters
keep the font's glyphs."
  :type 'boolean
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (set-default symbol value)
         (redraw-display))
  :group 'gpu)

(defun gpu--update-window-border (&rest _)
  "Apply the selected-window border options to all GPU frames."
  (when (fboundp 'gpu-selected-window-border)
    (dolist (frame (frame-list))
      (when (display-graphic-p frame)
        (with-demoted-errors "GPU window border: %S"
          (gpu-selected-window-border
           frame gpu-window-border-width
           (if (symbolp gpu-window-border-color)
               (face-foreground gpu-window-border-color frame 'default)
             gpu-window-border-color)))))))

;; ---------------------------------------------------------------------------
;; Buffer-switch transitions

(defcustom gpu-buffer-transitions t
  "When non-nil, cross-fade the old content when a window changes buffer.
The previous frame content fades out over
`gpu-buffer-transition-duration' seconds while the new buffer appears
underneath.  Rendered entirely by the GPU compositor."
  :type 'boolean
  :group 'gpu)

(defcustom gpu-buffer-transition-duration 0.15
  "Seconds a buffer-switch cross-fade takes."
  :type 'number
  :group 'gpu)

(defvar gpu--transition-armed nil
  "Non-nil while a snapshot was already taken for the ongoing redisplay.")

(defun gpu--transition-watch (window)
  "Start a cross-fade when WINDOW is about to display another buffer.
Runs from `pre-redisplay-functions', before the new content is painted,
so the GPU snapshot still holds the old pixels."
  (when (and gpu-buffer-transitions
             (not (window-minibuffer-p window))
             (fboundp 'gpu-transition-start))
    (let ((old (window-parameter window 'gpu--last-buffer))
          (new (window-buffer window)))
      (when (and old (not (eq old new)) (not gpu--transition-armed))
        (setq gpu--transition-armed t)
        (run-at-time 0 nil (lambda () (setq gpu--transition-armed nil)))
        (ignore-errors
          (gpu-transition-start (float gpu-buffer-transition-duration)
                                (window-frame window))))
      (set-window-parameter window 'gpu--last-buffer new))))

;; ---------------------------------------------------------------------------
;; Inline video

(declare-function gpu-video-available-p "gfxvideo.c" ())
(declare-function gpu-video-error "gfxvideo.c" (&optional frame))
(declare-function gpu-video-open "gfxvideo.c"
                  (file x y width height &optional loop frame))
(declare-function gpu-video-close "gfxvideo.c" (&optional frame))
(declare-function gpu-video-pause "gfxvideo.c" (paused &optional frame))
(declare-function gpu-video-move "gfxvideo.c"
                  (x y width height &optional clip frame))
(declare-function gpu-video-duration "gfxvideo.c" (&optional frame))
(declare-function gpu-video-position "gfxvideo.c" (&optional frame))
(declare-function gpu-video-seek "gfxvideo.c" (seconds &optional frame))
(declare-function gpu-video-playing-p "gfxvideo.c" (&optional frame))
(declare-function gpu-video-size "gfxvideo.c" (&optional frame))
(declare-function gpu-video-set-speed "gfxvideo.c" (rate &optional frame))
(declare-function gpu-video-set-volume "gfxvideo.c" (volume &optional frame))
(declare-function gpu-video-mute "gfxvideo.c" (muted &optional frame))
(declare-function gpu-video-step "gfxvideo.c" (n &optional frame))

(defvar gpu--video-state nil
  "Active inline video: (MARKER WIDTH HEIGHT FRAME), or nil.")

(defvar gpu--video-timer nil
  "Timer running `gpu--video-follow' while an inline video is active.")

(defun gpu--video-follow ()
  "Track the inline video placeholder: move/clip the GPU rect.
Follows scrolling and window changes; parks the rect off-screen (still
decoding) while it is not visible."
  (when gpu--video-state
    (pcase-let ((`(,marker ,w ,h ,frame) gpu--video-state))
      ;; Stop when a `gpu-video-mode' buffer has taken the player.
      (if (not (and (frame-live-p frame) (marker-buffer marker)
                    (eq (frame-parameter frame 'gpu-video-owner)
                        (marker-buffer marker))))
          (gpu-video-stop)
        (let* ((win (get-buffer-window (marker-buffer marker) frame))
               (vis (and win (pos-visible-in-window-p marker win t))))
          (if-let* ((reason (gpu-video-error frame)))
              (let ((file (get-text-property marker 'gpu-video
                                             (marker-buffer marker))))
                (gpu-video-stop)
                (message "Cannot play %s: %s" file reason))
            (unless (if (not (and vis (listp vis)))
                        (gpu-video-move 0 -32768 w h nil frame)
                      (let* ((edges (window-inside-pixel-edges win))
                             (x (+ (nth 0 edges) (nth 0 vis)))
                             (y (+ (nth 1 edges) (nth 1 vis))))
                        (gpu-video-move x y w h edges frame)))
              ;; The frame does not draw with the GPU anymore.
              (gpu-video-stop))))))))

;;;###autoload
(defun gpu-video-insert (file width height &optional loop)
  "Insert a WIDTH x HEIGHT placeholder at point and play video FILE over it.
The placeholder is a space with a pixel-sized display spec; the GPU
composites the video at its position every frame, following scrolling
\(clipped to the window interior).  With LOOP non-nil, restart playback
at the end.  Only one inline video plays at a time; inserting one
replaces the previous one.  It takes the frame's video player from a
`gpu-video-mode' buffer, which takes the player back and so stops the
inline video when its window is selected or while this buffer is not
shown in the frame."
  (interactive "fVideo file: \nnWidth (px): \nnHeight (px): ")
  (unless (gpu-video-available-p)
    (user-error "Playing videos needs libmpv, see `gpu-video-available-p'"))
  (gpu-video-stop)
  (insert (propertize " "
                      'display `(space :width (,width) :height (,height))
                      'gpu-video file))
  (let ((marker (copy-marker (1- (point))))
        (frame (selected-frame)))
    ;; Park off-screen; `gpu--video-follow' positions it for real.
    (unless (gpu-video-open file 0 -32768 width height loop)
      ;; Opening closed the frame's previous player.
      (set-frame-parameter frame 'gpu-video-owner nil)
      (delete-char -1)
      (error "Cannot open video file %s" file))
    (set-frame-parameter frame 'gpu-video-owner (current-buffer))
    (setq gpu--video-state (list marker width height frame)
          gpu--video-timer (run-at-time 0 0.033 #'gpu--video-follow))))

;;;###autoload
(defun gpu-video-stop ()
  "Stop and remove the inline video."
  (interactive)
  (when gpu--video-state
    (pcase-let ((`(,marker ,_ ,_ ,frame) gpu--video-state))
      (when (frame-live-p frame)
        (let ((owner (frame-parameter frame 'gpu-video-owner)))
          ;; A `gpu-video-mode' buffer that took the player keeps it.
          (unless (and (buffer-live-p owner)
                       (not (eq owner (marker-buffer marker))))
            (gpu-video-close frame)
            (set-frame-parameter frame 'gpu-video-owner nil)))))
    (cancel-timer gpu--video-timer)
    (setq gpu--video-state nil
          gpu--video-timer nil)))

;; ---------------------------------------------------------------------------
;; Video file buffers (gpu-video-mode)

(require 'svg)

(defcustom gpu-video-file-extensions
  (append '("mp4" "mov" "m4v" "3gp")
          ;; The player of macOS does not support these.
          (unless (featurep 'ns)
            '("mkv" "webm" "avi" "ogv" "mpg" "mpeg" "wmv" "flv")))
  "File extensions opened in `gpu-video-mode'.
Changing this takes effect on the next call to
`gpu-video-register-auto-mode'."
  :type '(repeat string)
  :group 'gpu)

(defcustom gpu-video-seek-step 5
  "Seconds to jump with `gpu-video-seek-forward' and `gpu-video-seek-backward'."
  :type 'number
  :group 'gpu)

(defcustom gpu-video-seek-long-step 60
  "Seconds to jump with the long seek commands.
These are `gpu-video-seek-long-forward' and `gpu-video-seek-long-backward'."
  :type 'number
  :group 'gpu)

(defcustom gpu-video-controls-inside nil
  "Whether the controls of `gpu-video-mode' are inside the video.
If nil, they are in a line below the video.  Otherwise the video can fill
the window, and they cover its bottom while it is paused and for a few
seconds after a command or a movement of the mouse."
  :type 'boolean
  :group 'gpu)

(defvar gpu-video--speed 1.0
  "Playback rate of the videos in `gpu-video-mode' buffers.")
(defvar gpu-video--volume 1.0
  "Audio volume of the videos in `gpu-video-mode' buffers, 0.0 to 1.0.")
(defvar gpu-video--muted nil
  "Non-nil when the videos in `gpu-video-mode' buffers are muted.")

(defvar-local gpu-video--file nil
  "Path of the video played in this buffer.")
(defvar-local gpu-video--frame nil
  "Frame that owns this buffer's video player.")
(defvar-local gpu-video--timer nil
  "Per-buffer sync timer for `gpu-video-mode'.")
(defvar-local gpu-video--vid-marker nil
  "Marker at the video placeholder character.")
(defvar-local gpu-video--ctrl-start nil
  "Marker where the control area begins.")
(defvar-local gpu-video--width 16
  "Current width in pixels of the video rectangle.")
(defvar-local gpu-video--height 16
  "Current height in pixels of the video rectangle.")
(defvar-local gpu-video--paused nil
  "Non-nil when the user has paused this buffer's video.")
(defvar-local gpu-video--last-draw 0.0
  "`float-time' of the last control redraw (throttling).")
(defvar-local gpu-video--drawn nil
  "What the control area shows, or nil if it is empty.")
(defvar-local gpu-video--controls-width 400
  "Width in pixels of the control area.")
(defvar-local gpu-video--bar-width 1
  "Width in pixels of the timeline bar.")
(defvar-local gpu-video--bar-images nil
  "The images of the timeline bar, see `gpu-video--make-bar-images'.")
(defvar-local gpu-video--active 0.0
  "`float-time' of the last command or movement of the mouse.")
(defvar-local gpu-video--mouse nil
  "Last known position of the mouse, as from `mouse-pixel-position'.")

(defun gpu-video--format-time (secs)
  "Format SECS as MM:SS, or \"--:--\" when SECS is nil or negative."
  (if (and (numberp secs) (>= secs 0))
      (let ((s (floor secs)))
        (format "%02d:%02d" (/ s 60) (% s 60)))
    "--:--"))

(defconst gpu-video--bar-height 16
  "Height in pixels of the timeline bar.")
(defconst gpu-video--handle-width 10
  "Width in pixels of the handle on the timeline bar.")

(defun gpu-video--make-bar-images (width)
  "Return the images that a timeline bar of WIDTH pixels is put together from.
The value is a list (PLAYED HANDLE REST).  PLAYED and REST have the full
width, and the bar shows a slice of each."
  (let* ((height gpu-video--bar-height)
         (y (- (/ height 2) 2))
         (half (/ gpu-video--handle-width 2))
         (blue '(:fill "#4ea1ff"))
         (gray '(:fill "#808080" :fill-opacity 0.4))
         (track (lambda (color)
                  (let ((svg (svg-create width height)))
                    (apply #'svg-rectangle svg 0 y width 4 :rx 2 color)
                    svg)))
         (handle (svg-create (* 2 half) height)))
    (apply #'svg-rectangle handle 0 y half 4 blue)
    (apply #'svg-rectangle handle half y half 4 gray)
    (apply #'svg-circle handle half (/ height 2) half blue)
    (mapcar (lambda (svg) (svg-image svg :scale 1 :ascent 'center))
            (list (funcall track blue) handle (funcall track gray)))))

(defvar gpu-video--button-map
  (let ((m (make-sparse-keymap)))
    (define-key m [mouse-1] #'gpu-video-toggle-play)
    m)
  "Keymap on the play/pause button.")

(defvar gpu-video--bar-map
  (let ((m (make-sparse-keymap)))
    (define-key m [down-mouse-1] #'gpu-video--bar-drag)
    m)
  "Keymap on the timeline bar.")

(defun gpu-video--insert-bar (width played)
  "Insert a timeline bar of WIDTH pixels whose handle is at PLAYED pixels."
  (let ((start (point)))
    (if (not (image-type-available-p 'svg))
        (let* ((char (default-font-width))
               (columns (/ width char))
               (left (min columns (/ played char))))
          (insert (make-string left ?=) (make-string (- columns left) ?-)))
      (unless (eq (car gpu-video--bar-images) width)
        (setq gpu-video--bar-images
              (cons width (gpu-video--make-bar-images width))))
      (pcase-let ((`(,_ ,left ,handle ,right) gpu-video--bar-images)
                  (end (+ played gpu-video--handle-width))
                  (height gpu-video--bar-height))
        (when (> played 0)
          (insert (propertize "=" 'display
                              `((slice 0 0 ,played ,height) ,left))))
        (insert (propertize "o" 'display handle))
        (when (< end width)
          (insert (propertize "-" 'display
                              `((slice ,end 0 ,(- width end) ,height)
                                ,right))))))
    (add-text-properties start (point)
                         `(gpu-video-bar t pointer hand
                           keymap ,gpu-video--bar-map
                           help-echo "Click or drag to seek"))))

(defun gpu-video--controls-state (frame)
  "Return what the controls on FRAME are to show, or nil if they are hidden.
The value is a list (BUTTON LEFT-X LEFT BAR-X WIDTH PLAYED RIGHT): the
texts of the button and to the left and right of the timeline bar, the
width of the bar, and the positions of LEFT and of the bar in the line
and of the handle in the bar, in pixels."
  (let ((playing (gpu-video-playing-p frame)))
    (when (or (not gpu-video-controls-inside)
              (not playing)
              (< (- (float-time) gpu-video--active) 3))
      (let* ((measure (lambda (text)
                        (string-pixel-width text (current-buffer))))
             (char (default-font-width))
             (pos (gpu-video-position frame))
             (dur (gpu-video-duration frame))
             (button (propertize (if playing " ⏸ " " ▶ ")
                                 'face 'mode-line-emphasis
                                 'mouse-face 'highlight
                                 'pointer 'hand
                                 'keymap gpu-video--button-map
                                 'help-echo "Play/pause (SPC)"))
             (left (gpu-video--format-time pos))
             (speed (format "%.2f×" gpu-video--speed))
             (volume (round (* 100 gpu-video--volume)))
             (right (concat (gpu-video--format-time dur)
                            (unless (equal speed "1.00×")
                              (concat "  " speed))
                            (cond (gpu-video--muted "  muted")
                                  ((< volume 100)
                                   (format "  vol %d%%" volume)))))
             (left-x (max (* 4 char) (funcall measure button)))
             (bar-x (+ left-x (funcall measure left) char))
             (width (max (* 5 char)
                         (- gpu-video--controls-width bar-x char
                            (funcall measure right))))
             (played (if (and pos dur (> dur 0))
                         (max 0.0 (min 1.0 (/ pos dur)))
                       0)))
        (list button left-x left bar-x width
              (round (* played (- width gpu-video--handle-width)))
              right)))))

(defun gpu-video--draw-controls (buf)
  "Bring the control area (play/pause, times, timeline) of BUF up to date."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and gpu-video--ctrl-start
                 (marker-position gpu-video--ctrl-start)
                 (frame-live-p gpu-video--frame))
        (let ((state (gpu-video--controls-state gpu-video--frame)))
          (unless (equal state gpu-video--drawn)
            (let ((inhibit-read-only t)
                  ;; Redrawing must not ask whether to edit a visited file
                  ;; that changed on disk.
                  (buffer-file-name nil))
              (save-excursion
                (goto-char gpu-video--ctrl-start)
                (delete-region gpu-video--ctrl-start (point-max))
                (pcase state
                  (`(,button ,left-x ,left ,bar-x ,width ,played ,right)
                   (cl-flet ((move (x)
                               (insert (propertize
                                        " " 'display
                                        `(space :align-to (,x))))))
                     (insert button)
                     (move left-x)
                     (insert left)
                     (move bar-x)
                     (gpu-video--insert-bar width played)
                     (move (+ bar-x width (default-font-width)))
                     (insert right))
                   (setq gpu-video--bar-width width))))
              (setq gpu-video--drawn state)
              (set-buffer-modified-p nil))))))))

(defun gpu-video--bar-left (window)
  "Return the left edge of the timeline bar in WINDOW, in pixels.
It is relative to the text area.  Return nil if the bar is not there."
  (when-let* ((start (text-property-any (point-min) (point-max)
                                        'gpu-video-bar t))
              (posn (posn-at-point start window)))
    (car (posn-x-y posn))))

(defun gpu-video--seek-posn (posn window left)
  "Seek the video to the timeline position described by POSN.
LEFT is where the bar starts in WINDOW, as from `gpu-video--bar-left'."
  (let ((dur (and (frame-live-p gpu-video--frame)
                  (gpu-video-duration gpu-video--frame)))
        (range (- gpu-video--bar-width gpu-video--handle-width)))
    (when (and dur left (> range 0)
               (eq (posn-window posn) window)
               (not (posn-area posn)))
      (let ((x (- (car (posn-x-y posn)) left
                  (/ gpu-video--handle-width 2))))
        (gpu-video-seek (* dur (max 0.0 (min 1.0 (/ (float x) range))))
                        gpu-video--frame)))))

(defun gpu-video--bar-drag (event)
  "Seek on click and follow the pointer while dragging the timeline.
EVENT is the initiating down-mouse event."
  (interactive "@e")
  (let* ((window (posn-window (event-start event)))
         (left (gpu-video--bar-left window)))
    (gpu-video--seek-posn (event-start event) window left)
    (track-mouse
      (let (ev)
        (while (and (setq ev (read-event))
                    (mouse-movement-p ev))
          (gpu-video--seek-posn (event-start ev) window left)))))
  (gpu-video--draw-controls (current-buffer)))

(defun gpu-video-toggle-play ()
  "Toggle play/pause of the video in the current buffer."
  (interactive)
  (let* ((frame gpu-video--frame)
         (playing (and (frame-live-p frame) (gpu-video-playing-p frame))))
    (setq gpu-video--paused playing)
    (when (frame-live-p frame)
      (gpu-video-pause playing frame))
    (gpu-video--draw-controls (current-buffer))))

(defun gpu-video--relative-seek (delta)
  "Seek DELTA seconds relative to the current position."
  (let ((pos (and (frame-live-p gpu-video--frame)
                  (gpu-video-position gpu-video--frame))))
    (when pos
      (gpu-video-seek (max 0 (+ pos delta)) gpu-video--frame)
      (gpu-video--draw-controls (current-buffer)))))

(defun gpu-video-seek-forward (&optional n)
  "Jump forward by N times `gpu-video-seek-step' seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (* (or n 1) gpu-video-seek-step)))

(defun gpu-video-seek-backward (&optional n)
  "Jump backward by N times `gpu-video-seek-step' seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (- (* (or n 1) gpu-video-seek-step))))

(defun gpu-video-seek-long-forward (&optional n)
  "Jump forward N times `gpu-video-seek-long-step' seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (* (or n 1) gpu-video-seek-long-step)))

(defun gpu-video-seek-long-backward (&optional n)
  "Jump backward N times `gpu-video-seek-long-step' seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (- (* (or n 1) gpu-video-seek-long-step))))

(defun gpu-video-seek-short-forward (&optional n)
  "Jump forward by N seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (or n 1)))

(defun gpu-video-seek-short-backward (&optional n)
  "Jump backward by N seconds (N defaults to 1)."
  (interactive "p")
  (gpu-video--relative-seek (- (or n 1))))

(defun gpu-video-seek-start ()
  "Seek to the beginning of the video."
  (interactive)
  (when (frame-live-p gpu-video--frame)
    (gpu-video-seek 0 gpu-video--frame)
    (gpu-video--draw-controls (current-buffer))))

(defun gpu-video--set-speed (rate)
  "Set the playback rate to RATE, kept between 1/32 and 32."
  (setq gpu-video--speed (max (/ 1.0 32) (min 32.0 rate)))
  (when (frame-live-p gpu-video--frame)
    (gpu-video-set-speed gpu-video--speed gpu-video--frame))
  (gpu-video--draw-controls (current-buffer)))

(defun gpu-video-faster ()
  "Multiply the playback rate by 1.1."
  (interactive)
  (gpu-video--set-speed (* gpu-video--speed 1.1)))

(defun gpu-video-slower ()
  "Divide the playback rate by 1.1."
  (interactive)
  (gpu-video--set-speed (/ gpu-video--speed 1.1)))

(defun gpu-video-double-speed ()
  "Double the playback rate."
  (interactive)
  (gpu-video--set-speed (* gpu-video--speed 2)))

(defun gpu-video-halve-speed ()
  "Halve the playback rate."
  (interactive)
  (gpu-video--set-speed (/ gpu-video--speed 2)))

(defun gpu-video-reset-speed ()
  "Play at normal speed."
  (interactive)
  (gpu-video--set-speed 1.0))

(defun gpu-video--set-volume (volume)
  "Set the audio volume to VOLUME, kept between 0.0 and 1.0."
  (setq gpu-video--volume (max 0.0 (min 1.0 volume)))
  (when (frame-live-p gpu-video--frame)
    (gpu-video-set-volume gpu-video--volume gpu-video--frame))
  (gpu-video--draw-controls (current-buffer)))

(defun gpu-video-volume-up ()
  "Raise the audio volume by 2% of the maximum."
  (interactive)
  (gpu-video--set-volume (+ gpu-video--volume 0.02)))

(defun gpu-video-volume-down ()
  "Lower the audio volume by 2% of the maximum."
  (interactive)
  (gpu-video--set-volume (- gpu-video--volume 0.02)))

(defun gpu-video-toggle-mute ()
  "Mute or unmute the audio."
  (interactive)
  (setq gpu-video--muted (not gpu-video--muted))
  (when (frame-live-p gpu-video--frame)
    (gpu-video-mute gpu-video--muted gpu-video--frame))
  (gpu-video--draw-controls (current-buffer)))

(defun gpu-video-step-forward (&optional n)
  "Pause and step N frames forward (N defaults to 1)."
  (interactive "p")
  (when (and (frame-live-p gpu-video--frame)
             (gpu-video-step (or n 1) gpu-video--frame))
    (setq gpu-video--paused t))
  (gpu-video--draw-controls (current-buffer)))

(defun gpu-video-step-backward (&optional n)
  "Pause and step N frames backward (N defaults to 1)."
  (interactive "p")
  (gpu-video-step-forward (- (or n 1))))

(defun gpu-video--fit (buf win frame)
  "Size and position BUF's video rectangle inside WIN on FRAME.
Fits the window width, keeping the video's natural aspect ratio when known.
The placeholder of the video is lower than the video itself if
`gpu-video-controls-inside' is non-nil, so that the controls are below
the placeholder in any case.  WIN is the selected window."
  (with-current-buffer buf
    (let* ((edges (window-inside-pixel-edges win))
           (wpix (- (nth 2 edges) (nth 0 edges)
                    (if display-line-numbers (line-number-display-width t) 0)
                    ;; Without a fringe, a column is for the truncation glyph.
                    (if (zerop (nth 1 (window-fringes win)))
                        (default-font-width)
                      0)))
           (hpix (- (nth 3 edges) (nth 1 edges)))
           (ch (default-font-height))
           ;; A line and some space above and below it.
           (controls (+ (max ch gpu-video--bar-height) 8))
           (inside gpu-video-controls-inside)
           (avail-h (max 16 (if inside hpix (- hpix controls))))
           (natural (gpu-video-size frame))
           (aspect (if (and natural (> (cdr natural) 0))
                       (/ (float (car natural)) (cdr natural))
                     (/ 16.0 9.0)))
           (tw (max 1 wpix))
           (th (max 1 (round (/ tw aspect)))))
      (when (> th avail-h)
        (setq th avail-h
              tw (max 1 (round (* th aspect)))))
      (setq gpu-video--width tw
            gpu-video--height th
            ;; A narrow video has wider controls, if the window has room.
            gpu-video--controls-width
            (max tw (min wpix (* 45 (default-font-width)))))
      (when-let* ((p (marker-position gpu-video--vid-marker))
                  (space `(space :width (,tw)
                                 :height (,(max 1 (if inside
                                                      (- th controls)
                                                    th)))))
                  ((not (equal space (get-text-property p 'display)))))
        (with-silent-modifications
          (put-text-property p (1+ p) 'display space)))
      (let ((vis (pos-visible-in-window-p gpu-video--vid-marker win t)))
        (unless (if (and vis (listp vis))
                    (let ((y (+ (nth 1 edges) (nth 1 vis))))
                      (when (and inside gpu-video--drawn)
                        (setf (nth 3 edges)
                              ;; An empty rectangle would mean no clipping.
                              (max (1+ (nth 1 edges))
                                   (min (nth 3 edges) (+ y (- th controls))))))
                      (gpu-video-move (+ (nth 0 edges) (nth 0 vis)) y
                                      tw th edges frame))
                  (gpu-video-move 0 -32768 tw th nil frame))
          ;; The frame has lost its video, as after a reset of the GPU.
          ;; Have `gpu-video--sync' open it again.
          (set-frame-parameter frame 'gpu-video-owner nil))))))

;; The owner is a buffer, which a saved desktop cannot restore.
(add-to-list 'frameset-filter-alist '(gpu-video-owner . :never))

(defun gpu-video--claim (buf frame)
  "Open BUF's video on FRAME and record BUF as the frame's video owner.
If the video cannot be opened, stop BUF's playback and say so."
  (with-current-buffer buf
    (if (gpu-video-open gpu-video--file 0 -32768
                        (max 1 gpu-video--width) (max 1 gpu-video--height)
                        t frame)
        (progn
          (gpu-video-set-speed gpu-video--speed frame)
          (gpu-video-set-volume gpu-video--volume frame)
          (gpu-video-mute gpu-video--muted frame)
          (set-frame-parameter frame 'gpu-video-owner buf)
          (setq gpu-video--paused nil))
      ;; Opening closed the frame's previous player.
      (set-frame-parameter frame 'gpu-video-owner nil)
      (gpu-video--teardown buf)
      (message "Cannot play %s" gpu-video--file))))

(defun gpu-video--show-error (buf reason)
  "Stop BUF's playback and show REASON, a string, below the video."
  (gpu-video--teardown buf)
  (with-current-buffer buf
    (let ((inhibit-read-only t)
          (buffer-file-name nil))
      (save-excursion
        (goto-char gpu-video--ctrl-start)
        (delete-region (point) (point-max))
        (insert (format "Cannot play %s: %s\n" gpu-video--file reason)))
      (setq gpu-video--ctrl-start nil)
      (set-buffer-modified-p nil))))

(defun gpu-video--note-command ()
  "Show the controls inside the video for a while."
  (setq gpu-video--active (float-time)))

(defun gpu-video--note-mouse (win)
  "Show the controls inside the video for a while if the mouse moved in WIN."
  (let ((mouse (mouse-pixel-position)))
    (unless (equal mouse gpu-video--mouse)
      (pcase-let ((`(,left ,top ,right ,bottom) (window-pixel-edges win))
                  (`(,frame ,x . ,y) mouse))
        (when (and gpu-video--mouse x y
                   (eq frame (window-frame win))
                   (<= left x right) (<= top y bottom))
          (gpu-video--note-command)))
      (setq gpu-video--mouse mouse))))

(defun gpu-video--sync (buf)
  "Drive playback for BUF: claim, position and redraw as needed.
Runs on the per-buffer timer.  There is one video player per frame: with
several video buffers visible, the one selected last plays."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((frame gpu-video--frame)
             (win (and (frame-live-p frame) (get-buffer-window buf frame)))
             (owner (and win (frame-parameter frame 'gpu-video-owner))))
        (cond
         ((not (frame-live-p frame))
          (gpu-video--teardown buf))
         ((not (gpu-frame-enabled-p frame))
          ;; Startup turns the backend on after it visits the files on
          ;; the command line and restores a saved desktop.  Wait for it.
          nil)
         ((and win
               (or (eq owner buf)
                   (eq buf (window-buffer (frame-selected-window frame)))
                   (not (and (buffer-live-p owner)
                             (get-buffer-window owner frame)))))
          (unless (eq owner buf)
            (gpu-video--claim buf frame))
          (if-let* ((reason (gpu-video-error frame)))
              (gpu-video--show-error buf reason)
            ;; What measures text uses the selected window.
            (with-selected-window win
              (gpu-video--fit buf win frame)
              (let ((now (float-time)))
                (when (> (- now gpu-video--last-draw) 0.2)
                  (setq gpu-video--last-draw now)
                  (when gpu-video-controls-inside
                    (gpu-video--note-mouse win))
                  (gpu-video--draw-controls buf))))))
         ((eq (frame-parameter frame 'gpu-video-owner) buf)
          ;; We own the player but are not visible: park it off-screen.
          (gpu-video-move 0 -32768
                          (max 1 gpu-video--width) (max 1 gpu-video--height)
                          nil frame)))))))

(defun gpu-video--teardown (buf)
  "Stop playback and free the player for BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (timerp gpu-video--timer)
        (cancel-timer gpu-video--timer))
      (setq gpu-video--timer nil)
      (let ((frame gpu-video--frame))
        (when (and (frame-live-p frame)
                   (eq (frame-parameter frame 'gpu-video-owner) buf))
          (gpu-video-close frame)
          (set-frame-parameter frame 'gpu-video-owner nil))))))

(defun gpu-video--setup ()
  "Lay out the video buffer and start playback."
  (let ((inhibit-read-only t)
        (file (buffer-file-name)))
    (unless file
      (error "Buffer is not visiting a file"))
    (setq gpu-video--file file
          gpu-video--frame (selected-frame)
          gpu-video--width 16
          gpu-video--height 16)
    (buffer-disable-undo)
    (erase-buffer)
    (insert (propertize " "
                        'display '(space :width (16) :height (16))
                        'gpu-video t))
    (setq gpu-video--vid-marker (copy-marker (1- (point))))
    (insert (propertize "\n" 'line-spacing 4))
    (setq gpu-video--ctrl-start (copy-marker (point) nil)
          gpu-video--drawn nil)
    (gpu-video--note-command)
    (gpu-video--draw-controls (current-buffer))
    ;; If point were below the video, a window that gets smaller would
    ;; scroll the video out of view.
    (goto-char (point-min))
    (set-buffer-modified-p nil)
    (setq gpu-video--timer
          (run-at-time 0 0.04 #'gpu-video--sync (current-buffer)))))

(defun gpu-video--revert (&rest _)
  "Open the visited video file again, as `revert-buffer-function'."
  (unless (file-readable-p buffer-file-name)
    (error "Cannot read %s" buffer-file-name))
  (set-visited-file-modtime)
  (gpu-video-mode)
  t)

(defun gpu-video--refuse-save ()
  "Signal an error if the buffer does not hold the contents of its file."
  (unless find-file-literally
    (user-error "Saving buffer `%s' would destroy the video" (buffer-name))))

(defun gpu-video--setup-unsupported ()
  "Show a notice when inline video playback is not available."
  (let ((inhibit-read-only t))
    (buffer-disable-undo)
    (erase-buffer)
    (insert
     (cond
      ((not (display-graphic-p))
       "Video playback needs a graphical frame.

Revert this buffer from one with M-x revert-buffer.")
      ((and (fboundp 'gpu-video-available-p) (not (gpu-video-available-p)))
       "Video playback needs libmpv, the library of the media player mpv.

Install mpv, or its library if your system has a separate package for it,
then revert this buffer with M-x revert-buffer.")
      (t
       "Video playback requires the GPU backend.

Enable it with M-x gpu-enable, then revert this buffer
with M-x revert-buffer.")))
    (set-buffer-modified-p nil)))

(defvar gpu-video-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "SPC") #'gpu-video-toggle-play)
    (define-key m (kbd "<left>") #'gpu-video-seek-backward)
    (define-key m (kbd "<right>") #'gpu-video-seek-forward)
    (define-key m (kbd "<up>") #'gpu-video-seek-long-forward)
    (define-key m (kbd "<down>") #'gpu-video-seek-long-backward)
    (define-key m (kbd "S-<right>") #'gpu-video-seek-short-forward)
    (define-key m (kbd "S-<left>") #'gpu-video-seek-short-backward)
    (define-key m (kbd "<") #'gpu-video-seek-start)
    (define-key m (kbd "M-<") #'gpu-video-seek-start)
    (define-key m (kbd "<home>") #'gpu-video-seek-start)
    (define-key m (kbd "p") #'gpu-video-toggle-play)
    (define-key m (kbd "f") #'toggle-frame-fullscreen)
    (define-key m (kbd "]") #'gpu-video-faster)
    (define-key m (kbd "[") #'gpu-video-slower)
    (define-key m (kbd "}") #'gpu-video-double-speed)
    (define-key m (kbd "{") #'gpu-video-halve-speed)
    (define-key m (kbd "DEL") #'gpu-video-reset-speed)
    (define-key m (kbd "0") #'gpu-video-volume-up)
    (define-key m (kbd "9") #'gpu-video-volume-down)
    (define-key m (kbd "m") #'gpu-video-toggle-mute)
    (define-key m (kbd ".") #'gpu-video-step-forward)
    (define-key m (kbd ",") #'gpu-video-step-backward)
    m)
  "Keymap for `gpu-video-mode'.")

;;;###autoload
(define-derived-mode gpu-video-mode special-mode "GPU-Video"
  "Major mode that plays a video file on the GPU.
The video autoplays and loops, with play/pause and a clickable timeline.

\\{gpu-video-mode-map}"
  (setq-local cursor-type nil
              truncate-lines t
              create-lockfiles nil
              buffer-offer-save nil
              revert-buffer-function #'gpu-video--revert
              buffer-stale-function #'ignore)
  (auto-save-mode -1)
  ;; This stays when the major mode changes.
  (add-hook 'write-file-functions #'gpu-video--refuse-save nil t)
  (add-hook 'post-command-hook #'gpu-video--note-command nil t)
  (add-hook 'kill-buffer-hook
            (lambda () (gpu-video--teardown (current-buffer))) nil t)
  (add-hook 'change-major-mode-hook
            (lambda ()
              (gpu-video--teardown (current-buffer))
              (kill-local-variable 'revert-buffer-function))
            nil t)
  ;; Startup turns the backend on after it visits the files on the
  ;; command line and restores a saved desktop, unless EMACS_GPU_DISABLE
  ;; is set (`common-win--enable-gpu').
  (if (and (fboundp 'gpu-video-open) (fboundp 'gpu-backend-p) (gpu-backend-p)
           (display-graphic-p)
           (or (gpu-frame-enabled-p)
               (member (getenv "EMACS_GPU_DISABLE") '(nil "")))
           (gpu-video-available-p))
      (gpu-video--setup)
    (gpu-video--setup-unsupported)))

(defun gpu-video--auto-mode-p (file)
  "Non-nil if `auto-mode-alist' selects `gpu-video-mode' for FILE.
Matches upper and lower case as `set-auto-mode' does."
  (let ((lookup (lambda (fold)
                  (let ((case-fold-search fold))
                    (assoc-default file auto-mode-alist #'string-match)))))
    (eq (if (file-name-case-insensitive-p file)
            (funcall lookup t)
          (or (funcall lookup nil)
              (and auto-mode-case-fold (funcall lookup t))))
        'gpu-video-mode)))

(defun gpu-video--skip-read-p (file)
  "Non-nil if visiting FILE should leave its contents unread.
That is when FILE is readable, is not being read literally, and
`auto-mode-alist' selects `gpu-video-mode' for the name it is visited
under."
  (and (not (eq coding-system-for-read 'no-conversion))
       (file-readable-p file)
       (gpu-video--auto-mode-p
        (if find-file-visit-truename (file-truename file) file))))

(defun gpu-video--file-handler (operation &rest args)
  "Visit video files without reading them into the buffer.
Handles `insert-file-contents' (OPERATION) with ARGS: when it visits a
file that `gpu-video--skip-read-p' accepts, insert nothing and only
record the visited file.  The player reads the file itself."
  (pcase-let ((`(,file ,visit ,_beg ,_end ,replace) args))
    (if (and visit
             (not find-file-literally)
             (gpu-video--skip-read-p file))
        (progn
          (when replace
            ;; As in `insert-file-contents': emptying the buffer must
            ;; not ask whether to edit a file that changed on disk.
            (let ((buffer-file-name nil))
              (delete-region (point-min) (point-max))))
          (setq buffer-file-name file)
          (set-visited-file-modtime)
          (list file 0))
      (let ((inhibit-file-name-handlers
             (cons 'gpu-video--file-handler
                   (and (eq inhibit-file-name-operation operation)
                        inhibit-file-name-handlers)))
            (inhibit-file-name-operation operation))
        (apply operation args)))))

(put 'gpu-video--file-handler 'operations '(insert-file-contents))

(defun gpu-video--large-file-ok-p (_size op-type filename &optional offer-raw)
  "Return non-nil to skip the large-file question for a video.
Used as `:before-until' advice on `abort-if-file-too-large', whose
arguments OP-TYPE, FILENAME and OFFER-RAW it receives.  Applies to
visits that are not literal and leave FILENAME unread."
  (and offer-raw
       (equal op-type "open")
       (eq (find-file-name-handler (expand-file-name filename)
                                   'insert-file-contents)
           'gpu-video--file-handler)
       (gpu-video--skip-read-p filename)))

(advice-add 'abort-if-file-too-large :before-until
            #'gpu-video--large-file-ok-p)

(defun gpu-video-register-auto-mode ()
  "Register `gpu-video-mode' for the extensions in `gpu-video-file-extensions'.
Adds an entry to `auto-mode-alist', and one to `file-name-handler-alist'
that visits such files without reading their contents."
  (setq auto-mode-alist
        (rassq-delete-all 'gpu-video-mode auto-mode-alist))
  (setq file-name-handler-alist
        (rassq-delete-all 'gpu-video--file-handler file-name-handler-alist))
  (when (and gpu-video-file-extensions (fboundp 'gpu-video-open))
    (push (cons (concat "\\.\\(?:"
                        (mapconcat #'regexp-quote gpu-video-file-extensions "\\|")
                        "\\)\\'")
                'gpu-video-mode)
          auto-mode-alist)
    (push (cons (concat "\\."
                        (regexp-opt (append gpu-video-file-extensions
                                            (mapcar #'upcase
                                                    gpu-video-file-extensions)))
                        "\\'")
                'gpu-video--file-handler)
          file-name-handler-alist)))

;;;###autoload
(add-to-list 'auto-mode-alist
             (cons (if (featurep 'ns)
                       "\\.\\(?:mp4\\|mov\\|m4v\\|3gp\\)\\'"
                     "\\.\\(?:mp4\\|mov\\|m4v\\|3gp\\|mkv\\|webm\\|avi\\|ogv\\|mpe?g\\|wmv\\|flv\\)\\'")
                   'gpu-video-mode))

;; Refresh the mapping from `gpu-video-file-extensions' when this file loads.
(gpu-video-register-auto-mode)

;; ---------------------------------------------------------------------------
;; Startup integration

(defun gpu--maybe-enable-on-startup (&optional frame)
  "Enable the backend on FRAME (or the selected frame) if configured.
See `gpu-enable-on-startup'."
  (when (and gpu-enable-on-startup
             (fboundp 'gpu-backend-p)
             (gpu-backend-p))
    (let ((f (or frame (selected-frame))))
      ;; New frames pass through here mid-creation; tooltip/child/TTY
      ;; frames must not abort frame creation with an error.
      (when (display-graphic-p f)
        (ignore-errors (gpu-enable f))))))

(add-hook 'after-make-frame-functions #'gpu--maybe-enable-on-startup)

;; ---------------------------------------------------------------------------
;; Minor mode

(defvar gpu-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c m e") #'gpu-enable)
    (define-key map (kbd "C-c m s") #'gpu-status)
    (define-key map (kbd "C-c m c") #'gpu-set-cursor)
    (define-key map (kbd "C-c m a") #'gpu-toggle-animations)
    map)
  "Keymap for `gpu-mode'.")

;;;###autoload
(define-minor-mode gpu-mode
  "Minor mode for GPU backend configuration.
Provides keybindings and ensures the backend is configured.

\\{gpu-mode-map}"
  :lighter " GPU"
  :keymap gpu-mode-map
  :global t
  (if gpu-mode
      (when gpu-enable-on-startup
        (gpu--maybe-enable-on-startup))
    nil))


;; ---------------------------------------------------------------------------
;; Backward compatibility: the public API used the mtl- prefix up to 0.1.0.

(define-obsolete-function-alias 'mtl-enable #'gpu-enable "0.2")
(define-obsolete-function-alias 'mtl-status #'gpu-status "0.2")
(define-obsolete-function-alias 'mtl-toggle-animations #'gpu-toggle-animations "0.2")
(define-obsolete-function-alias 'mtl-set-cursor #'gpu-set-cursor "0.2")
(define-obsolete-function-alias 'mtl-video-insert #'gpu-video-insert "0.2")
(define-obsolete-function-alias 'mtl-video-stop #'gpu-video-stop "0.2")

(provide 'mtl)   ;; (require 'mtl) keeps working
(provide 'gpu)

;;; gpu.el ends here
