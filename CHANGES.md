# Changes to GNU Emacs

The patches that emacs-dmacs adds to GNU Emacs `master`, most of them
written by an LLM.  Each entry starts with the title of its commit on the
branch `dmacs`.

## GPU display backend

### Cursor, windows and video

- **Metal: add a smear cursor animation**:
  the `smear` value of `gpu-cursor-animation`, which stretches the
  cursor from the old cell into the new one.
- **Metal: shorten the smear for short cursor moves**:
  the `smear` cursor takes less time for moves of less than 100 pixels.
- **Put the controls of gpu-video-mode in one line**: the times are on both
  sides of the progress bar.  With `gpu-video-controls-inside`, the
  controls cover the bottom of the video, and only while they are needed.
- **Draw cursor effects with Ghostty shaders**: with `shader` as the value
  of `gpu-cursor-animation`, the file in `gpu-cursor-shader` draws the
  effect of a cursor move, on macOS and on GNU/Linux.
- **Let the blinking cursor fade**: with `gpu-cursor-blink-fade`, the
  cursor of `blink-cursor-mode` appears and disappears gradually.
- **Metal: draw a border around the selected window**:
  the selected window of the focused frame is outlined, see
  `gpu-window-border-width` and `gpu-window-border-color`.
- **Metal: dim the windows other than the selected one**:
  an optional overlay on the other windows of the focused frame, in
  the frame's background color or a color of your choice, see
  `gpu-inactive-window-dim` and `gpu-inactive-window-dim-color`.
- **Metal: flash the newly selected window**:
  With `gpu-window-flash`, the window that becomes the selected one
  flashes for the given number of seconds: an overlay in the
  foreground color that starts with the opacity
  `gpu-window-flash-opacity` and fades out.
- **Metal: fade in child frames**:
  A child frame, such as the popup of a completion package, fades in
  over `gpu-child-frame-fade-in` seconds when it is shown.
- **Metal: draw box-drawing characters from their cell**:
  box-drawing characters, block elements, braille patterns and the
  powerline separators are drawn by the backend to fill their character
  cell, so lines and blocks join across cells and lines whatever the
  font and the line spacing.  A character that a `min-width` display
  property pads, as terminal emulators do for the glyph of a fallback
  font, fills the padded cell.  `gpu-builtin-box-drawing` turns this
  off.  Wavy underlines are drawn by the same rasterizer, as the
  zigzag that NS strokes.
- **Metal: control speed, volume and frame steps in gpu-video-mode**:
  keys as in mpv: the up and down arrows jump by
  `gpu-video-seek-long-step` seconds, Shift with the left and right
  arrows by one second, `[`, `]`, `{`, `}` and DEL change the playback
  speed, `9`, `0` and `m` the volume, `.` and `,` step one frame, `p`
  pauses and `f` toggles fullscreen.
- **Metal: show rotated videos upright**: such as those of a phone that was
  held upright.
- **Show canvas images from a source outside of Lisp**: a dynamic
  module can give a canvas image a source (`gpu-canvas-set-source`,
  `src/canvas-source.h`), from whose memory the compositor thread draws
  the newest picture.  The video of a web page, for example, goes on while
  Lisp is busy, and takes no time of redisplay.

### macOS (Metal)

- **Add a Metal GPU display backend for macOS**:
  a GPU renderer for Cocoa frames, imported from the
  [emacs-gpu](https://github.com/tanrax/emacs-gpu) fork by Andros
  Fenollosa (Metal driver only).  It adds cursor animations and buffer
  cross-fades, configured through `lisp/gpu.el`.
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
- **Metal: pace presents by the display refresh**:
  redisplay no longer waits for a free drawable, so code that calls
  `message` in a loop is not slowed down by the GPU.
- **Metal: present from a compositor thread**:
  a separate thread shows the frames and runs the cursor animations,
  cross-fades and inline video.  They keep running while Lisp is busy,
  and an idle Emacs no longer wakes up for them.
- **Metal: use the backend for child frames**:
  A child frame of a frame that uses the backend uses it as well, also
  when a package such as posframe or corfu creates it with
  `after-make-frame-functions` bound to nil.  Its `alpha-background`
  then takes effect.
- **Metal: add a present latency log**:
  `M-x gpu-latency-report` shows how long key presses and redisplay take
  to reach the screen.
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
- **Metal: remove the scroll easing options**:
  `gpu-scroll-easing`, `gpu-scroll-duration` and `gpu-set-scroll` had
  no effect and are gone.

### GNU/Linux (OpenGL)

- **Add an OpenGL driver for the GPU display backend**:
  a GTK 3 or PGTK build draws its frames with OpenGL ES 3 if the libraries
  are there; the configure option `--without-gpu` turns that off.  It draws
  text, images and the other elements of a frame.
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
- **Add a Nix flake**: `nix run github:dakra/emacs-dmacs` builds and starts
  Emacs, and NixOS can install it, see [README.md](README.md#nix).

## Speed

- **Refresh canvas images faster on NS**: a `canvas-refresh` of a large
  canvas takes about a sixth of the time.
- **Make single-char-property scans skip unrelated changes**:
  `next-single-char-property-change` and its `previous-` variant take
  time in proportion to the changes of the property asked for, not to
  those of every text property and overlay on the way.
- **Cross invisible text in one step in motion and redisplay**:
  moving over hidden text (folds in Org, outline, hideshow, Magit)
  takes one step per stretch of hidden text, however many faces or
  other properties change inside it: forward and backward, in the line
  motion commands and in redisplay.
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
- **Don't parse all text as HTML in 'markdown-ts-mode'**: typing in a
  Markdown file of 200 KB takes about a tenth of the time, and text such as
  `<kbd>` in a code span is not highlighted as HTML.
- **Make highlighting of long tables fast in 'toml-ts-mode'**: typing in a
  TOML file with a table of hundreds of entries is not slow.
- **Make one kill in 'copy-matching-lines' and 'kill-matching-lines'**:
  with 10,000 matches they take milliseconds instead of seconds.
- **Make the generic Imenu index faster with many items**:
  an index with thousands of items takes less than half of the time.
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
- **Lay out the text of a window only once in 'try_window'**:
  a full redisplay of a window takes up to half of the time less.
- **Find open fonts whose driver chose the size**:
  faces that are realized again reuse the open fonts, also with the
  default font of `emacs -Q` on NS.
- **Don't copy changed text when undo is disabled**:
  `translate-region` and `subst-char-in-region` do not copy the text for
  an undo list that is disabled.
- **Make wide ranges faster in 'skip-chars-forward'**:
  `skip-chars-forward` with a range of many non-ASCII characters is fast
  on ASCII text.
- **Move over many characters at a time to an LSP column in Eglot**:
  moving to a column that a language server reported is fast on long
  lines.
- **Look up file names less often in 'file-in-directory-p'**:
  `file-in-directory-p` takes a third of the time for a file inside the
  directory.  Magit calls it twice for each hunk that it highlights.
- **Refine diff hunks without temporary files and processes**:
  Diff mode, Magit and Smerge mode find the changed words of a hunk in
  Emacs itself instead of running `diff` for every change, which takes a
  fifth to a tenth of the time for the hunks of a usual commit.
- **Don't look for whitespace-sensitive tags if there are none**:
  `indent-region` in `sgml-mode` takes time in proportion to the size of
  the region, not to its square.
- **Make 'sgml-pretty-print' fast on long lines**:
  formatting 7 KB of XML without newlines in `nxml-mode` takes 0.4
  seconds instead of ten, and the time no longer grows with the square of
  the size.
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

## Display

- **Keep the image transform across canvas-refresh on NS**:
  a canvas image keeps its `:scale` (and smoothing) after
  `canvas-refresh`.
- **Recompute composition stop after skipping invisible text**:
  a composition before or inside invisible text does not disturb the
  columns that `current-column`, `move-to-column` and `compute-motion`
  count for the text after it.
- **Notice changes of a face's ':inherit' attribute**:
  setting a face's `:inherit` attribute to nil updates the display, and
  setting it to the value it already has does not redisplay the frame.
- **Don't draw text twice in a row cut off at the top of a window**:
  text in a row that is cut off at the top of a window, as in pixel
  scrolling, does not get darker with each change in the window.
- **Erase a hollow cursor without erasing its surroundings**:
  the cursor of a window that is not selected does not take letters or a
  part of the header line with it when it goes.
- **Recognize invisible text after a composition**:
  columns and lines are counted right when a composition comes before
  invisible text.
- **Don't return an outdated value from 'current-column'**:
  `current-column` notices changes of `tab-width`, the overlays and the
  other things that a column depends on.
- **Don't take point from an old glyph row when a header line appears**:
  point does not jump to an unrelated position, which could be beyond the
  end of the buffer and crash Emacs, when a window gets a header line and
  a new start at the same time.
- **Go on in the right one of several overlay strings**:
  point is in the right column of a scrolled line after several overlay
  strings at one position.
- **Show a window start in bidi text like the rest of its line**:
  a window that starts at a Hebrew or Arabic word shows the line's number
  and joins the letters.
- **Don't start a window at the end of its buffer**:
  a window that gets wider while it shows the end of a long last line does
  not become empty.
- **Don't keep screen lines that start at another place in a string**:
  editing a line with an overlay string of several lines does not crash
  Emacs or hide a part of the string.
- **Don't redisplay bidi text from an outdated position**:
  changing a line that mixes text directions, such as a Hebrew comment in
  a program, shows the right text and does not crash Emacs.
- **Update the line numbers below an inserted or deleted line**:
  `display-line-numbers` shows the right numbers after `RET` or `C-k` in
  programming modes, also with the default faces.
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
- **Highlight the current line's number when redisplay moves point**:
  with `display-line-numbers`, the number of the current line has its own
  face also when point had to move because the window start did, for
  example in a window that is not selected.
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
- **Scroll horizontally after a resize during redisplay**:
  a window with long truncated lines shows its cursor when the frame gets
  narrower while Emacs redisplays, which happens at random during a
  resize.
- **Don't show a line of an overlay string twice after scrolling**:
  code lenses, inline suggestions, errors below a line and inlay hints are
  intact after `C-n` or `C-p` scrolls the window, and the cursor is on the
  right line.
- **Don't show an overlay string at the end of the buffer twice**:
  inlay hints, suggestions and fringe symbols at the end of a buffer
  without a final newline are not shown again below the last line when
  lines above are deleted.  A code lens above the last line of the
  window is not shown twice either.
- **Put the cursor on the text below a 'before-string' that ends a line**:
  after scrolling back with `M-v`, the cursor is not at the end of a code
  lens above point's line.

## Crashes and hangs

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
- **Handle killed buffers in primitives that read the text**:
  primitives that read the text of a buffer signal an error for a killed
  one instead of crashing.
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
- **Allow change hooks to modify the text that is about to change**:
  functions in `before-change-functions`, `after-change-functions` and the
  hooks in text properties can edit, narrow or kill the buffer without
  corrupting its text or crashing Emacs.
- **Don't loop in redisplay when the window start cannot move**:
  Emacs does not hang when a line that is almost as tall as the window,
  such as one with an image, comes after an overlay string with a newline
  and `scroll-conservatively` or `scroll-step` is set.
- **Don't crash when a row starts in a string before invisible text**:
  moving point in a truncated line, or changing it, does not crash Emacs
  when an overlay string starts the invisible text at its beginning.
- **Don't crash when a screen line starts in an ellipsis**:
  a folded line in a buffer with non-ASCII text does not abort Emacs.
- **Don't abort when moving by lines over a string at the end**:
  with `visual-line-mode`, `C-n` and `C-p` neither abort Emacs nor skip a
  line when the buffer ends in text with a `display` property and an
  overlay string with a newline, and `window-text-pixel-size`, which
  popups use, does not signal an error there.
- **Don't loop in Proced when the field at point is no longer listed**:
  changing the format with `F`, or updating the list of processes, does
  not hang Emacs when the process at point is shown without that field.
- **Don't loop in Org over a region that starts inside a line**:
  `C-c C-t` and other commands that work on each heading in the region do
  not hang when the region starts at the second star of a heading.
- **Don't loop in Org after moving an element**:
  `C-c C-t` and other commands do not hang when text is typed at the end
  of the buffer after `M-<down>` or `M-<up>` moved a paragraph.
- **Don't loop in Org over a list at the end of the buffer**:
  deleting the last characters of the buffer after a change above the list
  does not hang Emacs.
- **Don't loop over a tab in a narrow window with line numbers**:
  text after a tab is visible in a terminal window of about ten columns,
  and moving over it does not hang Emacs.
- **Don't read past the rows in 'window-lines-pixel-dimensions'**:
  the function stops at the last row of the window.
- **Fix a freeze when scrolling down with only hidden text above**:
  `scroll-down-command` does not hang when all text above the window is
  hidden and an overlay string of several lines comes after it.
- **Block input while the default face is replaced**:
  switching off a theme does not crash a Cairo build when a frame appears
  at the same moment.
- **Don't quit while the size of a frame is adjusted**:
  `C-g` at the moment when the menu bar appears does not crash GTK builds,
  and a frame has the right size after `C-g` while the tool bar is removed.

## Editing and commands

- **Honor SBEG..SEND in 'replace-region-contents' fallback**:
  with a SOURCE of the form `[SBUF SBEG SEND]`,
  `replace-region-contents` inserts only that range when the comparison
  times out, not the whole source buffer.
- **Fix two kinds of SOURCE in 'replace-region-contents'**:
  `replace-region-contents` works with a part of the same buffer, an
  indirect buffer of it, and a marker as the end of the part.
- **Fix 'buffer-line-statistics' for a line that contains the gap**:
  `buffer-line-statistics` counts all lines, wherever the gap is.
- **Fix text properties when a buffer becomes multibyte**:
  `set-buffer-multibyte` keeps text properties in place when one changes
  inside a multibyte character, and does not corrupt them.
- **Fix 'next-line' with 'track-eol' to a line with an ellipsis**:
  `next-line` stays at the end of the line when the next one ends in an
  ellipsis.
- **Fix byte positions after 'transpose-regions'**:
  text with characters of different byte length can be read and changed
  after `transpose-regions`.
- **Keep the region when a mouse drag ends on the mode line**:
  a drag that starts in the text and ends on the mode line keeps the text
  selected.
- **Don't move point out of a narrowed region in 'move-to-column'**:
  point stays inside the narrowing, also when text with a `display`
  property crosses its end, as when commenting a region with folds.
- **Fix errors of CC Mode with an open string outside the narrowing**:
  indenting a comment in a file with an unterminated string elsewhere does
  not signal an error and switch off the change hooks of the buffer.
- **Don't get stuck below a string in front of invisible text**: `C-p`
  gets past a code lens above an Org link or a Markdown heading with hidden
  markup (bug#82151).
- **Don't get stuck below a string that ends a wrapped line**: `C-p` moves
  up instead of saying "Beginning of buffer" when a screen line ends right
  after an overlay string or a `display` string (bug#79495).
- **Keep 'window-end' inside the buffer below a long string**:
  `window-end` is not past the end of the buffer when the text ends in a
  string that goes on below the window, such as a suggestion.
- **Fix an error of Org with a fold at the beginning of the buffer**:
  cutting the visible line of a folded heading, drawer or block at the top
  of a file shows the hidden text.  It does not signal an error and switch
  off the change hooks of the buffer, which could make Org hang later.
- **Set syntax properties again after an interruption**:
  strings and comments are still recognized after `C-g`, or a key typed
  while a completion package computes, stopped `syntax-propertize`.
- **Don't ignore a quit while C code computes syntax properties**:
  the first `C-g` stops `forward-sexp` and similar commands in a large
  buffer that is not highlighted yet.
- **Recognize a remapped mode that enables a minor mode**:
  a remapped major mode does not run twice in a file whose local variables
  specify a minor mode.
- **Report bugs on GitHub instead of to the GNU project**:
  `M-x report-emacs-bug` opens a new issue in the browser, with a
  description of the build.

## Text terminals

- **Give the drag events of xt-mouse an event kind**:
  in a text terminal, a mouse drag that starts on a mode line or a
  window border runs the binding for that place, not the one for the
  text area.
- **Keep the button press across wheel events in xt-mouse**:
  in a text terminal, a mouse button that is released after the wheel
  was turned ends the drag that its press began, and sets the region,
  instead of being a new click at the place of the release.
- **Recognize a double click with motion reports in xt-mouse**:
  in a text terminal that reports the motion of the mouse, a double click
  works.
- **Return a drag event when it ends on a mode line in xt-mouse**:
  in a text terminal, a mouse drag from the text to the mode line, the
  menu bar or the tab bar does not set the mark.
- **Truncate right-to-left lines by whole characters on terminals**:
  double-width characters at the edge of a right-to-left line do not shift
  the screen line of a terminal or crash Emacs.
- **Don't break a word before a double-width character on terminals**:
  `word-wrap` moves Chinese or Japanese text to the next line in the same
  way whether or not one column is left at the edge.
- **Don't write half of a double-width character to a terminal**:
  text with double-width characters is intact after a menu over it is
  closed.

## macOS and GTK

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
- **NS: Turn App Nap off by default**:
  macOS no longer slows Emacs and delays its timers while it is in the
  background.  To turn App Nap back on, run
  `defaults write org.gnu.Emacs NSAppSleepDisabled -bool NO` and restart
  Emacs.
- **Accept a decimal size in GTK-style font names**:
  a font name such as `Menlo 13.5` gives the size 13.5, not a font family
  of that name.

## Lisp

- **Restore the buffer in 'bidi-find-overridden-directionality'**:
  `bidi-find-overridden-directionality` leaves the current buffer alone.
- **Tell tree-sitter the right length of an inserted unibyte string**:
  a tree-sitter parser stays in step with the buffer after raw bytes are
  inserted from a unibyte string.
- **Set the ASCII values too in 'fillarray' on a char-table**:
  `fillarray` on a char-table sets the values of the ASCII characters too.
- **Signal 'excessive-lisp-nesting' from byte-code**:
  a deep recursion in byte-compiled code signals the documented error.
- **Remove duplicate nil elements in 'seq-uniq' with TESTFN**:
  `seq-uniq` with a test function keeps only one nil.
- **Skip only the undefined faces in 'face-attribute'**:
  `face-attribute` with an INHERIT list goes on after an undefined face.
