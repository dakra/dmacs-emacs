# dmacs

This repository is a personal fork of GNU Emacs.  The `dmacs` branch is
upstream `master` plus a few macOS (Cocoa/NS) commits, mainly a Metal GPU
display backend.  `README.md` lists the commits and explains how to build
and configure the result; the upstream README is the file `README`.

- **Remotes:** `origin` is the upstream mirror, `dakra` is the fork.
  Never push to `origin`.
- **Not for upstream:** GNU Emacs does not accept LLM-generated
  contributions.  Do not prepare patches, bug reports or mails for
  emacs-devel or bug-gnu-emacs from work done here.

## Where things are

- `src/gfxterm.c`, `src/gfxdrv.h`: platform-neutral drawing policy and
  the driver interface it calls.
- `src/mtlterm.m`, `src/mtlterm.h`: the Metal driver, including the
  compositor thread that presents the frames and runs the animations.
- `src/mtlfns.m`: the `gpu-*` primitives.
- `lisp/gpu.el`: user options and commands; `lisp/term/ns-win.el`
  enables the backend at startup.
- `src/Makefile.in`: build integration.  There are no `configure.ac`
  changes, see "Building with Homebrew emacs-plus" in `README.md`.

`~/.config/emacs-plus/CLAUDE.md` has detailed notes on the backend's
design, its known limitations and how to test it.  Read it before
changing the backend, and update it when a commit changes what it
describes.

## Working on the branch

- Changes go in as commits on `dmacs`.  The branch is rebased onto
  `master` from time to time, so its history gets rewritten.
- When adding, removing or squashing commits, update the commit list in
  `README.md` in the same commit.
- The Objective-C files are compiled without ARC.
- Build and test in a scratch clone, not in this checkout:
  `git clone --shared -b dmacs . DIR`, then in DIR
  `./autogen.sh && ./configure --with-ns --without-native-compilation && make -j && make install`.
  The app is `DIR/nextstep/Emacs.app`.
- Test display changes in a live GUI session of that app; a batch Emacs
  does not load the backend.

## Keep the emacs-plus patch current

The Emacs in daily use is built by the Homebrew formula `emacs-plus@32`
from upstream `master` plus `~/.config/emacs-plus/dmacs-emacs-32.patch`,
which is generated from this branch.  The patch must always match the
branch, so that `brew reinstall emacs-plus@32` builds what is committed
here.  Regenerate it after every commit on `dmacs`, and before ending a
session check that it is current:

```sh
git diff $(git merge-base master dmacs) dmacs -- . ':(exclude)README.md' \
  ':(exclude)AGENTS.md' ':(exclude)CLAUDE.md' \
  > ~/.config/emacs-plus/dmacs-emacs-32.patch
shasum -a 256 ~/.config/emacs-plus/dmacs-emacs-32.patch
```

Then put the printed hash into the `sha256` field in
`~/.config/emacs-plus/build.yml`.  The patch is current when the hash of
a fresh `git diff` equals that field.

- The patch holds committed work only.  Say so when a session ends with
  uncommitted changes.
- Never edit the patch file by hand.
- The local `master` must contain the base of the branch
  (`git fetch origin master:master` updates it).
- Do not run `brew reinstall` yourself.
