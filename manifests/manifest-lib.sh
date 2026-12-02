#!/usr/bin/env bash
# Shared parser for the manifests in this directory.
#
# Sourced by:
#   ./apply-gsettings.sh                     — the two gsettings_*_schema_dirs only
#   ./validate.sh                            — checks the manifests
#   ./apply-links.sh                         — applies links.txt
#   ./verify-applied.sh                      — measures what the appliers did
#
# Run as a command instead — `bash manifest-lib.sh <function> <args>`, see the
# end of this file — by the two callers that zsh reaches through shrc:
#   ~/.sidorenko_dotfiles/nix-packages.sh    — Ubuntu package install
#   ~/.sidorenko_dotfiles/shrc               — dotfiles_doctor
#
# The point of a library rather than three parsers is the same point as the
# manifests themselves: the FORMAT is also a fact, and a second implementation
# of it is a second thing to drift. The Nix side has its own reader in
# ../nix/home.nix because Nix cannot source bash — that one is the single
# unavoidable reimplementation, and ./validate.sh exists partly to prove the
# two agree on the same file.
#
# Pure bash 4+, no external commands in the hot path: this runs on a fresh
# Ubuntu box before any Nix package (jq, python) is installed.

# Strip comments and surrounding whitespace from one line.
# A '#' only starts a comment when it is at line start or preceded by
# whitespace, so a '#' inside a value is kept.
_manifest_strip() {
  local line="$1"
  line="${line%%$'\t'#*}"
  line="${line%%' '#*}"
  [[ $line == '#'* ]] && line=''
  # Trim leading/trailing whitespace.
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  printf '%s' "$line"
}

# Does the comma-separated tag list $1 contain tag $2?
_manifest_has_tag() {
  local tags=",${1}," t=",${2},"
  [[ $tags == *"$t"* ]]
}

# manifest_packages <file> [--platform linux|darwin] [--gui|--no-gui] [--nixos]
#
# Prints one package name per line, filtered by tag. Defaults: platform from
# uname, GUI off, not NixOS.
manifest_packages() {
  local file="$1"; shift
  local platform gui=0 nixos=0
  platform="$(uname | tr '[:upper:]' '[:lower:]')"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --platform)  platform="$2"; shift ;;
      --gui)       gui=1 ;;
      --no-gui)    gui=0 ;;
      --nixos)     nixos=1 ;;
      --no-nixos)  nixos=0 ;;
      *) printf 'manifest_packages: unknown option %s\n' "$1" >&2; return 2 ;;
    esac
    shift
  done

  [[ -r $file ]] || { printf 'manifest_packages: cannot read %s\n' "$file" >&2; return 1; }

  local raw name tags
  while IFS= read -r raw || [[ -n $raw ]]; do
    raw="$(_manifest_strip "$raw")"
    [[ -n $raw ]] || continue

    # Split on whitespace: first field is the name, second (if any) is tags.
    read -r name tags <<<"$raw"
    [[ -n $name ]] || continue
    tags="${tags:-}"

    # Tag gates.
    if _manifest_has_tag "$tags" linux && [[ $platform != linux ]]; then continue; fi
    if _manifest_has_tag "$tags" darwin && [[ $platform != darwin ]]; then continue; fi
    if _manifest_has_tag "$tags" gui && (( ! gui )); then continue; fi
    if _manifest_has_tag "$tags" no-nixos && (( nixos )); then continue; fi

    printf '%s\n' "$name"
  done <"$file"
}

# manifest_binaries <file> [same options as manifest_packages]
#
# Prints the COMMAND each selected package puts on PATH, one per line:
# the bin:NAME tag when present, otherwise the package name. Packages tagged
# nobin (shell plugins, coreutils) are omitted — they have nothing to check.
#
# This is what shrc's dotfiles_doctor iterates, instead of its own array.
manifest_binaries() {
  local file="$1"; shift
  local raw name tags t bin

  # Index the tag field by package name, then let manifest_packages do the
  # gating — so the platform/gui/nixos rules have exactly one implementation.
  local -A TAGS=()
  while IFS= read -r raw; do
    raw="$(_manifest_strip "$raw")"
    [[ -n $raw ]] || continue
    read -r name tags <<<"$raw"
    [[ -n $name ]] || continue
    TAGS["$name"]="${tags:-}"
  done <"$file"

  while IFS= read -r name; do
    [[ -n $name ]] || continue
    tags="${TAGS[$name]:-}"
    _manifest_has_tag "$tags" nobin && continue

    bin="$name"
    IFS=',' read -ra _tl <<<"$tags"
    for t in "${_tl[@]}"; do
      case "$t" in bin:*) bin="${t#bin:}" ;; esac
    done
    printf '%s\n' "$bin"
  done < <(manifest_packages "$file" "$@")
}

# manifest_links <file> [--platform linux|darwin] [--gui|--no-gui] [--nixos]
#
# Prints one TAB-separated row per link: kind \t source \t target \t tags
#
# The platform gate matters as much here as it does for packages: the font row
# exists twice, once per OS, because the user font directory differs
# (.local/share/fonts vs Library/Fonts). Without this gate both rows applied on
# both systems.
manifest_links() {
  local file="$1"; shift
  local gui=0 nixos=0 platform
  platform="$(uname | tr '[:upper:]' '[:lower:]')"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --platform)  platform="$2"; shift ;;
      --gui)       gui=1 ;;
      --no-gui)    gui=0 ;;
      --nixos)     nixos=1 ;;
      --no-nixos)  nixos=0 ;;
      *) printf 'manifest_links: unknown option %s\n' "$1" >&2; return 2 ;;
    esac
    shift
  done

  [[ -r $file ]] || { printf 'manifest_links: cannot read %s\n' "$file" >&2; return 1; }

  local raw kind src dest tags
  while IFS= read -r raw || [[ -n $raw ]]; do
    raw="$(_manifest_strip "$raw")"
    [[ -n $raw ]] || continue

    read -r kind src dest tags <<<"$raw"
    [[ -n $kind && -n $src && -n $dest ]] || {
      printf 'manifest_links: malformed row (need kind src target): %s\n' "$raw" >&2
      return 1
    }
    tags="${tags:-}"

    if _manifest_has_tag "$tags" linux && [[ $platform != linux ]]; then continue; fi
    if _manifest_has_tag "$tags" darwin && [[ $platform != darwin ]]; then continue; fi
    if _manifest_has_tag "$tags" gui && (( ! gui )); then continue; fi
    if _manifest_has_tag "$tags" no-nixos && (( nixos )); then continue; fi
    if _manifest_has_tag "$tags" nixos-only && (( ! nixos )); then continue; fi

    printf '%s\t%s\t%s\t%s\n' "$kind" "$src" "$dest" "$tags"
  done <"$file"
}

# gsettings_nixos_schema_dirs
#
# Extends XDG_DATA_DIRS, in place, with every per-package GSettings schema
# directory a NixOS profile carries. Called by ./apply-gsettings.sh and
# ./verify-applied.sh on NixOS only, before either asks `gsettings` anything.
#
# WHY IT IS NEEDED. On NixOS no compiled schema directory holds everything: each
# package keeps its own under <profile>/share/gsettings-schemas/<name>/, and
# which of those a process can see depends on who started it. GNOME's user
# systemd manager sees GNOME's own set and nothing else, so the gsettings unit
# found no Nautilus and no GTK4 schema and skipped their rows, silently, at
# every login: "show hidden files" never applied. A terminal started from GNOME
# sees a different set again, so the verifier and the applier could disagree
# about the same row.
#
# Appended, not prepended, so whatever the session already names wins. An
# unset XDG_DATA_DIRS means the XDG default, which is restated first, because
# setting the variable at all replaces that default.
gsettings_nixos_schema_dirs() {
  local d extra=""
  for d in /run/current-system/sw/share/gsettings-schemas/* \
           "/etc/profiles/per-user/${USER:-$(id -un)}/share/gsettings-schemas"/* \
           "${HOME:-/nonexistent}/.nix-profile/share/gsettings-schemas"/*; do
    [[ -d $d/glib-2.0/schemas ]] && extra+="${extra:+:}${d}"
  done
  [[ -n $extra ]] || return 0
  export XDG_DATA_DIRS="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:${extra}"
}

# gsettings_extension_schema_dirs
#
# Extends GSETTINGS_SCHEMA_DIR, in place, with the schema directory of every
# installed GNOME Shell extension, so gsettings.txt can set an extension's keys
# by schema like any other key (Astra Monitor's panel, for one). Called by
# ./apply-gsettings.sh and ./verify-applied.sh on every platform, before either
# asks `gsettings` anything.
#
# WHY IT IS NEEDED. An extension ships its schema compiled inside its own
# directory, <datadir>/gnome-shell/extensions/<uuid>/schemas/, and GNOME Shell
# loads it from there itself; nothing puts it on gsettings' search path, so to
# the `gsettings` command the schema does not exist. GSETTINGS_SCHEMA_DIR takes
# a colon-separated list and is searched IN ADDITION to the XDG data dirs.
#
# The places an extension can be: the NixOS system and per-user profiles, a Nix
# profile, the user's own data dir (where `gnome-extensions install` puts one
# from extensions.gnome.org), and the system's. A directory without a compiled
# schema is skipped. Appended, so whatever the caller already set wins.
gsettings_extension_schema_dirs() {
  local d extra=""
  for d in /run/current-system/sw/share/gnome-shell/extensions/*/schemas \
           "/etc/profiles/per-user/${USER:-$(id -un)}/share/gnome-shell/extensions"/*/schemas \
           "${HOME:-/nonexistent}/.nix-profile/share/gnome-shell/extensions"/*/schemas \
           "${XDG_DATA_HOME:-${HOME:-/nonexistent}/.local/share}/gnome-shell/extensions"/*/schemas \
           /usr/local/share/gnome-shell/extensions/*/schemas \
           /usr/share/gnome-shell/extensions/*/schemas; do
    [[ -f $d/gschemas.compiled ]] && extra+="${extra:+:}${d}"
  done
  [[ -n $extra ]] || return 0
  export GSETTINGS_SCHEMA_DIR="${GSETTINGS_SCHEMA_DIR:+${GSETTINGS_SCHEMA_DIR}:}${extra}"
}

# Executed rather than sourced: run the named function. This is how a shell
# that is not bash uses the parser. shrc is sourced into zsh as well, and zsh
# runs this file wrong without a single error — under its extended_glob, the
# `' '#*` in _manifest_strip means "any run of spaces, then anything", which
# blanks every line, so manifest_packages prints nothing at all.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  "$@"
fi
