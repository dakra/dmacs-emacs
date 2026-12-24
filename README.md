# dmacs

This branch is GNU Emacs `master` with a few experimental commits on top:
a GPU display backend, with Metal on macOS (Cocoa/NS) and with OpenGL on
GNU/Linux (GTK 3 on X11, and PGTK on Wayland), and fixes to GNU Emacs's
own code.  The commits are rebased onto `master` from time to time, so
expect the history of this branch to be rewritten.

The upstream README is in the file `README`.

## Commits on top of master

In order, oldest first:

- **Keep the image transform across canvas-refresh on NS**:
  a canvas image keeps its `:scale` (and smoothing) after
  `canvas-refresh`.
- **Refresh canvas images faster on NS**: a `canvas-refresh` of a large
  canvas takes about a sixth of the time.
- **Honor SBEG..SEND in 'replace-region-contents' fallback**:
  with a SOURCE of the form `[SBUF SBEG SEND]`,
  `replace-region-contents` inserts only that range when the comparison
  times out, not the whole source buffer.
- **Make single-char-property scans skip unrelated changes**:
  `next-single-char-property-change` and its `previous-` variant take
  time in proportion to the changes of the property asked for, not to
  those of every text property and overlay on the way.
- **Recompute composition stop after skipping invisible text**:
  a composition before or inside invisible text does not disturb the
  columns that `current-column`, `move-to-column` and `compute-motion`
  count for the text after it.
- **Cross invisible text in one step in motion and redisplay**:
  moving over hidden text (folds in Org, outline, hideshow, Magit)
  takes one step per stretch of hidden text, however many faces or
  other properties change inside it: forward and backward, in the line
  motion commands and in redisplay.
- **Notice changes of a face's ':inherit' attribute**:
  setting a face's `:inherit` attribute to nil updates the display, and
  setting it to the value it already has does not redisplay the frame.
- **Free realized faces only when a face change requires it**:
  changing an attribute of a named face redisplays the frame's windows
  but keeps the realized faces and the glyphs on screen that do not
  change, unless a basic face, a fringe bitmap's face, a face remapping
  or a mouse highlight depends on the face.
- **Eglot: don't scan semantic tokens from buffer start per chunk**:
  painting the semantic tokens from a language server takes about the
  same time anywhere in a buffer.  The tokens before the text being
  fontified are gone through once for each answer of the server and
  each change of the text, not once for every chunk of text.
- **Give the drag events of xt-mouse an event kind**:
  in a text terminal, a mouse drag that starts on a mode line or a
  window border runs the binding for that place, not the one for the
  text area.
- **Keep the button press across wheel events in xt-mouse**:
  in a text terminal, a mouse button that is released after the wheel
  was turned ends the drag that its press began, and sets the region,
  instead of being a new click at the place of the release.
- **Signal an error when reading from a marker without buffer**:
  `read` from a marker that points nowhere signals an error instead of
  crashing.
- **Signal an error for an undefined coding system of a process**:
  making a process with a unibyte buffer and an undefined coding system
  signals an error instead of crashing.
- **Fix problems with characters that Big5 and Shift JIS lack**:
  `encode-big5-char` and `encode-sjis-char` signal an error for a
  character without a code, such as an emoji, instead of crashing, and
  the characters of the second plane of JISX0213 have their own codes in
  Shift JIS.
- **Fix 'mapconcat' when the function shortens the list**:
  `mapconcat` with a function that shortens the list neither crashes nor
  adds separators.
- **Fix 'buffer-line-statistics' for a line that contains the gap**:
  `buffer-line-statistics` counts all lines, wherever the gap is.
- **Handle killed buffers in primitives that read the text**:
  primitives that read the text of a buffer signal an error for a killed
  one instead of crashing.
- **Restore the buffer in 'bidi-find-overridden-directionality'**:
  `bidi-find-overridden-directionality` leaves the current buffer alone.
- **Let Lisp code print while an object is being printed**:
  `print-unreadable-function`, output functions and change hooks can
  print, and change the object that is being printed, without wrong output
  or a crash.
- **Check the arguments of primitives that crashed**:
  a number of primitives signal an error for an argument of the wrong type
  instead of crashing.
- **Don't crash on a 'user-error' without data**:
  a command that signals a `user-error` without data does not crash Emacs.
- **Let Lisp code read while an object is being read**:
  input functions and the lookup of `\N{...}` names can call `read` or
  load a file while an object is being read.
- **Fix text properties when a buffer becomes multibyte**:
  `set-buffer-multibyte` keeps text properties in place when one changes
  inside a multibyte character, and does not corrupt them.
- **Don't crash or hang on a face reference that contains itself**:
  a `face` property that contains itself neither crashes Emacs nor makes
  redisplay loop.
- **Detect face inheritance cycles that go through a list**:
  setting a face's `:inherit` to a list of faces signals an error if the
  face inherits from itself that way.
- **Check the types of the suffixes in 'get-load-suffixes'**:
  a wrong value in `load-suffixes` signals an error instead of crashing.
- **Don't abort when another thread closes a descriptor**:
  Emacs does not abort when a thread closes the descriptors of a process
  while another one waits for output.
- **Don't draw text twice in a row cut off at the top of a window**:
  text in a row that is cut off at the top of a window, as in pixel
  scrolling, does not get darker with each change in the window.
- **Erase a hollow cursor without erasing its surroundings**:
  the cursor of a window that is not selected does not take letters or a
  part of the header line with it when it goes.
- **Tell tree-sitter the right length of an inserted unibyte string**:
  a tree-sitter parser stays in step with the buffer after raw bytes are
  inserted from a unibyte string.
- **Don't parse all text as HTML in 'markdown-ts-mode'**: typing in a
  Markdown file of 200 KB takes about a tenth of the time, and text such as
  `<kbd>` in a code span is not highlighted as HTML.
- **Make highlighting of long tables fast in 'toml-ts-mode'**: typing in a
  TOML file with a table of hundreds of entries is not slow.
- **Allow change hooks to modify the text that is about to change**:
  functions in `before-change-functions`, `after-change-functions` and the
  hooks in text properties can edit, narrow or kill the buffer without
  corrupting its text or crashing Emacs.
- **Set the ASCII values too in 'fillarray' on a char-table**:
  `fillarray` on a char-table sets the values of the ASCII characters too.
- **Signal 'excessive-lisp-nesting' from byte-code**:
  a deep recursion in byte-compiled code signals the documented error.
- **Accept a decimal size in GTK-style font names**:
  a font name such as `Menlo 13.5` gives the size 13.5, not a font family
  of that name.
- **Fix two kinds of SOURCE in 'replace-region-contents'**:
  `replace-region-contents` works with a part of the same buffer, an
  indirect buffer of it, and a marker as the end of the part.
- **Recognize invisible text after a composition**:
  columns and lines are counted right when a composition comes before
  invisible text.
- **Don't return an outdated value from 'current-column'**:
  `current-column` notices changes of `tab-width`, the overlays and the
  other things that a column depends on.
- **Make one kill in 'copy-matching-lines' and 'kill-matching-lines'**:
  with 10,000 matches they take milliseconds instead of seconds.
- **Make the generic Imenu index faster with many items**:
  an index with thousands of items takes less than half of the time.
- **Remove duplicate nil elements in 'seq-uniq' with TESTFN**:
  `seq-uniq` with a test function keeps only one nil.
- **Make the set functions of seq.el faster on long sequences**:
  `seq-uniq`, `seq-union`, `seq-intersection`, `seq-difference` and
  `seq-group-by` take time in proportion to the length of the sequences
  with the usual test functions.
- **Don't scan the whole buffer for ElDoc between top-level forms**:
  moving between the top-level forms of a long Emacs Lisp file does not
  parse the whole buffer.
- **Read each file of a diff once for its highlighting**: `M-x diff`
  reads each of the two files once, not for every hunk.
- **Refontify Elisp buffers only after loading a macro**:
  loading a file that defines no new macro does not fontify all Emacs Lisp
  buffers again.
- **Skip only the undefined faces in 'face-attribute'**:
  `face-attribute` with an INHERIT list goes on after an undefined face.
- **Recognize a remapped mode that enables a minor mode**:
  a remapped major mode does not run twice in a file whose local variables
  specify a minor mode.
- **Fix 'next-line' with 'track-eol' to a line with an ellipsis**:
  `next-line` stays at the end of the line when the next one ends in an
  ellipsis.
- **Recognize a double click with motion reports in xt-mouse**:
  in a text terminal that reports the motion of the mouse, a double click
  works.
- **Return a drag event when it ends on a mode line in xt-mouse**:
  in a text terminal, a mouse drag from the text to the mode line, the
  menu bar or the tab bar does not set the mark.
- **Lay out the text of a window only once in 'try_window'**:
  a full redisplay of a window takes up to half of the time less.
- **Find open fonts whose driver chose the size**:
  faces that are realized again reuse the open fonts, also with the
  default font of `emacs -Q` on NS.
- **Fix byte positions after 'transpose-regions'**:
  text with characters of different byte length can be read and changed
  after `transpose-regions`.
- **Don't copy changed text when undo is disabled**:
  `translate-region` and `subst-char-in-region` do not copy the text for
  an undo list that is disabled.
- **Make wide ranges faster in 'skip-chars-forward'**:
  `skip-chars-forward` with a range of many non-ASCII characters is fast
  on ASCII text.
- **Move over many characters at a time to an LSP column in Eglot**:
  moving to a column that a language server reported is fast on long
  lines.
- **Keep the region when a mouse drag ends on the mode line**:
  a drag that starts in the text and ends on the mode line keeps the text
  selected.
- **Don't take point from an old glyph row when a header line appears**:
  point does not jump to an unrelated position, which could be beyond the
  end of the buffer and crash Emacs, when a window gets a header line and
  a new start at the same time.
- **Don't loop in redisplay when the window start cannot move**:
  Emacs does not hang when a line that is almost as tall as the window,
  such as one with an image, comes after an overlay string with a newline
  and `scroll-conservatively` or `scroll-step` is set.
- **Don't crash when a row starts in a string before invisible text**:
  moving point in a truncated line, or changing it, does not crash Emacs
  when an overlay string starts the invisible text at its beginning.
- **Don't crash when a screen line starts in an ellipsis**:
  a folded line in a buffer with non-ASCII text does not abort Emacs.
- **Go on in the right one of several overlay strings**:
  point is in the right column of a scrolled line after several overlay
  strings at one position.
- **Show a window start in bidi text like the rest of its line**:
  a window that starts at a Hebrew or Arabic word shows the line's number
  and joins the letters.
- **Don't start a window at the end of its buffer**:
  a window that gets wider while it shows the end of a long last line does
  not become empty.
- **Truncate right-to-left lines by whole characters on terminals**:
  double-width characters at the edge of a right-to-left line do not shift
  the screen line of a terminal or crash Emacs.
- **Don't break a word before a double-width character on terminals**:
  `word-wrap` moves Chinese or Japanese text to the next line in the same
  way whether or not one column is left at the edge.
- **Don't write half of a double-width character to a terminal**:
  text with double-width characters is intact after a menu over it is
  closed.
- **Don't loop over a tab in a narrow window with line numbers**:
  text after a tab is visible in a terminal window of about ten columns,
  and moving over it does not hang Emacs.
- **Don't keep screen lines that start at another place in a string**:
  editing a line with an overlay string of several lines does not crash
  Emacs or hide a part of the string.
- **Don't redisplay bidi text from an outdated position**:
  typing in long lines that mix text directions, such as a Hebrew comment
  in a program, shows the right text.
- **Update the line numbers below an inserted or deleted line**:
  `display-line-numbers` shows the right numbers after `RET` or `C-k` in
  programming modes, also with the default faces.
- **Don't read past the rows in 'window-lines-pixel-dimensions'**:
  the function stops at the last row of the window.
- **Draw the last pixel of the border between windows**:
  the vertical border between two windows reaches the mode line.
- **Don't scroll bidi text when a window is displayed again**:
  a window with a large `scroll-conservatively` does not move by itself
  when its first line has Hebrew or Arabic text.
- **Scroll less past point when lines have different heights**:
  a window with a large `scroll-conservatively` does not scroll several
  lines too far when lines have different heights.
- **Draw the cursor over a mouse highlight in its own row**:
  a mouse highlight over a right-to-left line shows one cursor, not two.
- **Remove the arrows of an old message from the fringes**:
  a short message after one of several lines leaves no arrow behind.
- **Don't move point out of a narrowed region in 'move-to-column'**:
  point stays inside the narrowing, also when text with a `display`
  property crosses its end, as when commenting a region with folds.
- **Fix a freeze when scrolling down with only hidden text above**:
  `scroll-down-command` does not hang when all text above the window is
  hidden and an overlay string of several lines comes after it.
- **Fix errors of CC Mode with an open string outside the narrowing**:
  indenting a comment in a file with an unterminated string elsewhere does
  not signal an error and switch off the change hooks of the buffer.
- **Update the mode line's line number when point crosses hidden lines**:
  the mode line shows the right line after `C-e` or `C-a` on a fold.
- **Erase the left overhang of a glyph also in rows of equal length**:
  scrolling a line horizontally by one column leaves no part of a ligature
  behind.
- **Erase the hollow cursor when a window is no longer hscrolled**:
  moving from an empty line in a horizontally scrolled window does not
  leave a second cursor behind.
- **Redisplay other windows after scrolling them horizontally**:
  side-by-side windows on a buffer with long truncated lines and line
  numbers do not keep showing the text at the old position.
- **Don't show a line of an overlay string twice after scrolling**:
  code lenses, inline suggestions, errors below a line and inlay hints are
  intact after `C-n` or `C-p` scrolls the window, and the cursor is on the
  right line.
- **Put the cursor on the text below a 'before-string' that ends a line**:
  after scrolling back with `M-v`, the cursor is not at the end of a code
  lens above point's line.
- **Don't get stuck below a string in front of invisible text**: `C-p`
  gets past a code lens above an Org link or a Markdown heading with hidden
  markup (bug#82151).
- **Look up file names less often in 'file-in-directory-p'**:
  `file-in-directory-p` takes a third of the time for a file inside the
  directory.  Magit calls it twice for each hunk that it highlights.
- **Refine diff hunks without temporary files and processes**:
  Diff mode, Magit and Smerge mode find the changed words of a hunk in
  Emacs itself instead of running `diff` for every change, which takes a
  fifth to a tenth of the time for the hunks of a usual commit.
- **Set syntax properties again after an interruption**:
  strings and comments are still recognized after `C-g`, or a key typed
  while a completion package computes, stopped `syntax-propertize`.
- **Don't ignore a quit while C code computes syntax properties**:
  the first `C-g` stops `forward-sexp` and similar commands in a large
  buffer that is not highlighted yet.
- **Don't look for whitespace-sensitive tags if there are none**:
  `indent-region` in `sgml-mode` takes time in proportion to the size of
  the region, not to its square.
- **Make 'sgml-pretty-print' fast on long lines**:
  formatting 7 KB of XML without newlines in `nxml-mode` takes 0.4
  seconds instead of ten, and the time no longer grows with the square of
  the size.
- **Block input while the default face is replaced**:
  switching off a theme does not crash a Cairo build when a frame appears
  at the same moment.
- **Don't quit while the size of a frame is adjusted**:
  `C-g` at the moment when the menu bar appears does not crash GTK builds,
  and a frame has the right size after `C-g` while the tool bar is removed.
- **PGTK: Return the focus from a child frame to its parent**:
  on Wayland, Emacs still receives keys after a child frame that had the
  focus was hidden, such as the popup of `diff-hl`, and
  `select-frame-set-input-focus` works for the parent.
- **NS: Load the names of all colors at startup**:
  `list-colors-display` and the completion of color names offer all
  colors, also if the machine that built Emacs could not provide them.
- **NS: Support 'toolkit-theme'**:
  on macOS, `toolkit-theme` tells whether the system is in dark mode, and
  `toolkit-theme-set-functions` is run at startup and when that changes.
  The names from emacs-plus, `ns-system-appearance` and
  `ns-system-appearance-change-functions`, are obsolete aliases.
- **NS: Add the frame parameter 'undecorated-round'**:
  a frame with this parameter has no title bar, but keeps its round
  corners.  It works like the one that Boris Buliga added to emacs-plus.
- **Keep redisplay optimizations after a temporary narrowing**:
  when Lisp code narrows the buffer for a moment before it changes the
  text, as `count-lines` does, only the changed lines are laid out
  again.  Typing in C buffers is one such case.
- **Redisplay only the changed lines in windows that are not selected**:
  new text in another window, such as the output of a program, does not
  lay out that window in full.
- **Search only the commands when completing in 'M-x'**:
  with many packages loaded, completion reacts faster to each character
  typed after `M-x`.
- **Complete the names in 'C-h f' and 'C-h v' faster**:
  the candidates of `C-h f` and `C-h v` take a tenth of the time.
- **Remember the repository URL for 'bug-reference-mode' per directory**:
  once the URL is found, opening other files of the directory with
  `bug-reference-prog-mode` runs no Git commands for it.
- **NS: Turn App Nap off by default**:
  macOS no longer slows Emacs and delays its timers while it is in the
  background.  To turn App Nap back on, run
  `defaults write org.gnu.Emacs NSAppSleepDisabled -bool NO` and restart
  Emacs.
- **Add a Metal GPU display backend for macOS**:
  a GPU renderer for Cocoa frames, imported from the
  [emacs-gpu](https://github.com/tanrax/emacs-gpu) fork by Andros
  Fenollosa (Metal driver only).  It adds cursor animations and buffer
  cross-fades, configured through `lisp/gpu.el`.
- **Metal: add a smear cursor animation**:
  the `smear` value of `gpu-cursor-animation`, which stretches the
  cursor from the old cell into the new one.
- **Metal: support translucent backgrounds**:
  the `alpha-background`, `ns-alpha-elements` and `ns-background-blur`
  frame parameters.
- **Metal: fix crashes, scrambled text and cursor glitches**:
  fixes for the three commits above.  Deleting a child frame and starting
  `emacs --daemon` no longer crash, text no longer turns into wrong glyphs
  when the glyph atlas fills up or a font is reopened, characters shown as
  a hex-code or acronym box are no longer blank, text in a face with a box
  sits inside the box, emoji have their full size, fonts without an italic
  or bold variant are slanted or emboldened like on NS, ink that reaches
  out of a character's cell (the end of an italic run, a swash) is no
  longer cut off, a ligature stays complete under the box cursor,
  characters that the font lacks show its placeholder box, underlines
  follow the underline options like on NS, text is as bold and placed as
  exactly as there, images show the underline of their face and a box
  cursor, the box cursor on a tab is one column wide, a frame that comes
  to a display with another scale factor draws at that scale, the internal
  border of a frame is drawn, a child frame keeps its text when the echo
  area changes height, switching windows plays the cursor animation once,
  scrolling no longer leaves a stale cursor box behind, canvas images
  update after `canvas-refresh`, a black cursor keeps its color,
  `ns-alpha-default` applies behind text, and faces with a `:stipple` (the
  bars of indent-bars) and xwidgets are drawn.
- **Metal: draw a border around the selected window**:
  the selected window of the focused frame is outlined, see
  `gpu-window-border-width` and `gpu-window-border-color`.
- **Metal: pace presents by the display refresh**:
  redisplay no longer waits for a free drawable, so code that calls
  `message` in a loop is not slowed down by the GPU.
- **Metal: add a present latency log**:
  `M-x gpu-latency-report` shows how long key presses and redisplay take
  to reach the screen.
- **Metal: present from a compositor thread**:
  a separate thread shows the frames and runs the cursor animations,
  cross-fades and inline video.  They keep running while Lisp is busy,
  and an idle Emacs no longer wakes up for them.
- **Metal: shorten the smear for short cursor moves**:
  the `smear` cursor takes less time for moves of less than 100 pixels.
- **Metal: dim the windows other than the selected one**:
  an optional overlay on the other windows of the focused frame, in
  the frame's background color or a color of your choice, see
  `gpu-inactive-window-dim` and `gpu-inactive-window-dim-color`.
- **Metal: remove the scroll easing options**:
  `gpu-scroll-easing`, `gpu-scroll-duration` and `gpu-set-scroll` had
  no effect and are gone.
- **Metal: draw box-drawing characters from their cell**:
  box-drawing characters, block elements, braille patterns and the
  powerline separators are drawn by the backend to fill their character
  cell, so lines and blocks join across cells and lines whatever the
  font and the line spacing.  A character that a `min-width` display
  property pads, as terminal emulators do for the glyph of a fallback
  font, fills the padded cell.  `gpu-builtin-box-drawing` turns this
  off.  Wavy underlines are drawn by the same rasterizer, as the
  zigzag that NS strokes.
- **Metal: add causes and GPU times to the latency log**:
  `M-x gpu-latency-report` also counts the presents by what caused
  them (drawing after input, other drawing, a cursor effect, the
  cross-fade, a video frame or a change outside redisplay), and shows
  how long the graphics processor took for a present and how long the
  present then waited for the display.
- **Metal: report the state of the glyph atlas**:
  `M-x gpu-status` and `gpu-draw-stats` tell how full the texture
  with the rasterized glyphs is, and how often it started over because
  it was full or because a frame on a display with another scale
  factor was drawn.
- **Metal: fade in child frames**:
  A child frame, such as the popup of a completion package, fades in
  over `gpu-child-frame-fade-in` seconds when it is shown.  Off by
  default.
- **Metal: flash the newly selected window**:
  With `gpu-window-flash`, the window that becomes the selected one
  flashes for the given number of seconds: an overlay in the
  foreground color that starts with the opacity
  `gpu-window-flash-opacity` and fades out.  Off by default.
- **Metal: use the backend for child frames**:
  A child frame of a frame that uses the backend uses it as well, also
  when a package such as posframe or corfu creates it with
  `after-make-frame-functions` bound to nil.  Its `alpha-background`
  then takes effect.
- **Metal: control speed, volume and frame steps in gpu-video-mode**:
  keys as in mpv: the up and down arrows jump by
  `gpu-video-seek-long-step` seconds, Shift with the left and right
  arrows by one second, `[`, `]`, `{`, `}` and DEL change the playback
  speed, `9`, `0` and `m` the volume, `.` and `,` step one frame, `p`
  pauses and `f` toggles fullscreen.
- **Add an OpenGL driver for the GPU display backend**:
  with the configure option `--with-gpu`, a GTK 3 or PGTK build draws its
  frames with OpenGL ES 3.  It draws text, images and the other elements
  of a frame.
- **OpenGL: present the frames in a thread**: a thread of its own copies
  what Emacs has drawn to the window, at most once per refresh of the
  display.  Emacs does not wait for the window system, and a key costs
  less time.
- **Share the effects of the GPU display backend between the drivers**:
  the cursor effects, the border, dimming and flash of the selected
  window, the cross-fade and the latency log are in files of their own,
  without calls to Metal, so that the OpenGL driver can get them.
- **OpenGL: draw the effects**: the cursor effects, the border, dimming
  and flash of the selected window and the cross-fade look and move on
  GNU/Linux like on macOS, also while Lisp is running.
- **OpenGL: draw child frames**: a child frame of a frame that uses the
  backend uses it as well, and fades in with `gpu-child-frame-fade-in`.
  On Wayland, `raise-frame` and `lower-frame` also have an effect on
  child frames that overlap, unlike with the stock renderer.
- **OpenGL: support translucent backgrounds**: the frame parameter
  `alpha-background` works like with the stock renderer.
- **OpenGL: add input and screen times to the latency log**:
  `M-x gpu-latency-report` shows how long key presses and redisplay take
  to reach the screen.
- **OpenGL: show new text without waiting for an effect on Wayland**:
  while a cursor effect runs, a key press reaches the screen one refresh of
  the display earlier.
- **OpenGL: play videos with libmpv**: videos in buffers, in
  `gpu-video-mode` and with `gpu-video-insert`, also play on GNU/Linux,
  there in more formats, such as Matroska and WebM.  The library of the
  player mpv is optional: Emacs looks for it when the first video is
  opened.  On macOS the player says why it cannot play a file.
- **Metal: show rotated videos upright**: such as those of a phone that was
  held upright.
- **Put the controls of gpu-video-mode in one line**: the times are on both
  sides of the progress bar.  With `gpu-video-controls-inside`, the
  controls cover the bottom of the video, and only while they are needed.
- **Report bugs on GitHub instead of to the GNU project**:
  `M-x report-emacs-bug` opens a new issue in the browser, with a
  description of the build.
- **Draw cursor effects with Ghostty shaders**: with `shader` as the value
  of `gpu-cursor-animation`, the file in `gpu-cursor-shader` draws the
  effect of a cursor move, on macOS and on GNU/Linux.
- **Let the blinking cursor fade**: with `gpu-cursor-blink-fade`, the
  cursor of `blink-cursor-mode` appears and disappears gradually.
- **Show canvas images from a source outside of Lisp**: a dynamic
  module can give a canvas image a source (`gpu-canvas-set-source`,
  `src/canvas-source.h`), from whose memory the compositor thread draws
  the newest picture.  The video of a web page, for example, goes on while
  Lisp is busy, and takes no time of redisplay.

## Building on macOS

```sh
./autogen.sh
./configure --with-ns
make
make install    # creates nextstep/Emacs.app
```

The Metal backend is part of every Cocoa build; there is no configure
option for it.

## Building on GNU/Linux

```sh
./autogen.sh
./configure --with-pgtk --with-gpu               # Wayland
./configure --with-x-toolkit=gtk3 --with-gpu     # X11
make
```

`--with-gpu` needs EGL 1.5 and OpenGL ES 3, with PGTK also `wayland-egl`
and `wayland-client`, and on X11 `xcb`, `xcb-present` and an EGL driver
that offers `EGL_EXT_platform_xcb`.  Emacs uses the stock renderer when
the only OpenGL driver is a software one; set `EMACS_GPU_SOFTWARE=1` to
draw with that.  Tooltips always use the stock renderer.  After a reset
of the GPU the frames use the stock renderer; `M-x gpu-enable` makes the
selected one use the backend again.

Playing videos needs `libmpv.so.2`, at run time only.  Some systems have
it in the package of mpv, others in one of its own, such as `libmpv2`.

## Building with Homebrew emacs-plus

The [emacs-plus](https://github.com/d12frosted/homebrew-emacs-plus)
formula `emacs-plus@32` builds Emacs `master` and can apply this branch
as a patch.

The formula first applies three patches of its own, for dark mode, the
names of colors and round corners.  This branch has its own version of
them, so the patch has to replace them.  Generate it from a checkout of
this branch:

```sh
git worktree add --detach ../emacs-plus-base $(git merge-base master dmacs)
cd ../emacs-plus-base
for p in fix-ns-x-colors system-appearance round-undecorated-frame; do
  patch -p1 < $(brew --repository d12frosted/emacs-plus)/patches/emacs-32/$p.patch
done
git add -u
git diff $(git write-tree) dmacs -- . ':(exclude)README.md' \
  ':(exclude)AGENTS.md' ':(exclude)CLAUDE.md' ':(exclude)configure.ac' \
  > ~/.config/emacs-plus/dmacs-emacs-32.patch
shasum -a 256 ~/.config/emacs-plus/dmacs-emacs-32.patch
cd -
git worktree remove --force ../emacs-plus-base
```

List it in `~/.config/emacs-plus/build.yml` with the hash that `shasum`
printed:

```yaml
patches:
  - dmacs:
      "32":
        url: ~/.config/emacs-plus/dmacs-emacs-32.patch
        sha256: <hash>
```

Then build:

```sh
brew install emacs-plus@32      # or: brew reinstall emacs-plus@32
```

Regenerate the patch and update the hash whenever the branch or one of
the three patches changes.
The formula always builds the current upstream `master`, so the patch
can stop applying when `master` moves ahead of this branch; rebase the
branch onto `master` and regenerate it then.

The formula runs `autogen.sh` before it applies patches, so a patch
cannot change `configure.ac`.  That is why the patch leaves this file
out, which only the builds on GNU/Linux need, and why the Metal backend
is wired into `src/Makefile.in` instead of having a configure option.

## Using the GPU backend

The backend is enabled at startup.  Set the environment variable
`EMACS_GPU_DISABLE=1` to start with the stock renderer; on macOS,
translucent backgrounds are only available with the GPU backend.

`M-x gpu-status` shows the current state.  The options are described
below and in `M-x customize-group RET gpu`.  The frame parameters that
start with `ns-` only have an effect with Metal.  For example:

```elisp
(with-eval-after-load 'gpu
  (setopt gpu-cursor-animation 'smear
          gpu-cursor-effects-while-typing t
          gpu-window-border-width 2       ; nil for no border
          gpu-window-border-color 'link   ; a face or a color name
          gpu-inactive-window-dim 0.15    ; nil for no dimming
          gpu-window-flash 0.3            ; nil for no flash
          gpu-child-frame-fade-in 0.1))   ; nil for no fade

;; Translucent, blurred background with opaque text.
(add-to-list 'default-frame-alist '(alpha-background . 0.8))
(add-to-list 'default-frame-alist '(ns-background-blur . 20))
```

`M-x gpu-latency-report` starts recording how long presents take to
reach the screen; call it again to see the numbers since the last
report and a count of the presents by cause.  The times of the graphics
processor are only known with Metal.

### Options

Set these with `setopt` or Customize, which apply a change at once unless
noted otherwise.  Durations are in seconds, opacities go from 0.0 to 1.0.

Cursor:

| Option | Default | Description |
| --- | --- | --- |
| `gpu-cursor-animation` | `block` | Cursor style, see the list below. |
| `gpu-cursor-smear-duration` | `0.12` | Time the `smear` cursor takes to reach its new cell.  Moves of less than 100 pixels take less, down to half.  0 turns the smear off. |
| `gpu-trail-length` | `20` | Number of positions in the trail of the `torpedo` cursor, 1 to 40.  A change takes effect after `M-x gpu-enable`. |
| `gpu-cursor-shader` | `nil` | File with the shader that draws the effect of the `shader` cursor, see below. |
| `gpu-cursor-shader-duration` | `0.5` | Time the shader runs after a cursor move, at most 60. |
| `gpu-cursor-shader-margin` | `150` | Pixels around the old and the new place of the cursor that the shader can change, nil for the whole frame. |
| `gpu-cursor-blink-fade` | `nil` | Time the cursor of `blink-cursor-mode` takes to appear and to disappear, nil for no fade. |
| `gpu-cursor-effects-while-typing` | `nil` | Whether the smear, trail, rings, particles and the shader also play after typing and editing commands. |
| `gpu-cursor-typing-commands` | `self-insert-command`, `newline`, `yank`, ... | The commands that count as typing.  A command whose symbol has a non-nil `gpu-typing-command` property counts too. |
| `gpu-animations-enabled` | `t` | Whether the cursor is drawn by the animation layer.  If nil, it is a plain cursor without effects.  `M-x gpu-toggle-animations` switches it. |

The values of `gpu-cursor-animation`, which `M-x gpu-set-cursor` also
offers:

- `block`: a filled rectangle
- `hollow`: an outlined box
- `beam`: a thin vertical bar
- `spring`: glides to the new position
- `smear`: stretches from the old cell into the new one
- `torpedo`: leaves a trail of past positions
- `sonicboom`: an expanding ring on jumps
- `ripple`: three expanding rings on jumps
- `pixiedust`: a burst of particles on jumps
- `shader`: the effect of the shader in `gpu-cursor-shader`

#### Cursor shaders

`M-x gpu-set-cursor-shader` asks for a shader file and uses it for this
session.  In the init file:

```elisp
(with-eval-after-load 'gpu
  (setopt gpu-cursor-shader "~/shaders/cursor_blaze.glsl"
          gpu-cursor-animation 'shader))
```

The files have the format of the option `custom-shader` of the terminal
[Ghostty](https://ghostty.org/docs/config/reference#custom-shader).
Collections with cursor effects are
[ghostty-shader-playground](https://github.com/KroneCorylus/ghostty-shader-playground)
and
[ghostty-cursor-shaders](https://github.com/sahaj-b/ghostty-cursor-shaders).
Loading a shader needs the programs `glslang` and `spirv-cross`, which are
packages of these names in Homebrew and Arch Linux.

A shader runs only for `gpu-cursor-shader-duration` after a cursor move,
so shaders that change the whole screen all the time, such as a CRT
effect, are not useful here.  While one runs, new text can take one
refresh of the display longer to show.

Windows and frames:

| Option | Default | Description |
| --- | --- | --- |
| `gpu-window-border-width` | `2` | Width in pixels of the border around the selected window, nil for none. |
| `gpu-window-border-color` | `link` | Color of that border: a color name, or a face whose foreground is used. |
| `gpu-inactive-window-dim` | `nil` | Opacity of the overlay that dims the windows other than the selected one, nil for none. |
| `gpu-inactive-window-dim-color` | `nil` | Color of that overlay, nil for the frame's background color. |
| `gpu-window-flash` | `nil` | Time a window flashes when it becomes the selected one, at most 2, nil for no flash. |
| `gpu-window-flash-opacity` | `0.1` | Opacity the flash starts with. |
| `gpu-child-frame-fade-in` | `nil` | Time a child frame takes to fade in when it is shown, at most 2, nil for no fade.  On macOS the fade runs only while Emacs is idle: a child frame shown before a long computation appears after it. |
| `gpu-buffer-transitions` | `t` | Whether the old contents fade out when a window shows another buffer. |
| `gpu-buffer-transition-duration` | `0.15` | Time that cross-fade takes. |

The border, the dimming and the flash appear only in the frame that has
the input focus.

Text:

| Option | Default | Description |
| --- | --- | --- |
| `gpu-builtin-box-drawing` | `t` | Whether the backend draws box-drawing characters, block elements, braille patterns and powerline separators itself.  If nil, they come from the font. |

Video files open in `gpu-video-mode`, which plays them in the buffer.  On
GNU/Linux that needs libmpv.

| Option | Default | Description |
| --- | --- | --- |
| `gpu-video-file-extensions` | `("mp4" "mov" "m4v" "3gp")`, on GNU/Linux also `"mkv"`, `"webm"` and others | Extensions of the files to open in that mode.  Call `gpu-video-register-auto-mode` after a change. |
| `gpu-video-controls-inside` | `nil` | Whether the button, the times and the progress bar cover the bottom of the video, while it is paused and for a few seconds after a command or a movement of the mouse.  If nil, they are in a line below it. |
| `gpu-video-seek-step` | `5` | Seconds that the left and right arrow keys jump. |
| `gpu-video-seek-long-step` | `60` | Seconds that the up and down arrow keys jump. |

`gpu-enable-on-startup` is set to t at startup, after the init file, so
it cannot be used to turn the backend off; use `EMACS_GPU_DISABLE` for
that.

### Frame parameters

| Parameter | Description |
| --- | --- |
| `alpha-background` | Opacity of the backgrounds, 0.0 to 1.0.  Text stays opaque. |
| `ns-background-blur` | Radius of the blur applied to what shows through a translucent background. |
| `ns-alpha-elements` | The backgrounds that become translucent, a symbol or a list of symbols: `ns-alpha-default` (the frame background and text in the default face), `ns-alpha-glyphs` (the backgrounds of other faces), `ns-alpha-fringe` (fringes and internal borders) or `ns-alpha-all`.  When unset, all of them. |
