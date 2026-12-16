#!/usr/bin/env bash
# ssh-tpm-guest.sh — runs INSIDE the Ubuntu VM, from tests/ubuntu-vm.sh --tpm,
# after install.sh --yes and a reboot, on a VM given a TPM by swtpm.
#
# A TPM SSH key needs a chain of things on Ubuntu, and any missing link shows up
# only as "Permission denied (publickey)" at the end. So each link is its own
# line here: the device, the tss group, the binaries, the agent's socket. Then
# the key is used the way a user uses one: bin/ssh-host-setup.sh writes the
# Host block, and a plain `ssh` through ~/.ssh/config logs in to this VM with
# it. This session has no SSH_AUTH_SOCK, so only the block's IdentityAgent line
# can lead ssh to the agent, and a control at the end shows the same login
# failing without that line.
#
# Exit 0 only when every line passed.
set -uo pipefail

unset SSH_AUTH_SOCK
# Where an interactive shell would have it; a command run over ssh reads no rc.
export PATH="$HOME/.nix-profile/bin:$PATH"
dot="$HOME/.sidorenko_dotfiles"
# shellcheck source-path=SCRIPTDIR source=../bin/lib/ssh-keys.sh
source "$dot/bin/lib/ssh-keys.sh"

me="$(id -un)"
sock="/run/user/$(id -u)/ssh-tpm-agent.sock"
key="$HOME/.ssh/id_ecdsa_tpm_$(safe_name "$(hostname)")_self"
fresh=(-o BatchMode=yes -o ControlMaster=no -o ControlPath=none)

pass() { printf 'PASS  %s\n' "$1"; }
# What the agent's units did, for a failure to be read from this log alone.
diagnose() {
  echo "----- systemctl --user status ssh-tpm-agent.socket ssh-tpm-agent.service"
  systemctl --user --no-pager status ssh-tpm-agent.socket ssh-tpm-agent.service 2>&1 | sed 's/^/      | /'
  echo "----- journalctl --user -u ssh-tpm-agent*"
  journalctl --user --no-pager -n 30 -u 'ssh-tpm-agent*' 2>&1 | sed 's/^/      | /'
  echo "----- this login: XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR-unset}; loginctl"
  loginctl --no-pager list-sessions 2>&1 | sed 's/^/      | /'
  echo "----- this boot's journal: logind, sshd, pam_systemd, user@$(id -u)"
  sudo -n journalctl -b --no-pager -u systemd-logind -u ssh -u "user@$(id -u)" 2>&1 |
    tail -40 | sed 's/^/      | /'
  sudo -n journalctl -b --no-pager 2>&1 | grep -i pam_systemd | tail -10 | sed 's/^/      | /'
}
# A link that fails leaves nothing after it to measure. The command's own
# output is discarded; each check says what it looked at.
need() {
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then
    pass "$what"
  else
    printf 'FAIL  %s\n' "$what"
    diagnose
    exit 1
  fi
}
on_path() { command -v "$@"; }

need "/dev/tpmrm0 exists" test -e /dev/tpmrm0
need "/dev/tpmrm0 belongs to group tss ($(stat -c '%U:%G %a' /dev/tpmrm0))" \
  test "$(stat -c %G /dev/tpmrm0)" = tss
need "this login of ${me} is in tss: $(id -nG)" grep -qw tss <<<"$(id -nG)"
need "/dev/tpmrm0 is read-write for ${me}" test -r /dev/tpmrm0 -a -w /dev/tpmrm0
need "ssh-tpm-agent and ssh-tpm-keygen on PATH" on_path ssh-tpm-agent ssh-tpm-keygen
need "this login has a user session (XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR-unset})" \
  test -n "${XDG_RUNTIME_DIR:-}"
# The user manager may still be starting this soon after the boot.
systemctl --user is-system-running --wait >/dev/null 2>&1
# Active by itself after the reboot: sockets.target pulled it in when the user
# manager started.
# is-enabled says "linked", not "enabled", for a unit file that is a link out of
# the unit path, so it is shown rather than tested.
echo "      ssh-tpm-agent.socket is-enabled: $(systemctl --user is-enabled ssh-tpm-agent.socket 2>&1)"
need "ssh-tpm-agent.socket is active after the reboot" systemctl --user -q is-active ssh-tpm-agent.socket
need "it listens on ${sock}" test -S "$sock"

rm -f "$key.tpm" "$key.pub"
need "ssh-tpm-keygen makes a key in the TPM" \
  ssh-tpm-keygen -t ecdsa -N '' -C "vmtest tpm -> ${me}@self" -f "$key"
cat "$key.pub" >>"$HOME/.ssh/authorized_keys"
ssh-keyscan -H localhost >>"$HOME/.ssh/known_hosts" 2>/dev/null

# The answers: destination self at localhost as this user, a tpm key, reuse
# the one above, write the config, print the key (it is installed already),
# verify.
printf 'self\nlocalhost\n\ntpm\nr\nY\nm\nY\n' | "$dot/bin/ssh-host-setup.sh" >/tmp/ssh-host-setup.log 2>&1
rc=$?
sed 's/\x1b\[[0-9;]*m//g; s/^/      | /' /tmp/ssh-host-setup.log
need "ssh-host-setup.sh made the block and its own login check passed" test "$rc" = 0
need "the agent holds the key" grep -qF "$(ssh-keygen -lf "$key.pub" | awk '{print $2}')" \
  <<<"$(SSH_AUTH_SOCK=$sock ssh-add -l 2>&1)"
need "ssh resolves self's IdentityAgent to ${sock}" \
  test "$(ssh -G self 2>/dev/null | awk '$1 == "identityagent" { print $2 }')" = "$sock"
need "plain ssh self logs in with the TPM key, with no SSH_AUTH_SOCK" ssh "${fresh[@]}" self true
need "control: the same login without the IdentityAgent line is refused" \
  bash -c '! ssh "$@" -o IdentityAgent=SSH_AUTH_SOCK self true 2>/dev/null' _ "${fresh[@]}"
echo "ssh-tpm-guest: every check passed"
