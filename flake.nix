{
  description = "GNU Emacs fork with LLM-written patches: GPU rendering, bug fixes, speed-ups";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      emacsVersion = lib.head (
        builtins.match ".*AC_INIT\\(\\[GNU Emacs], \\[([0-9.]+)].*" (builtins.readFile ./configure.ac)
      );

      # The Emacs of nixpkgs, built from this source.
      build =
        pkgs: options: libraries:
        (pkgs.emacs.override ({ withXwidgets = false; } // options)).overrideAttrs (old: {
          version = "${emacsVersion}.${lib.substring 0 8 self.lastModifiedDate}";
          src = self;

          # The patches that nixpkgs downloads are fixes from GNU Emacs master.
          patches = lib.filter (patch: !(patch ? outputHash)) old.patches;

          postPatch = old.postPatch + ''
            substituteInPlace src/gfxvideo.c --replace-fail \
              '"libmpv.so.2"' '"${lib.getLib pkgs.mpv-unwrapped}/lib/libmpv.so.2"'
            substituteInPlace lisp/loadup.el --replace-fail \
              '(emacs-repository-get-version)' '"${self.rev or "unknown"}"'
          '';

          buildInputs = old.buildInputs ++ [ pkgs.libGL ] ++ libraries;
          configureFlags = old.configureFlags ++ [ "--with-gpu" ];

          meta = old.meta // {
            description = "GNU Emacs fork with LLM-written patches: GPU rendering, bug fixes, speed-ups";
            homepage = "https://github.com/dakra/emacs-dmacs";
            changelog = "https://github.com/dakra/emacs-dmacs/blob/dmacs/CHANGES.md";
            maintainers = [ ];
            platforms = lib.platforms.linux;
          };
        });
    in
    {
      packages = lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        rec {
          default = emacs-pgtk;
          emacs-pgtk = build pkgs { withPgtk = true; } [ pkgs.wayland ];
          emacs-gtk3 = build pkgs { withGTK3 = true; } [ pkgs.libxcb ];
        }
      );
    };
}
