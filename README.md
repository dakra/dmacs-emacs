# emacs-dmacs

GNU Emacs with a set of patches, most of them written by an LLM.  They add
GPU rendering (Metal on macOS, OpenGL on GNU/Linux), new features, bug
fixes and speed-ups.

<img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/e8416d1790515b2cab930a1f5b8aba5fa7bfa92d/demo.webp" width="800" alt="A cursor that stretches between two places, a burning cursor trail from a Ghostty shader, and two windows of which the selected one has a border and the other one is dimmed">

- **Cursor effects:** a cursor that stretches from place to place, several
  others, and cursor shaders written for the terminal
  [Ghostty](https://ghostty.org).
- **Windows and popups:** a border around the selected window, a flash
  when another window is selected, dimming of the others, a cross-fade when
  a window shows another buffer, and popups that fade in.
- **Translucent backgrounds** behind opaque text, on macOS also blurred.
- **Videos** that play in a buffer.
- **Box-drawing characters** that join without gaps.
- **Shorter waits** for some commands that take seconds in GNU Emacs, see
  [Performance](#performance).
- **More than 100 fixes and speed-ups** in Emacs itself, over 20 of them for
  crashes and freezes and over 25 for wrong display.  For example, GNU
  Emacs can crash on a folded line in a buffer with non-ASCII text, show
  wrong line numbers after `RET` or `C-k`, and repeat code lenses after
  scrolling.
  [CHANGES.md](CHANGES.md) lists all changes.

The effects for windows and popups are on by default, except the dimming,
and a blinking cursor fades.  [Using the GPU
backend](#using-the-gpu-backend) describes the options for all effects.

A translucent and blurred background, and a video that keeps playing while
Lisp is busy, on macOS:

<img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/959661983a2973edbca7866b6a00e741f21f98c4/mac.webp" width="800" alt="An Emacs window whose background becomes translucent and then blurred, and a video in a buffer whose clock runs on while Emacs evaluates a Lisp function for three seconds">

A tree, a table and a QR code in the font Menlo with a `line-spacing` of
0.2:

| GNU Emacs | emacs-dmacs |
| --- | --- |
| <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/caf8dc246e639ce146be202ec1e652741c9aaecf/box-gnu.png" width="400" alt="Vertical lines with gaps between the rows, and a QR code cut into stripes"> | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/8467b169b0207951ed385e3b5dba5ac1e36db9b7/box-dmacs.png" width="400" alt="The same text with continuous lines and a solid QR code"> |

## Performance

Some waits, in seconds, on a Mac with an M4 Max:

| | GNU Emacs | emacs-dmacs |
| --- | ---: | ---: |
| Format 13 KB of XML that is all on one line, in `nxml-mode` | 88 | **2.8** |
| Scroll through a TOML file with a table of 800 entries | 7.3 | **0.02** |
| Type a character in that table | 0.43 | **0.001** |
| Highlight the changed words in a diff with 181 hunks | 0.25 | **0.01** |
| Type a character in a Markdown list of 5,000 items | 0.05 | **0.004** |

These are the worst cases found so far; most commands take about as long as
in GNU Emacs.  Drawing with the GPU makes scrolling by a line in a large
window twice as fast on macOS and almost four times as fast on Wayland.
[PERFORMANCE.md](PERFORMANCE.md) has the times of everyday operations and
describes how they were measured.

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
./configure --with-pgtk    # Wayland
make -j$(nproc)
sudo make install
```

For X11, configure it with `--with-x-toolkit=gtk3`; on Debian and Ubuntu
that also needs the package `libxcb-present-dev`.

The GPU backend needs EGL 1.5 and OpenGL ES 3, with PGTK also
`wayland-egl` and `wayland-client`, and on X11 `xcb`, `xcb-present` and an
EGL driver that offers `EGL_EXT_platform_xcb`.  If a library is missing,
`configure` prints a warning and leaves the backend out; with `--with-gpu`
it stops with an error instead.  `--without-gpu` always leaves it out.

Emacs uses the stock renderer when the only OpenGL driver is a software
one; set `EMACS_GPU_SOFTWARE=1` to draw with that.  Tooltips always use
the stock renderer.  After a reset of the GPU the frames use the stock
renderer; `M-x gpu-enable` makes the selected one use the backend again.

Playing videos needs `libmpv.so.2`, at run time only.  Some systems have
it in the package of mpv, others in one of its own, such as `libmpv2`.

### Nix

The repository is a flake for GNU/Linux.  To try it:

```sh
nix run github:dakra/emacs-dmacs
```

To install it on NixOS, add it to the inputs of your flake:

```nix
dmacs = {
  url = "github:dakra/emacs-dmacs";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

and the package to `environment.systemPackages`:

```nix
inputs.dmacs.packages.${pkgs.stdenv.hostPlatform.system}.default
```

The default package is for Wayland, `emacs-gtk3` is for X11.  With
`default.pkgs.withPackages (epkgs: [ epkgs.magit ])` Emacs comes with
packages from nixpkgs.  Nix builds Emacs on your machine.

To stay on a release, add its tag to the address:
`github:dakra/emacs-dmacs/TAG`.

On other distributions, programs from Nix do not find the driver of the GPU,
and Emacs uses the stock renderer.  [Home Manager](https://nix-community.github.io/home-manager/usage/gpu-non-nixos.html) can set that up.

## Good to know

- emacs-dmacs follows the development version of GNU Emacs, currently 32.
- The branch `dmacs` is rebased onto GNU Emacs `master` from time to time.
  To update a clone, use `git fetch --depth 1 origin dmacs` and `git reset
  --hard FETCH_HEAD`.  Releases are tags that do not change.
- With `EMACS_GPU_DISABLE=1` in the environment, Emacs draws without the
  GPU.
- An LLM wrote most of the code in these patches.  GNU Emacs does not accept
  such code, so none of it is submitted there.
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
          gpu-window-flash 0.4            ; nil for no flash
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
| `gpu-cursor-blink-fade` | `0.2` | Time the cursor of `blink-cursor-mode` takes to appear and to disappear, nil for no fade. |
| `gpu-cursor-effects-while-typing` | `nil` | Whether the smear, trail, rings, particles and the shader also play after typing and editing commands. |
| `gpu-cursor-typing-commands` | `self-insert-command`, `newline`, `yank`, ... | The commands that count as typing.  A command whose symbol has a non-nil `gpu-typing-command` property counts too. |
| `gpu-animations-enabled` | `t` | Whether the cursor is drawn by the animation layer.  If nil, it is a plain cursor without effects.  `M-x gpu-toggle-animations` switches it. |

The values of `gpu-cursor-animation`, which `M-x gpu-set-cursor` also
offers:

- `block`: a filled rectangle
- `hollow`: an outlined box
- `beam`: a thin vertical bar

These ones move, here all with the same commands:

| Style | Description | |
| --- | --- | --- |
| `spring` | Glides to the new position. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/eaf691fee6348bf300688234d0de9c68fb396498/cursor-spring.webp" width="320" alt="The spring cursor"> |
| `smear` | Stretches from the old cell into the new one. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/31989849b6ced116096626a3faba76435ea96cfe/cursor-smear.webp" width="320" alt="The smear cursor"> |
| `torpedo` | Leaves a trail of past positions. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/f86699d324685fd68a1bbc62fdd319111a04f67d/cursor-torpedo.webp" width="320" alt="The torpedo cursor"> |
| `sonicboom` | An expanding ring where the cursor lands after a jump. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/1630e3606cf690cf417ba2d0e43040b0591c4dbe/cursor-sonicboom.webp" width="320" alt="The sonicboom cursor"> |
| `ripple` | Three expanding rings where the cursor lands after a jump. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/5c2342aa7335b724928c36aacece8d36e80396b8/cursor-ripple.webp" width="320" alt="The ripple cursor"> |
| `pixiedust` | A burst of particles where the cursor lands after a jump. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/01262ca3c5d19659a39f31249585d928fb53efc3/cursor-pixiedust.webp" width="320" alt="The pixiedust cursor"> |
| `shader` | The effect of the shader in `gpu-cursor-shader`, here `cursor_blaze.glsl`. | <img src="https://gist.githubusercontent.com/dakra/d27f0b0756f7968c8d5211d2f8acc844/raw/ace450c5eb03ba79cfc2ce6bdebca33080764142/cursor-shader.webp" width="320" alt="The shader cursor"> |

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
| `gpu-window-flash` | `0.4` | Time a window flashes when it becomes the selected one, at most 2, nil for no flash. |
| `gpu-window-flash-opacity` | `0.1` | Opacity the flash starts with. |
| `gpu-child-frame-fade-in` | `0.1` | Time a child frame takes to fade in when it is shown, at most 2, nil for no fade.  On macOS the fade runs only while Emacs is idle: a child frame shown before a long computation appears after it. |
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
