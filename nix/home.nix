# home-manager module: install these dotfiles on a NixOS machine.
#
# This is the Nix-side face of the repo, and it is DELIBERATELY the only thing
# a Nix consumer needs to know about. It reads ../manifests/, so a consumer
# never learns this repo's internal layout — the dependency points one way and
# stays shallow:
#
#     it_infra  ---(pinned flake input)--->  sidorenko_dotfiles
#
# never the reverse. An earlier arrangement had the manifests living in the
# it_infra repo and install.sh reaching INTO it, which made this repo
# non-standalone: a fresh Ubuntu box needed two clones before install.sh could
# place a single file. Standalone use is a hard requirement, so the facts live
# here and Nix consumers import them.
#
# Nothing here is specific to one machine or one user. Everything that varies
# is an option below.
#
# ./nixos.nix IS THE COMPANION, not an alternative. This module owns everything
# that lives in a $HOME; that one puts the package set into
# environment.systemPackages so root and every other account get the toolchain
# too. A host that imports both sets `managePackages = false` here, so the list
# is declared once. See that file, and nix/INTERFACE.md § the two modules.
#
# PINNED FOR PACKAGES, LIVE FOR LINKS. The two manifests are read at two
# different moments, on purpose:
#
#   home.packages   at EVALUATION, from the pinned flake input. A rebuild is
#                   then reproducible and cannot be changed by an uncommitted
#                   edit in somebody's working tree.
#   the link table  at ACTIVATION, from the LIVE working tree named by
#                   `livePath`. So the symlinks point at files you can edit and
#                   see take effect immediately, exactly as on Ubuntu.
#
# Those two can disagree when the working tree has moved past the pinned rev.
# That is not hidden: the activation script compares them and says so.
{ config, lib, pkgs, ... }:

let
  cfg = config.sidorenkoDotfiles;

  manifest = import ./manifest.nix { inherit lib; };

  ctx = {
    gui = cfg.gui;
    nixos = true;
    platform = "linux";
  };

  # The manifests and their appliers as a store directory, preserving layout:
  # the scripts locate manifest-lib.sh and the .txt files relative to their own
  # path, so they must stay siblings.
  tools = ../manifests;

  # Package list, resolved at evaluation time against the consumer's nixpkgs.
  # Throws naming the offending attribute rather than failing deep inside a
  # module; ../manifests/validate.sh catches it earlier still.
  dotfilePackages = manifest.packagesFrom pkgs ctx;

  # Which file is the shell rc, and which rcs source it, both read from
  # links.txt so "shrc is the shell rc" is stated in exactly one place.
  shellRow = manifest.singleLinkOfKind "shell-source" ctx;

  shellInit = ''
    # >>> sidorenko_dotfiles >>>
    # Managed by the sidorenko_dotfiles home-manager module
    # (links.txt: shell-source). Do not edit by hand.
    export SIDORENKO_DOTFILES="${cfg.livePath}"
    if [ -r "$SIDORENKO_DOTFILES/${shellRow.source}" ]; then
      . "$SIDORENKO_DOTFILES/${shellRow.source}"
    fi
    # <<< sidorenko_dotfiles <<<
  '';

  gitIncludes =
    map (r: { path = "${cfg.livePath}/${r.source}"; })
      (manifest.linksOfKind "git-include" ctx);

  # Tools the appliers shell out to. Activation runs with a deliberately small
  # PATH, so anything not named here is simply absent.
  scriptPath = lib.makeBinPath (with pkgs; [
    bash coreutils gnugrep gnused gawk diffutils findutils glib git
  ]);

  # GTK4's own GSettings schemas, and nothing else of GTK4, for the user
  # profile. gsettings.txt sets a GTK4 key (the file chooser's show-hidden),
  # and on NixOS that schema is in no profile at all: GTK4 apps see it only
  # through their own wrappers, so `gsettings` outside one cannot. Linked into
  # the profile, ../manifests/manifest-lib.sh's gsettings_nixos_schema_dirs
  # finds it the same way it finds every other package's. GTK4 is already in
  # any GNOME closure, so this adds one directory of symlinks.
  gtk4Schemas = pkgs.runCommand "gtk4-gsettings-schemas" { } ''
    mkdir -p $out/share/gsettings-schemas
    ln -s ${pkgs.gtk4}/share/gsettings-schemas/${pkgs.gtk4.name} $out/share/gsettings-schemas/
  '';

  # The memory monitor in the top bar (../manifests/gsettings.txt, Astra
  # Monitor). Its schema stays inside the extension's directory, where
  # gsettings_extension_schema_dirs finds it for the gsettings unit below.
  astraMonitor = pkgs.gnomeExtensions.astra-monitor;

in
{
  options.sidorenkoDotfiles = {
    enable = lib.mkEnableOption "the sidorenko_dotfiles configuration" // {
      default = true;
    };

    livePath = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.sidorenko_dotfiles";
      description = ''
        Where the dotfiles working tree lives on the target machine, as a
        STRING rather than a Nix path. A path would copy the whole repo into
        the store and make every symlink point at an immutable copy — the
        opposite of the live-edit behaviour this module is built around.
      '';
    };

    gui = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether this machine has a graphical session. Gates the `gui`-tagged
        rows of packages.txt and links.txt, so a headless host does not pull in
        wl-clipboard or try to place Firefox prefs.
      '';
    };

    onConflict = lib.mkOption {
      type = lib.types.enum [ "replace" "skip" ];
      default = "replace";
      description = ''
        What activation does when a link's target already exists as something
        that is not this repo's link — typically a default an application wrote
        before the dotfiles were cloned (Claude Code's settings.json, a
        one-line alacritty.toml).

        `replace` (the default): move it aside to
        `<target>.pre-dotfiles.<timestamp>`, place the link, and say so in the
        activation's journal. Nothing is lost, and the machine ends up
        configured.

        `skip`: leave it, warn, and place nothing there, which leaves a fresh
        install with those links missing and only a journal warning to show
        for it.
      '';
    };

    manageGnomeSettings = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Install the user unit that applies gsettings.txt at graphical-session
        start. Turn off on a host where something else owns GNOME preferences.
      '';
    };

    managePackages = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to install packages.txt into this user's profile.

        Turn it OFF on a host that imports ./nixos.nix, which installs the same
        list into `environment.systemPackages` so root and every other account
        get it too. Leaving both on is not an error — the derivations are
        identical — but the user profile would then shadow the system one on
        PATH, and a later divergence between the two would be invisible.

        Everything else this module does is unaffected: the symlinks, the shell
        rc wiring, the git includes and the gsettings unit are all $HOME-scoped
        and have no system-wide equivalent.
      '';
    };

    sourceRev = lib.mkOption {
      type = lib.types.str;
      default = "unknown";
      description = ''
        The revision of this repo that the consumer pinned. Used only to warn
        at activation when the live working tree has moved past it, since the
        package list comes from the pin while the links come from the tree.
        Consumers should pass `self.rev or "dirty"`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Empty when the host installs the list system-wide instead; see
    # `managePackages` above and ./nixos.nix.
    home.packages = lib.optionals cfg.managePackages (dotfilePackages
      ++ lib.optionals cfg.gui [
        # The Nerd Font, natively. The Ubuntu path copies the .otf out of the
        # repo into ~/.local/share/fonts (links.txt `copy` row, tagged
        # no-nixos); here the packaged font is strictly better — fontconfig
        # finds it in the profile with no cache step to get wrong.
        pkgs.nerd-fonts.droid-sans-mono
      ])
      # Whatever `managePackages` says: it belongs to the gsettings layer, not
      # to packages.txt. See `gtk4Schemas` above.
      ++ lib.optional (cfg.gui && cfg.manageGnomeSettings) gtk4Schemas
      # Astra Monitor, the memory plot in the top bar, for the same reason:
      # its panel settings are rows in ../manifests/gsettings.txt, which also
      # says why this extension. install.sh fetches it from
      # extensions.gnome.org; here it is nixpkgs' build of the same one.
      ++ lib.optional (cfg.gui && cfg.manageGnomeSettings) astraMonitor;

    # ...and switched on. enabled-extensions is a LIST, and home-manager joins
    # the lists every module gives it, so a consumer that enables extensions
    # of its own declares the same key beside this one rather than instead of
    # it. Rewritten at every activation: an extension switched off in the
    # Extensions app comes back at the next one. disable-user-extensions is
    # GNOME's global switch for every extension not shipped with the Shell;
    # install.sh clears it too.
    dconf.settings."org/gnome/shell" = lib.mkIf (cfg.gui && cfg.manageGnomeSettings) {
      enabled-extensions = [ astraMonitor.extensionUuid ];
      disable-user-extensions = false;
    };

    # Left on regardless of `managePackages`: with the font installed
    # system-wide through ./nixos.nix this is what makes the user's fontconfig
    # see it, and it costs one config file either way.
    fonts.fontconfig.enable = cfg.gui;

    # shrc reads this to locate its own repo; exported so non-interactive
    # shells, which never source .bashrc, still find it.
    home.sessionVariables.SIDORENKO_DOTFILES = cfg.livePath;

    # --- Shells -------------------------------------------------------------
    # home-manager owns ~/.bashrc and ~/.zshrc here, which is exactly why
    # apply-links.sh does NOT handle the shell-source row: those files are
    # read-only symlinks into the store and cannot be appended to.
    #
    # shrc does its own zsh-plugin loading, so the home-manager plugin options
    # are left OFF — enabling them would load each plugin twice.
    #
    # This comment used to add "home.packages populates ~/.nix-profile just as
    # nix-env does on Ubuntu, so that keeps working untouched". That was FALSE,
    # and it cost both plugins. `useUserPackages = true` installs into
    # /etc/profiles/per-user/$USER and does NOT populate ~/.nix-profile, which
    # on this host still points at the empty nix-env profile. shrc looked only
    # under ~/.nix-profile/share, found nothing, and zsh-autosuggestions and
    # zsh-syntax-highlighting were installed and loaded by nobody.
    #
    # Nothing caught it: both are tagged `nobin` in packages.txt precisely
    # because they put no command on PATH, so the package check skips them, and
    # a plugin that fails to load is invisible to a shell that still starts.
    # shrc now searches every layout we use, and verify-applied.sh asserts the
    # plugins are actually resident rather than merely installed.
    programs.bash = {
      enable = true;
      initExtra = shellInit;
    };

    programs.zsh = {
      enable = true;
      autosuggestion.enable = false;
      syntaxHighlighting.enable = false;
      initContent = shellInit;
    };

    # --- Git ----------------------------------------------------------------
    # Only the includes are declared. The identity, aliases and everything else
    # stay in the repo's own gitconfig, so this is a pointer rather than a
    # second copy of the configuration.
    programs.git = {
      enable = true;
      includes = gitIncludes;
    };

    # --- SSH ----------------------------------------------------------------
    # programs.ssh is deliberately NOT enabled. It would make home-manager own
    # ~/.ssh/config, replacing whatever per-host blocks and IdentityFile lines
    # the machine already has — on the host this was written for, that file
    # names the deploy key its own git remote uses, so owning it would break
    # `git fetch` on the machine doing the rebuild. apply-links.sh appends an
    # Include instead, and keeps it last so per-host blocks still win.

    # --- Apply the manifests ------------------------------------------------
    home.activation.sidorenkoDotfileLinks =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        export PATH="${scriptPath}:$PATH"
        export SIDORENKO_DOTFILES="${cfg.livePath}"

        if [ ! -d "${cfg.livePath}" ]; then
          echo "[sidorenko_dotfiles] ${cfg.livePath} is not present — skipping links."
          echo "[sidorenko_dotfiles] Clone it with:"
          echo "[sidorenko_dotfiles]   git clone https://github.com/AlexanderSidorenko/sidorenko_dotfiles ${cfg.livePath}"
        else
          # Links come from the LIVE tree, packages from the PIN. Say so when
          # the two have diverged, because the symptom otherwise is a link
          # whose source is missing, or a tool that is on PATH but unconfigured.
          live_rev="$(git -C "${cfg.livePath}" rev-parse HEAD 2>/dev/null || echo unknown)"
          if [ "${cfg.sourceRev}" != unknown ] && [ "$live_rev" != unknown ] &&
             [ "$live_rev" != "${cfg.sourceRev}" ]; then
            echo "[sidorenko_dotfiles] NOTE: the pinned rev and the working tree differ."
            echo "[sidorenko_dotfiles]   packages came from ${cfg.sourceRev}"
            echo "[sidorenko_dotfiles]   links come from     $live_rev (live)"
            echo "[sidorenko_dotfiles]   Bump the flake input to match once the tree is pushed."
          fi

          # The appliers come from the PINNED store copy, not the live tree:
          # an activation must run code that was reviewed as part of the system
          # closure, not whatever happens to be checked out right now. Only the
          # link TABLE is read live, via --links.
          #
          # on-conflict: `onConflict` above. With `replace`, a real file in
          # $HOME is never deleted, only moved aside to
          # <target>.pre-dotfiles.<timestamp> and named in this journal, so the
          # replacement is never silent. Exit 3 means "applied, but something
          # was skipped" — a warning. Anything else is reported loudly but
          # still does not abort activation: a dotfile problem must not make
          # the system un-rebuildable.
          rc=0
          ${pkgs.bash}/bin/bash ${tools}/apply-links.sh \
            --dotdir "${cfg.livePath}" \
            --links "${cfg.livePath}/manifests/links.txt" \
            --nixos --on-conflict ${cfg.onConflict} --quiet \
            ${if cfg.gui then "--gui" else "--no-gui"} || rc=$?
          case "$rc" in
            0) : ;;
            3) echo "[sidorenko_dotfiles] some links were skipped (see above)." ;;
            *) echo "[sidorenko_dotfiles] WARNING: apply-links.sh failed (exit $rc)." ;;
          esac
        fi
      '';

    # GSettings needs a live session bus, which does not exist during
    # activation (a rebuild can happen over SSH with no graphical session at
    # all). So this runs as a user unit tied to the graphical session, where
    # the bus is guaranteed. Idempotent, so running it at every login is cheap
    # and self-healing if something changes a key by hand.
    systemd.user.services.sidorenko-gsettings = lib.mkIf (cfg.gui && cfg.manageGnomeSettings) {
      Unit = {
        Description = "Apply sidorenko_dotfiles GSettings preferences";
        After = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${pkgs.bash}/bin/bash ${tools}/apply-gsettings.sh --nixos --quiet";
        Environment = [ "PATH=${scriptPath}" ];
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  };
}
