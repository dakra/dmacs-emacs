# emacs-dmacs

GNU Emacs that draws with the GPU: with Metal on macOS and with OpenGL on
GNU/Linux.

<img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/e8416d1790515b2cab930a1f5b8aba5fa7bfa92d/demo.webp" width="800" alt="A cursor that stretches between two places, a burning cursor trail from a Ghostty shader, and two windows of which the selected one has a border and the other one is dimmed">

- **Cursor effects:** a cursor that stretches from place to place, several
  others, and cursor shaders written for the terminal
  [Ghostty](https://ghostty.org).
- **Windows and popups:** a border around the selected window, dimming of
  the others, a cross-fade when a window shows another buffer, and popups
  that fade in.
- **Translucent backgrounds** behind opaque text, on macOS also blurred.
- **Videos** that play in a buffer.
- **About 100 fixes and speed-ups** in Emacs itself, from crashes to the
  time that `M-x` takes.  [CHANGES.md](CHANGES.md) lists them all.

The border and the cross-fade are on by default.  [Using the GPU
backend](#using-the-gpu-backend) describes the options for all effects.

## Performance

Times in milliseconds, GNU Emacs → emacs-dmacs.

Drawing with the GPU, in a large window:

| Operation | macOS | GNU/Linux, PGTK | GNU/Linux, X11 |
| --- | ---: | ---: | ---: |
| Scroll by a line | 1.06 → **0.50** | 2.3 → **0.60** | 0.56 → 0.56 |
| Scroll by a page | 2.1 → **1.1** | 1.8 → **1.2** | 1.3 → **1.1** |
| Start `emacs -Q` | not measured | **168** → 203 | **191** → 223 |

Under X11, GNU Emacs leaves the drawing to the X server, so there is less
to gain.  The longer start is the time that it takes to set up OpenGL.

Changes in Emacs itself, which do not depend on the GPU, in a window of
160x48 characters:

| Operation | macOS | GNU/Linux, PGTK | GNU/Linux, X11 |
| --- | ---: | ---: | ---: |
| Type a character in a comment, C file of 40,000 lines | 2.0 → **0.95** | 1.8 → **1.1** | 1.8 → **1.0** |
| Type a character in a list of 5,000 items, `markdown-ts-mode` | 44 → **4.1** | 32 → **4.7** | 32 → **4.7** |
| Show another line of program output | 0.43 → **0.27** | 0.45 → 0.46 | 0.47 → 0.46 |
| Move the cursor over 50,000 hidden lines | 25 → **1.8** | 23 → **2.2** | 24 → **2.1** |
| Find the candidates of `M-x` for `find`, completion style `flex` | 4.2 → **0.91** | 4.6 → **1.1** | 4.6 → **1.1** |
| Find the candidates of `C-h f` | 46 → **5.4** | 39 → **5.8** | 39 → **5.7** |
| ElDoc between two functions, Lisp file of 22,000 lines | 20 → **0.18** | 18 → **0.16** | 18 → **0.16** |
| Refine the 181 hunks of a diff | 207 → **9.3** | 55 → **8.4** | 53 → **8.1** |
| Fontify a Lisp file of 12,000 lines | 93 → 93 | 88 → 88 | 89 → 87 |

Both are built from the same version of GNU Emacs `master` with the same
settings.  The numbers are medians of five runs on an Apple M4 Max, and of
three runs on an AMD Ryzen 7 9800X3D with a Radeon RX 7000 graphics card,
for X11 with Xwayland.  The large window has 230x62 characters on macOS
and fills a 4K display on GNU/Linux.  The times are those that Emacs itself
is busy, with redisplay; what the GPU or the X server does meanwhile is not
in them.

## Installing

### macOS

```sh
brew install dakra/tap/emacs-dmacs
```

This builds Emacs, which takes about ten minutes.  Another Emacs from
Homebrew has to be unlinked first, for example with `brew unlink emacs`.
To have the apps in Finder and Spotlight, and to start Emacs as a daemon at
login:

```sh
ln -s "$(brew --prefix emacs-dmacs)"/Emacs*.app /Applications
brew services start emacs-dmacs
```

To build it without Homebrew:

```sh
./autogen.sh
./configure --with-ns
make
make install    # creates nextstep/Emacs.app
```

### GNU/Linux

Install Git and what your distribution needs to build its own Emacs.  On
Debian and Ubuntu:

```sh
sudo sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/*.sources
sudo apt update
sudo apt install git
sudo apt build-dep emacs
```

On Fedora:

```sh
sudo dnf install git 'dnf-command(builddep)'
sudo dnf builddep emacs
```

Then build and install it:

```sh
git clone --depth 1 -b dmacs https://github.com/dakra/emacs-dmacs.git
cd emacs-dmacs
./autogen.sh
./configure --with-pgtk --with-gpu    # Wayland
make -j$(nproc)
sudo make install
```

For X11, configure it with `--with-x-toolkit=gtk3 --with-gpu`; on Debian
and Ubuntu that also needs the package `libxcb-present-dev`.

`--with-gpu` needs EGL 1.5 and OpenGL ES 3, with PGTK also `wayland-egl`
and `wayland-client`, and on X11 `xcb`, `xcb-present` and an EGL driver
that offers `EGL_EXT_platform_xcb`.  Emacs uses the stock renderer when
the only OpenGL driver is a software one; set `EMACS_GPU_SOFTWARE=1` to
draw with that.  Tooltips always use the stock renderer.  After a reset
of the GPU the frames use the stock renderer; `M-x gpu-enable` makes the
selected one use the backend again.

Playing videos needs `libmpv.so.2`, at run time only.  Some systems have
it in the package of mpv, others in one of its own, such as `libmpv2`.

## Good to know

- emacs-dmacs follows the development version of GNU Emacs, currently 32.
- The branch `dmacs` is rebased onto GNU Emacs `master` from time to time.
  To update a clone, use `git fetch --depth 1 origin dmacs` and `git reset
  --hard FETCH_HEAD`.  Releases are tags that do not change.
- With `EMACS_GPU_DISABLE=1` in the environment, Emacs draws without the
  GPU.
- `M-x report-emacs-bug` opens an issue here, not at the GNU project.
- The Metal backend began as a part of
  [emacs-gpu](https://github.com/tanrax/emacs-gpu) by Andros Fenollosa.
- The README of GNU Emacs is the file [README](README).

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
