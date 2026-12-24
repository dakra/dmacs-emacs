# Performance of emacs-dmacs

## Everyday operations

Times in milliseconds, GNU Emacs → emacs-dmacs.

Drawing with the GPU, in a large window:

| Operation | macOS | GNU/Linux, PGTK | GNU/Linux, X11 |
| --- | ---: | ---: | ---: |
| Scroll by a line | 1.2 → **0.54** | 2.3 → **0.60** | 0.56 → 0.56 |
| Scroll by a page | 2.4 → **1.2** | 1.8 → **1.2** | 1.3 → **1.1** |
| Start `emacs -Q` | see below | **168** → 203 | **191** → 223 |

Under X11, GNU Emacs leaves the drawing to the X server, so there is less
to gain.  The longer start is the time that it takes to set up OpenGL.  On
macOS the start was only measured in a test setup that itself needs almost
two seconds; there, emacs-dmacs took 0.03 to 0.1 seconds longer.

Changes in Emacs itself, which do not depend on the GPU, in a window of
160x48 characters:

| Operation | macOS | GNU/Linux, PGTK | GNU/Linux, X11 |
| --- | ---: | ---: | ---: |
| Type a character in a comment, C file of 40,000 lines | 2.2 → **1.0** | 1.8 → **1.1** | 1.8 → **1.0** |
| Type a character in a list of 5,000 items, `markdown-ts-mode` | 47 → **4.4** | 32 → **4.7** | 32 → **4.7** |
| Show another line of program output | 0.45 → **0.27** | 0.45 → 0.46 | 0.47 → 0.46 |
| Move the cursor over 50,000 hidden lines | 26 → **1.9** | 23 → **2.2** | 24 → **2.1** |
| Find the candidates of `M-x` for `find`, completion style `flex` | 4.3 → **0.93** | 4.6 → **1.1** | 4.6 → **1.1** |
| Find the candidates of `C-h f` | 52 → **5.8** | 39 → **5.8** | 39 → **5.7** |
| ElDoc between two functions, Lisp file of 22,000 lines | 20 → **0.19** | 18 → **0.16** | 18 → **0.16** |
| Refine the 181 hunks of a diff | 248 → **9.5** | 55 → **8.4** | 53 → **8.1** |
| Fontify a Lisp file of 12,000 lines | 95 → 96 | 88 → 88 | 89 → 87 |

Measured in December 2026.  Both are built from the same version of GNU
Emacs `master` with the same settings.  The numbers are medians of five runs
on an Apple M4 Max, and of three runs on an AMD Ryzen 7 9800X3D with a
Radeon RX 7000 graphics card, for X11 with Xwayland.  The large window has
230x62 characters on macOS and fills a 4K display on GNU/Linux.  The times
are those that Emacs itself is busy, with redisplay; what the GPU or the X
server does meanwhile is not in them.

## Long waits

Times in seconds, GNU Emacs → emacs-dmacs, on the same Mac in a window of
160x48 characters.  They are medians of three runs with the default
settings.

| Operation | macOS |
| --- | ---: |
| Format 13 KB of XML that is all on one line, `sgml-pretty-print` in `nxml-mode` | 88 → **2.8** |
| Open a TOML file with a table of 800 entries, `toml-ts-mode` | 0.47 → **0.01** |
| Scroll through that file by pages | 7.3 → **0.02** |
| Type a character in the middle of it | 0.43 → **0.001** |
| Copy 10,000 matching lines, `copy-matching-lines` | 17 → **0.03** |

A part of this is garbage collection, which depends on
`gc-cons-threshold`.  With a value of 64 MB, the XML takes 74 → **1.1**
seconds and the copied lines 0.32 → **0.005**; the TOML file takes as long
as before.
