#!/usr/bin/env bash
# ssh-host-setup.sh — make a key for one SSH destination, wire it into
# ~/.ssh/config and install it there. Interactive. Run it again to give the
# same destination another key: another kind, or another YubiKey.
#
# KINDS OF KEY
#   tpm      Made inside this machine's TPM by ssh-tpm-keygen and served by
#            ssh-tpm-agent. The private half never exists outside the TPM: the
#            .tpm file is useless on any other machine, so a compromise of this
#            one leaves nothing behind that still works. ECDSA P-256, because
#            TPMs have no Ed25519. Gone if the TPM is cleared or reset, which is
#            what the YubiKey keys are for. ssh can use it only through the
#            agent, so its block names the agent's socket (below).
#   yubikey  A resident ed25519-sk credential with verify-required, made inside
#            one YubiKey: a touch plus the FIDO2 PIN on every use. Run once per
#            token. The file in ~/.ssh is only a handle; ssh-restore-yk
#            recreates it on any machine from the token, under the name below
#            (`ssh-keygen -K` alone names it id_ed25519_sk_rk_<name>-<label>).
#            Installed with the verify-required option, so the server demands
#            the PIN as well.
#   file     A plain key file on disk, as this script always made. For
#            machines with no TPM.
#
# FILES, in ~/.ssh (<this> is this machine's hostname, <name> the destination):
#   tpm      id_ecdsa_tpm_<this>_<name>.tpm and .pub
#   yubikey  id_ed25519_yk_<name>_<label> and .pub   (application ssh:<name>-<label>)
#   file     id_<alg>_<this>_<name> and .pub
#
# ~/.ssh/config gets one `Host <name>` block per destination, written above the
# sidorenko_dotfiles Include so the block wins over its `Host *` defaults. A
# later run adds an IdentityFile line to the existing block (and IdentitiesOnly
# yes if it is missing) instead of writing a second block. A YubiKey's handle
# goes in a `Match originalhost <name> exec "yk-plugged <serial>"` block of its
# own after the Host block, so it is offered only while its token is plugged
# in (bin/yk-plugged); without ykman the serial is unknown, and the handle goes
# in the Host block instead. ssh tries the Host block's keys first, so the TPM
# key is used without a touch and a YubiKey only when the TPM key is gone or
# refused.
#
# A TPM key's block also gets `IdentityAgent /run/user/%i/ssh-tpm-agent.sock`,
# so ssh finds the key whatever SSH_AUTH_SOCK is: unset in a service or a cron
# job, or another agent's on a machine where ssh-tpm-agent is not the session's.
# Without it ssh falls back to reading the .pub as a private key, and refuses
# it as "UNPROTECTED". The socket is named by uid (%i), not by
# ${XDG_RUNTIME_DIR}: ssh refuses the whole config, every Host in it, when a
# variable it names is unset, as it is for a system service. ssh keeps the
# first IdentityAgent it reads, so a destination that already resolves to
# another one (`IdentityAgent none`, on a host only YubiKeys reach) stops the
# run before any key is made.
#
# INSTALLING happens over ssh, logging in with a password or with a key that
# already works, and is idempotent: a key already in authorized_keys is not
# added again. Where ssh cannot write authorized_keys (a git forge, RouterOS, a
# host whose keys are declared in a repo) the script prints the key to paste.
# Then, if asked, it logs in once on a fresh connection that can use ONLY the
# new key, and says plainly whether that worked.
#
# SSH_HOST_SETUP_DIR=<dir> works on <dir> instead of ~/.ssh and runs ssh with
# -F <dir>/config. It exists for testing; a real run leaves it unset.
set -euo pipefail

# Key names, the ~/.ssh/config edits and the YubiKey PIN check, shared with
# ssh-restore-yk.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/ssh-keys.sh"

GREEN="$(printf '\033[0;32m')"
BLUE="$(printf '\033[0;34m')"
RED="$(printf '\033[0;31m')"
YELLOW="$(printf '\033[0;33m')"
RESET="$(printf '\033[0m')"

green() { printf "%b%s%b\n" "$GREEN" "$1" "$RESET"; }
blue() { printf "%b%s%b\n" "$BLUE" "$1" "$RESET"; }
yellow() { printf "%b%s%b\n" "$YELLOW" "$1" "$RESET"; }
die() {
  printf "%b%s%b\n" "$RED" "$1" "$RESET" >&2
  exit 1
}

print_diff_colorized() {
  while IFS= read -r line; do
    case "${line}" in
    "+++"* | "---"* | "@@"*) printf "%b%s%b\n" "$BLUE" "${line}" "$RESET" ;;
    "+"*) printf "%b%s%b\n" "$GREEN" "${line}" "$RESET" ;;
    "-"*) printf "%b%s%b\n" "$RED" "${line}" "$RESET" ;;
    *) printf "%s\n" "${line}" ;;
    esac
  done
}

# ask <question> [default] — the prompt goes to stderr so $(ask ...) captures
# only the answer.
ask() {
  local question="$1" default="${2:-}" answer=""
  if [[ -n "${default}" ]]; then
    printf "%b%s [%b%s%b]: %b" "$GREEN" "${question}" "$BLUE" "${default}" "$GREEN" "$RESET" >&2
  else
    printf "%b%s: %b" "$GREEN" "${question}" "$RESET" >&2
  fi
  read -r answer || true
  printf '%s' "${answer:-$default}"
}

# yk_only_serial — the serial of the one YubiKey plugged in; dies unless
# there is exactly one, so a credential lands on the token you mean.
yk_only_serial() {
  local s serials=()
  while IFS= read -r s; do # a read loop, not mapfile: macOS's stock bash 3.2 has none
    [[ -n "${s}" ]] && serials+=("${s}")
  done < <(ykman list --serials 2>/dev/null || true)
  ((${#serials[@]} == 1)) ||
    die "Plug in exactly one YubiKey (found ${#serials[@]}), so the credential lands on the token you mean."
  printf '%s' "${serials[0]}"
}

ssh_dir="${SSH_HOST_SETUP_DIR:-$HOME/.ssh}"
config_path="${ssh_dir}/config"
# ssh, reading the config this run edits. Under SSH_HOST_SETUP_DIR a config
# not written yet is an empty one: ssh -F on a missing file is an error.
cfg_ssh() {
  if [[ -z "${SSH_HOST_SETUP_DIR:-}" ]]; then
    ssh "$@"
  elif [[ -f "${config_path}" ]]; then
    ssh -F "${config_path}" "$@"
  else
    ssh -F /dev/null "$@"
  fi
}

# id -un can fail when sssd/winbind NSS lookups break.
# Fall back to $USER / $LOGNAME; if all empty, the prompt below will require input.
default_username="$(id -un 2>/dev/null || true)"
default_username="${default_username:-${USER:-${LOGNAME:-}}}"
hostname_full="$(hostname 2>/dev/null || uname -n)"
hostname_safe="$(safe_name "${hostname_full}")"

# --- The destination --------------------------------------------------------

friendly_name="$(ask "Friendly name for SSH host")"
[[ -n "${friendly_name}" ]] || die "Friendly name is required."
[[ "${friendly_name}" =~ ^[A-Za-z0-9._-]+$ ]] ||
  die "Friendly name: letters, digits, dots, dashes, underscores (it becomes a Host pattern)."
friendly_safe="$(safe_name "${friendly_name}")"

mkdir -p "${ssh_dir}"
chmod 700 "${ssh_dir}"

# The `Host <name>` block for exactly this name, if the config has one.
print_block() { ssh_config_block "${config_path}" "${friendly_name}"; }

block_existed=0
if [[ -n "$(print_block)" ]]; then
  block_existed=1
  green "${config_path} already has a block for ${friendly_name}; this run adds a key to it:"
  print_block | sed 's/^/    /'
  username="$(cfg_ssh -G "${friendly_name}" | awk '$1 == "user" { print $2; exit }')"
else
  address_line="$(ask "Remote host address(es) (space-separated)")"
  [[ -n "${address_line}" ]] || die "At least one address is required."
  username="$(ask "Username" "${default_username}")"
  [[ -n "${username}" ]] || die "Username is required."
fi

# --- The kind of key --------------------------------------------------------

# ssh-tpm-agent's socket: its own SSH_TPM_AUTH_SOCK, else where its systemd
# unit puts it.
tpm_socket() {
  if [[ -n "${SSH_TPM_AUTH_SOCK:-}" ]]; then
    printf '%s' "${SSH_TPM_AUTH_SOCK}"
  else
    printf '%s/ssh-tpm-agent.sock' "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  fi
}

# The same socket as ~/.ssh/config names it: by %i where it is the usual one.
tpm_agent_conf() {
  local sock
  sock="$(tpm_socket)"
  if [[ "${sock}" == "/run/user/$(id -u)/ssh-tpm-agent.sock" ]]; then
    printf '%s' '/run/user/%i/ssh-tpm-agent.sock'
  else
    printf '%s' "${sock}"
  fi
}

# The _SSH_TPM_AGENT_SIMULATOR / SSH_TPM_AGENT_SWTPM switches are
# ssh-tpm-agent's own test TPMs; with either set there is no device to check.
tpm_usable() {
  command -v ssh-tpm-keygen >/dev/null 2>&1 || return 1
  [[ -n "${_SSH_TPM_AGENT_SIMULATOR:-}${SSH_TPM_AGENT_SWTPM:-}" ]] && return 0
  [[ -r /dev/tpmrm0 && -w /dev/tpmrm0 ]]
}

default_kind="file"
if tpm_usable; then default_kind=tpm; fi
kind="$(ask "Key kind: tpm, yubikey or file" "${default_kind}")"
case "${kind}" in
t | tpm) kind=tpm ;;
y | yk | yubikey) kind=yubikey ;;
f | file) kind="file" ;;
*) die "Unknown key kind: ${kind} (tpm, yubikey or file)." ;;
esac

if [[ "${kind}" == tpm ]] && ! tpm_usable; then
  command -v ssh-tpm-keygen >/dev/null 2>&1 ||
    die "ssh-tpm-keygen is not installed. It comes with ssh-tpm-agent: on Ubuntu, install.sh with its Nix packages and apt steps (they add the tss group and the agent's socket), then log in again; on NixOS, security.tpm2.enable, the tss group, and home-manager's services.ssh-tpm-agent."
  die "No read/write access to /dev/tpmrm0. Is ${default_username} in the tss group? A new group takes effect at the next login. ls -l /dev/tpmrm0"
fi

if [[ "${kind}" == tpm ]]; then
  current_agent="$(cfg_ssh -G "${friendly_name}" | awk '$1 == "identityagent" { $1 = ""; sub(/^ /, ""); print; exit }')"
  if [[ -n "${current_agent}" && "${current_agent}" != "$(tpm_socket)" ]]; then
    die "ssh resolves IdentityAgent ${current_agent} for ${friendly_name}, and keeps the first value it reads, so a TPM key there would never reach ssh-tpm-agent ($(tpm_socket)). If ${friendly_name} is meant to take a TPM key, change that line in ${config_path} first."
  fi
fi

# reuse / overwrite / abort, for a key whose files are already there.
existing_choice() {
  local choice
  choice="$(ask "A key already exists at $1. Reuse it (r), overwrite it (o) or abort (a)?" r)"
  case "${choice}" in
  r | reuse) echo reuse ;;
  o | overwrite) echo overwrite ;;
  *) echo abort ;;
  esac
}

# What this run made (or reused), in parallel arrays.
new_idfiles=() # the path the config's IdentityFile names
new_pubs=()    # the public key file
new_kinds=()   # tpm | yubikey | file
new_opts=()    # authorized_keys options for the line, if any
new_serials=() # the YubiKey that holds it; empty for other kinds, or unknown

case "${kind}" in
tpm)
  key_path="${ssh_dir}/id_ecdsa_tpm_${hostname_safe}_${friendly_safe}"
  generate=1
  if [[ -e "${key_path}.tpm" || -e "${key_path}.pub" ]]; then
    case "$(existing_choice "${key_path}.tpm")" in
    reuse) generate=0 ;;
    overwrite) rm -f -- "${key_path}.tpm" "${key_path}.pub" ;;
    *) green "Aborting."; exit 0 ;;
    esac
  fi
  if ((generate)); then
    green "Generating the key inside the TPM. A PIN is optional: empty means the agent signs without asking."
    ssh-tpm-keygen -t ecdsa -f "${key_path}" -C "${hostname_full} tpm -> ${username}@${friendly_name}" ||
      die "ssh-tpm-keygen failed. If it mentions authorization (TPM_RC_BAD_AUTH, AUTH_FAIL), the TPM's owner hierarchy has a password, which Windows or a provisioning tool may have set. Check with: tpm2_getcap properties-variable | grep ownerAuthSet"
  fi
  sock="$(tpm_socket)"
  if [[ -S "${sock}" ]]; then
    SSH_TPM_AUTH_SOCK="${sock}" ssh-tpm-add "${key_path}.tpm" ||
      yellow "ssh-tpm-add failed; ssh-tpm-agent will load the key from ${ssh_dir} when it next starts."
  else
    yellow "ssh-tpm-agent is not running here; it loads the key from ${ssh_dir} when it starts."
  fi
  new_idfiles+=("${key_path}.pub")
  new_pubs+=("${key_path}.pub")
  new_kinds+=(tpm)
  new_opts+=("")
  new_serials+=("")
  ;;

yubikey)
  ssh -Q key 2>/dev/null | grep -qx 'sk-ssh-ed25519@openssh.com' ||
    die "This OpenSSH cannot make security-key keys (it was built without FIDO support)."
  # The tokens this run has given a credential, space-separated: a second
  # credential for one destination belongs on another token, and a swap that
  # did not happen would otherwise put both on the first.
  done_serials=" "
  while :; do
    serial=unknown
    if command -v ykman >/dev/null 2>&1; then
      serial="$(yk_only_serial)"
      if [[ "${done_serials}" == *" ${serial} "* ]]; then
        yellow "YubiKey ${serial} already has a credential for ${friendly_name} from this run."
        ask "Unplug it, plug in the next token, then press Enter" >/dev/null
        continue
      fi
      fido_info="$(ykman --device "${serial}" fido info 2>/dev/null || true)"
      case "$(yk_pin_state "${fido_info}")" in
      notset) die "YubiKey ${serial} has no FIDO2 PIN, and verify-required needs one: ykman fido access change-pin" ;;
      blocked) die "YubiKey ${serial}'s FIDO2 PIN is blocked. Only a FIDO reset (ykman fido reset) brings it back, and that erases every credential on it." ;;
      temporary) die "YubiKey ${serial}'s PIN is temporarily blocked after three wrong tries: unplug it, plug it back in, and run this again." ;;
      set) blue "YubiKey ${serial}: $(yk_pin_tries "${fido_info}") FIDO2 PIN tries left." ;;
      *) yellow "ykman did not say whether YubiKey ${serial} has a FIDO2 PIN, so that goes unchecked." ;;
      esac
    else
      yellow "ykman is not installed, so the token count and its FIDO2 PIN go unchecked; ssh-keygen uses whichever token answers."
    fi

    label="$(ask "Label for this YubiKey (e.g. main, backup)")"
    [[ "${label}" =~ ^[a-z0-9-]+$ ]] || die "Label: lowercase letters, digits and dashes."
    key_path="${ssh_dir}/$(yk_handle "${friendly_safe}" "${label}")"
    application="ssh:${friendly_safe}-${label}"

    generate=1
    if [[ -e "${key_path}" || -e "${key_path}.pub" ]]; then
      case "$(existing_choice "${key_path}")" in
      reuse) generate=0 ;;
      overwrite) rm -f -- "${key_path}" "${key_path}.pub" ;;
      *) green "Aborting."; exit 0 ;;
      esac
    fi
    if ((generate)); then
      # The label prompt sits between the check above and ssh-keygen, which
      # uses whatever token is plugged in when it runs. Checked again, so a
      # token swapped meanwhile cannot take the credential while the comment
      # names the other one.
      if [[ "${serial}" != unknown ]]; then
        now="$(yk_only_serial)"
        [[ "${now}" == "${serial}" ]] ||
          die "YubiKey ${serial} was checked, but ${now} is plugged in now. Run this again with the token you mean."
      fi
      green "Making a resident credential ${application} on YubiKey ${serial}. Touch it when it blinks, then enter its FIDO2 PIN."
      yellow "If ssh-keygen says a credential for ${application} already exists on the token, answering yes REPLACES it, and every server that trusts the old one stops accepting this token. Answer no unless that is what you want."
      ssh-keygen -t ed25519-sk -O resident -O verify-required -O "application=${application}" \
        -C "yk-${label}-${serial} ${username}@${friendly_name}" -N "" -f "${key_path}" ||
        die "ssh-keygen could not make the credential (no FIDO2 PIN? resident slots full? the existing credential kept?)."
    fi
    new_idfiles+=("${key_path}")
    new_pubs+=("${key_path}.pub")
    new_kinds+=(yubikey)
    new_opts+=("verify-required")
    new_serials+=("${serial/#unknown/}")
    [[ "${serial}" != unknown ]] && done_serials+="${serial} "

    another="$(ask "Enrol another YubiKey for ${friendly_name}? (y/n)" n)"
    [[ "${another}" =~ ^[Yy] ]] || break
    ask "Unplug YubiKey ${serial}, plug in the next one, then press Enter" >/dev/null
  done
  ;;

file)
  algorithm="$(ask "Key algorithm" ed25519)"
  key_path="${ssh_dir}/id_${algorithm}_${hostname_safe}_${friendly_safe}"
  generate=1
  if [[ -e "${key_path}" || -e "${key_path}.pub" ]]; then
    case "$(existing_choice "${key_path}")" in
    reuse) generate=0 ;;
    overwrite) rm -f -- "${key_path}" "${key_path}.pub" ;;
    *) green "Aborting."; exit 0 ;;
    esac
  fi
  if ((generate)); then
    ssh-keygen -t "${algorithm}" -f "${key_path}" -C "${hostname_full} -> ${username}@${friendly_name}"
  fi
  new_idfiles+=("${key_path}")
  new_pubs+=("${key_path}.pub")
  new_kinds+=(file)
  new_opts+=("")
  new_serials+=("")
  ;;
esac

for pub in "${new_pubs[@]}"; do
  [[ -r "${pub}" ]] || die "${pub} is missing."
done

green "Key(s):"
for pub in "${new_pubs[@]}"; do
  blue "  ${pub}  $(ssh-keygen -lf "${pub}" | awk '{print $2}')"
done

# --- ~/.ssh/config ----------------------------------------------------------

tmp_config="$(mktemp)"
trap 'rm -f "${tmp_config}" "${tmp_config}.next"' EXIT

# A handle whose YubiKey is known goes in a Match block of its own (header);
# everything else in the Host block. `${a[@]+...}`: bash 3.2 calls an empty
# array unbound under set -u.
in_block=()
for i in "${!new_idfiles[@]}"; do
  [[ -n "${new_serials[$i]}" ]] || in_block+=("${new_idfiles[$i]}")
done
if ((block_existed)); then
  ssh_config_add_ids "${config_path}" "${friendly_name}" ${in_block[@]+"${in_block[@]}"} >"${tmp_config}"
else
  ssh_config_new_block "${config_path}" "${friendly_name}" "${address_line%% *}" "${username}" "" \
    ${in_block[@]+"${in_block[@]}"} >"${tmp_config}"
fi
for i in "${!new_idfiles[@]}"; do
  [[ -n "${new_serials[$i]}" ]] || continue
  ssh_config_names "${tmp_config}" "${new_idfiles[$i]}" && continue
  ssh_config_add_yk "${tmp_config}" "${friendly_name}" "${new_serials[$i]}" "${new_idfiles[$i]}" >"${tmp_config}.next" ||
    die "No Host block for ${friendly_name} to put a YubiKey's Match block after."
  mv -- "${tmp_config}.next" "${tmp_config}"
done
if [[ " ${new_kinds[*]} " == *" tpm "* ]]; then
  ssh_config_add_agent "${tmp_config}" "${friendly_name}" "$(tpm_agent_conf)" >"${tmp_config}.next" ||
    die "No Host block for ${friendly_name} to name ssh-tpm-agent in."
  mv -- "${tmp_config}.next" "${tmp_config}"
fi

green "Proposed ssh config diff:"
if [[ -f "${config_path}" ]]; then
  diff_output="$(diff -u "${config_path}" "${tmp_config}" || true)"
else
  diff_output="$(diff -u /dev/null "${tmp_config}" || true)"
fi
if [[ -n "${diff_output}" ]]; then
  printf "%s\n" "${diff_output}" | print_diff_colorized
  apply_config="$(ask "Apply these changes to ${config_path}? (Y/n)" Y)"
  if [[ "${apply_config}" =~ ^[Yy]$ ]]; then
    cat "${tmp_config}" >"${config_path}"
    chmod 600 "${config_path}"
    green "ssh config updated."
  else
    green "Skipped ssh config update."
  fi
else
  blue "(no changes: the block already names these keys)"
fi

# --- Installing -------------------------------------------------------------

default_install=p
if ((block_existed)); then default_install=k; fi
# A git forge takes keys in its web UI only; ssh there runs no commands.
dest_host="$(cfg_ssh -G "${friendly_name}" | awk '$1 == "hostname" { print $2; exit }')"
if [[ "${username}" == git || "${dest_host}" == *github.com || "${dest_host}" == *gitlab.com ]]; then
  default_install=m
fi
green "Install the public key(s) on ${friendly_name}:"
green "  p  over ssh, logging in with a password"
green "  k  over ssh, logging in with a key that already works"
green "  m  print them to paste (a git forge, RouterOS, keys declared in a repo)"
green "  s  skip"
install_mode="$(ask "How" "${default_install}")"

# Runs in the remote user's login shell. Reads pairs of lines: the key's base64
# blob (to find it whatever options or comment it was installed with) and the
# authorized_keys line to add.
# shellcheck disable=SC2016 # expanded remotely, on purpose
remote_install='umask 077 && mkdir -p ~/.ssh && touch ~/.ssh/authorized_keys &&
while read -r blob && IFS= read -r line; do
  if grep -qF "$blob" ~/.ssh/authorized_keys; then
    printf "already installed: %s\n" "$line"
  else
    printf "%s\n" "$line" >> ~/.ssh/authorized_keys && printf "installed: %s\n" "$line"
  fi
done'

payload=""
for i in "${!new_pubs[@]}"; do
  pubtext="$(<"${new_pubs[$i]}")"
  blob="$(awk '{ print $2 }' <<<"${pubtext}")"
  line="${new_opts[$i]:+${new_opts[$i]} }${pubtext}"
  payload+="${blob}"$'\n'"${line}"$'\n'
done

case "${install_mode}" in
p | k)
  install_opts=(-T -o ControlMaster=no -o ControlPath=none)
  if [[ "${install_mode}" == p ]]; then
    install_opts+=(-o "PreferredAuthentications=password,keyboard-interactive" -o PubkeyAuthentication=no)
  fi
  printf '%s' "${payload}" | cfg_ssh "${install_opts[@]}" "${friendly_name}" "${remote_install}" ||
    die "Installing over ssh failed. Nothing else was changed on ${friendly_name}."
  ;;
m)
  green "Paste each of these where ${friendly_name} keeps its keys:"
  for i in "${!new_pubs[@]}"; do
    printf '%s\n' "$(<"${new_pubs[$i]}")"
  done
  if [[ " ${new_kinds[*]} " == *" yubikey "* ]]; then
    yellow "On a host you control, put 'verify-required ' in front of each sk- line, so the server demands the PIN. Git forges take the line as it is."
  fi
  ;;
*)
  green "Skipped installing."
  ;;
esac

# --- Verifying --------------------------------------------------------------

[[ "${install_mode}" == s ]] && exit 0
verify="$(ask "Verify a fresh login that can use ONLY the new key(s)? (Y/n)" Y)"
[[ "${verify}" =~ ^[Yy] ]] || exit 0

# Resolve the destination once through the config, then connect with -F
# /dev/null and those values spelled out: IdentityFile lines accumulate, so a
# login through the config could succeed with an older key and prove nothing.
# A TPM key goes through the agent the config resolves, or SSH_AUTH_SOCK where
# it names none, as a plain `ssh` would: a block that cannot reach
# ssh-tpm-agent fails here rather than passing on a socket this script found.
resolved="$(cfg_ssh -G "${friendly_name}")"
get() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' <<<"${resolved}"; }
verify_opts=(
  -F /dev/null -T
  -o "HostName=$(get hostname)" -o "Port=$(get port)" -o "User=$(get user)"
  -o "UserKnownHostsFile=$(get userknownhostsfile)"
  -o "GlobalKnownHostsFile=$(get globalknownhostsfile)"
  -o "StrictHostKeyChecking=$(get stricthostkeychecking)"
  -o ControlMaster=no -o ControlPath=none
  -o IdentitiesOnly=yes -o PreferredAuthentications=publickey
  -o LogLevel=VERBOSE
)
proxy_jump="$(get proxyjump)"
if [[ -n "${proxy_jump}" && "${proxy_jump}" != none ]]; then verify_opts+=(-o "ProxyJump=${proxy_jump}"); fi
host_key_alias="$(get hostkeyalias)"
if [[ -n "${host_key_alias}" && "${host_key_alias}" != none ]]; then verify_opts+=(-o "HostKeyAlias=${host_key_alias}"); fi

failed=0
for i in "${!new_idfiles[@]}"; do
  f="${new_idfiles[$i]}"
  agent=none
  if [[ "${new_kinds[$i]}" == tpm ]]; then
    agent="$(get identityagent)"
    agent="${agent:-SSH_AUTH_SOCK}"
  fi
  green "Logging in to ${friendly_name} with ${f} only$([[ ${new_kinds[$i]} == yubikey ]] && echo ": plug in YubiKey ${f##*_}, enter its PIN, then touch it")."
  out="$(mktemp)"
  set +e
  # Empty SSH_ASKPASS: with stderr going into tee rather than to the terminal,
  # ssh would show its "Confirm user presence" note through the desktop's
  # askpass. Seahorse's draws that as a passphrase box, and its keyboard grab
  # makes GNOME ask to allow or deny it, all alongside the real PIN prompt,
  # which ssh asks on the terminal. The line above says to touch instead.
  SSH_ASKPASS='' ssh -n "${verify_opts[@]}" -o "IdentityAgent=${agent:-none}" -o "IdentityFile=${f}" "${friendly_name}" true 2>&1 | tee "${out}"
  rc="${PIPESTATUS[0]}"
  set -e
  # Git forges authenticate the key, then refuse the command with a non-zero
  # exit, each in its own words: GitHub greets, Forgejo (Codeberg's too) says
  # "Too few arguments". LogLevel=VERBOSE has ssh itself say when the key got
  # in, whatever the server does next.
  if [[ "${rc}" == 0 ]] || grep -q '^Authenticated to .* using "publickey"' "${out}"; then
    green "OK: ${f} logs in to ${friendly_name}."
  else
    printf "%b%s%b\n" "$RED" "FAILED: ${f} did not log in to ${friendly_name} (ssh exit ${rc})." "$RESET"
    failed=1
  fi
  rm -f "${out}"
done
exit "${failed}"
