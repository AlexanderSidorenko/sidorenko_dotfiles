#!/usr/bin/env bash
# Boot a CLEAN Ubuntu VM, run install.sh in it, and measure the result.
#
# WHY. install.sh is 1000 lines of idempotent-by-assertion shell that nothing
# ever executed end to end. Reading it proves nothing: the only honest test is
# a vanilla image that has never seen these dotfiles, the installer run
# unattended, and then manifests/verify-applied.sh measuring what is actually
# true of that machine afterwards.
#
# The NixOS side is tested by a nixosTest in the it_infra repo, and runs the
# SAME manifests/verify-applied.sh, so the two platforms are judged on
# identical measurements rather than two checklists that drift apart.
#
# HOW IT RUNS. QEMU + KVM, an Ubuntu cloud image, and cloud-init for the
# unattended part. Everything is user-mode: no sudo on the host, no bridge, no
# libvirt. /dev/kvm needs to be readable, which it is on this box.
#
# The repo reaches the guest through a 9p mount rather than being baked into
# the image, so the VM always tests the WORKING TREE as it is right now —
# including uncommitted edits, which is exactly what you want while iterating.
# It is mounted read-only and copied inside the guest, so a test run can never
# write to your checkout.
#
# Usage:
#   ./tests/ubuntu-vm.sh                 # fast: placement + config, no packages
#   ./tests/ubuntu-vm.sh --packages      # also install the ~66 Nix packages (slow)
#   ./tests/ubuntu-vm.sh --apt           # also run the apt steps (ddcutil), and check
#                                        # bin/monitor-input can reach a monitor
#   ./tests/ubuntu-vm.sh --tpm           # give the VM a TPM (swtpm), reboot after the
#                                        # install, and log in with a TPM key through
#                                        # ssh-tpm-agent (tests/ssh-tpm-guest.sh);
#                                        # implies --packages --apt
#   ./tests/ubuntu-vm.sh --keep          # leave the VM disk for inspection
#   ./tests/ubuntu-vm.sh --shell         # drop to a shell in the guest at the end
#   ./tests/ubuntu-vm.sh --release jammy # a different Ubuntu
#
# Exit code is the verifier's: 0 only if every check passed.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/sidorenko-dotfiles-vmtest"
RELEASE="noble"
# 4 GiB is plenty to place dotfiles, but NOT to install the package set:
# `nix-env -iA` with ~64 attributes evaluates a large slice of nixpkgs and was
# measured at ~3.3 GiB RSS, which the guest OOM-killer ended at 4 GiB. Raised
# to 8 GiB by --packages below. Worth knowing beyond this harness: a 2 GiB VPS
# cannot run `install.sh --packages` at all.
MEM=4096
MEM_WITH_PACKAGES=8192
CPUS=4
DISK_SIZE="20G"
WITH_PACKAGES=0
WITH_APT=0
WITH_TPM=0
KEEP=0
DROP_SHELL=0
TIMEOUT=1800
SSH_PORT=0          # 0 = pick a free one

log()  { printf '\033[36m[ubuntu-vm]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[ubuntu-vm]\033[0m WARNING: %s\n' "$*" >&2; }
die()  { printf '\033[31m[ubuntu-vm]\033[0m ERROR: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

MEM_SET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --packages)  WITH_PACKAGES=1 ;;
    --apt)       WITH_APT=1 ;;
    --tpm)       WITH_TPM=1 ;;
    --keep)      KEEP=1 ;;
    --shell)     DROP_SHELL=1; KEEP=1 ;;
    --release)   RELEASE="$2"; shift ;;
    --mem)       MEM="$2"; MEM_SET=1; shift ;;
    --cpus)      CPUS="$2"; shift ;;
    --timeout)   TIMEOUT="$2"; shift ;;
    -h|--help)   usage ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Preconditions, checked up front with actionable messages
# ---------------------------------------------------------------------------
# The TPM check needs the agent from the Nix packages and the tss grant from
# the apt steps.
if (( WITH_TPM )); then
  WITH_PACKAGES=1
  WITH_APT=1
fi

# Default memory depends on the mode; an explicit --mem always wins.
if (( WITH_PACKAGES && ! MEM_SET )); then
  MEM="$MEM_WITH_PACKAGES"
fi

[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not read-write for this user.
  Virtualization must be enabled in firmware and the kvm module loaded.
  Check:  grep -oE 'svm|vmx' /proc/cpuinfo | sort -u ; ls -l /dev/kvm"

need() { command -v "$1" >/dev/null 2>&1 || MISSING+=("$2"); }
MISSING=()
need qemu-system-x86_64 qemu
need qemu-img qemu
need cloud-localds cloud-utils
need ssh openssh
need ssh-keygen openssh
need curl curl
(( WITH_TPM )) && need swtpm swtpm
if (( ${#MISSING[@]} )); then
  # De-duplicated: qemu provides two of the probes, and listing it twice reads
  # like two separate problems.
  mapfile -t MISSING < <(printf '%s\n' "${MISSING[@]}" | sort -u)
  # Everything needed is in nixpkgs, so say the one command that provides it
  # rather than leaving the reader to work it out.
  die "missing tools: ${MISSING[*]}
  Run this script inside:
    nix shell nixpkgs#qemu nixpkgs#cloud-utils nixpkgs#openssh nixpkgs#curl nixpkgs#swtpm --command ${BASH_SOURCE[0]} $*"
fi

mkdir -p "$CACHE_DIR"
WORK="$(mktemp -d "${CACHE_DIR}/run-XXXXXX")"
cleanup() {
  local rc=$?
  if [[ -n ${QEMU_PID:-} ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    log "shutting the VM down"
    # Power off from inside before killing qemu. A bare kill is a power cut,
    # and ext4 has not yet written the data of files from the last ~30s: a
    # --keep disk then boots with those files empty — every nvim plugin, which
    # install.sh writes last, so nvim fails to start on the kept machine.
    if [[ -n ${SSH_OPTS+x} ]]; then
      in_vm 'sudo systemctl poweroff' >/dev/null 2>&1 || true
      local _
      for _ in $(seq 1 60); do
        kill -0 "$QEMU_PID" 2>/dev/null || break
        sleep 1
      done
    fi
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  if [[ -n ${SWTPM_PID:-} ]]; then
    kill "$SWTPM_PID" 2>/dev/null || true
    wait "$SWTPM_PID" 2>/dev/null || true
  fi
  if (( KEEP )); then
    log "kept: $WORK"
  else
    rm -rf "$WORK"
  fi
  exit $rc
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Base image, cached between runs
# ---------------------------------------------------------------------------
BASE="${CACHE_DIR}/${RELEASE}-server-cloudimg-amd64.img"
if [[ ! -f $BASE ]]; then
  URL="https://cloud-images.ubuntu.com/${RELEASE}/current/${RELEASE}-server-cloudimg-amd64.img"
  log "fetching ${RELEASE} cloud image (once; cached in ${CACHE_DIR})"
  curl -fL --progress-bar -o "${BASE}.part" "$URL" || die "could not fetch $URL"
  mv "${BASE}.part" "$BASE"
fi
log "base image: $BASE"

# A qcow2 overlay, so the pristine base is never written to and each run starts
# from an identical machine.
DISK="${WORK}/root.qcow2"
qemu-img create -q -f qcow2 -F qcow2 -b "$BASE" "$DISK" "$DISK_SIZE"

# ---------------------------------------------------------------------------
# cloud-init: a user, our key, and the packages the installer itself needs
# ---------------------------------------------------------------------------
ssh-keygen -q -t ed25519 -N '' -f "${WORK}/id" -C vmtest
PUBKEY="$(cat "${WORK}/id.pub")"

# git/curl/xz are install.sh's own prerequisites on a bare image. zsh is here
# because the installer offers to make it the login shell and the verifier
# checks that zsh loads shrc too. 9p modules mount the repo.
cat >"${WORK}/user-data" <<EOF
#cloud-config
hostname: dotfiles-test
users:
  - name: tester
    groups: [sudo]
    shell: /bin/bash
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    lock_passwd: false
    ssh_authorized_keys:
      - ${PUBKEY}
package_update: true
packages: [git, curl, xz-utils, zsh, ca-certificates]
write_files:
  - path: /etc/modules-load.d/9p.conf
    content: |
      9p
      9pnet
      9pnet_virtio
runcmd:
  - [modprobe, 9p]
  - [modprobe, 9pnet_virtio]
  - [mkdir, -p, /mnt/dotfiles-src]
  - [mount, -t, 9p, -o, "trans=virtio,version=9p2000.L,ro", dotfiles, /mnt/dotfiles-src]
  - [touch, /run/cloud-init-done]
EOF
printf 'instance-id: dotfiles-test\nlocal-hostname: dotfiles-test\n' >"${WORK}/meta-data"
cloud-localds "${WORK}/seed.iso" "${WORK}/user-data" "${WORK}/meta-data"

# ---------------------------------------------------------------------------
# Boot
# ---------------------------------------------------------------------------
if (( SSH_PORT == 0 )); then
  # Ask the kernel for a free port rather than guessing one and racing.
  SSH_PORT="$(
    ss -tlnH 2>/dev/null | awk '{print $4}' | sed 's/.*://' | sort -n |
    awk 'BEGIN{p=2222} {if ($1==p) p++} END{print p}'
  )"
fi
# A software TPM 2.0 on a socket, which qemu presents as a TIS device: the
# guest sees /dev/tpm0 and /dev/tpmrm0, as on a machine with a chip.
TPM_ARGS=()
if (( WITH_TPM )); then
  mkdir -p "${WORK}/tpm"
  swtpm socket --tpm2 --tpmstate "dir=${WORK}/tpm" \
    --ctrl "type=unixio,path=${WORK}/tpm/sock" --log "file=${WORK}/swtpm.log" &
  SWTPM_PID=$!
  for _ in $(seq 1 50); do [[ -S ${WORK}/tpm/sock ]] && break; sleep 0.1; done
  [[ -S ${WORK}/tpm/sock ]] || die "swtpm did not start; see ${WORK}/swtpm.log"
  TPM_ARGS=(-chardev "socket,id=chrtpm,path=${WORK}/tpm/sock"
            -tpmdev "emulator,id=tpm0,chardev=chrtpm" -device "tpm-tis,tpmdev=tpm0")
fi

log "booting ${RELEASE} (mem=${MEM}M cpus=${CPUS}, ssh on localhost:${SSH_PORT}$( ((WITH_TPM)) && echo ', swtpm'))"

qemu-system-x86_64 \
  -name dotfiles-ubuntu-test \
  -machine accel=kvm,type=q35 -cpu host -smp "$CPUS" -m "$MEM" \
  -nographic -serial "file:${WORK}/console.log" -monitor none \
  -drive "if=virtio,format=qcow2,file=${DISK}" \
  -drive "if=virtio,format=raw,file=${WORK}/seed.iso,readonly=on" \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -device virtio-net-pci,netdev=net0 \
  -virtfs "local,path=${REPO_DIR},mount_tag=dotfiles,security_model=none,readonly=on" \
  -device virtio-rng-pci \
  ${TPM_ARGS[@]+"${TPM_ARGS[@]}"} \
  &
QEMU_PID=$!

SSH_OPTS=(-i "${WORK}/id" -p "$SSH_PORT"
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5)
in_vm() { ssh "${SSH_OPTS[@]}" tester@127.0.0.1 "$@"; }

wait_for_ssh() {
  log "waiting for ssh"
  local deadline=$(( SECONDS + 300 ))
  until in_vm true 2>/dev/null; do
    kill -0 "$QEMU_PID" 2>/dev/null || die "qemu exited early; see ${WORK}/console.log"
    (( SECONDS < deadline )) || die "VM did not come up within 300s; see ${WORK}/console.log"
    sleep 3
  done
  log "ssh is up"
}
wait_for_ssh

log "waiting for cloud-init to finish (it installs git/zsh and mounts the repo)"
in_vm 'cloud-init status --wait >/dev/null 2>&1 || true'
in_vm 'test -e /run/cloud-init-done' || warn "cloud-init runcmd marker missing; continuing"
in_vm 'test -d /mnt/dotfiles-src/manifests' ||
  die "the repo did not mount in the guest (9p). See ${WORK}/console.log"

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------
# Copied out of the read-only 9p mount: install.sh pins the repo's git identity
# and the git hooks, so it needs a writable checkout — and a test must never be
# able to write to the host's working tree.
log "copying the repo into the guest"
in_vm 'rm -rf ~/.sidorenko_dotfiles && cp -a /mnt/dotfiles-src ~/.sidorenko_dotfiles && git -C ~/.sidorenko_dotfiles status --short >/dev/null 2>&1 || true'

# --no-apt unless --apt: the apt steps need the network and are slow, and on a
# headless image the only one that runs is ddcutil (the GUI apps need a GUI).
INSTALL_FLAGS="--yes"
(( WITH_APT )) || INSTALL_FLAGS="$INSTALL_FLAGS --no-apt"
(( WITH_PACKAGES )) && INSTALL_FLAGS="$INSTALL_FLAGS --packages" || INSTALL_FLAGS="$INSTALL_FLAGS --no-nix --no-packages"

log "running install.sh ${INSTALL_FLAGS}"
set +e
in_vm "cd ~/.sidorenko_dotfiles && timeout ${TIMEOUT} ./install.sh ${INSTALL_FLAGS} 2>&1" \
  | tee "${WORK}/install.log"
INSTALL_RC=${PIPESTATUS[0]}
set -e
log "install.sh exited ${INSTALL_RC} (log: ${WORK}/install.log)"
if (( INSTALL_RC != 0 )); then
  warn "install.sh FAILED (exit ${INSTALL_RC})."

  # LOOK IN THE GUEST KERNEL FIRST. The cause is often invisible in the
  # installer's own output: an OOM kill or a full disk happens underneath it,
  # so install.sh's log simply stops mid-sentence and explains nothing. That
  # is exactly how a 4 GiB VM failed here — the only evidence anywhere was one
  # line on the serial console:
  #
  #   Out of memory: Killed process 4014 (nix-env) ... anon-rss:3251396kB
  #
  # so this is checked before anything else, and named as a harness problem
  # rather than left looking like a bug in the thing under test.
  if oom="$(grep -iE 'Out of memory: Killed process|oom-kill:' "${WORK}/console.log" 2>/dev/null | tail -3)"; then
    if [[ -n $oom ]]; then
      warn "THE GUEST RAN OUT OF MEMORY — this is a harness sizing problem, not install.sh:"
      sed 's/^/              /' <<<"$oom" >&2
      warn "Re-run with more memory, e.g.: ${BASH_SOURCE[0]} --mem $(( MEM * 2 )) ${*}"
    fi
  fi
  if grep -qiE 'No space left on device' "${WORK}/console.log" "${WORK}/install.log" 2>/dev/null; then
    warn "THE GUEST RAN OUT OF DISK — raise DISK_SIZE (currently ${DISK_SIZE})."
  fi

  # Then the installer's own tail. Nix's "copying path" chatter runs to
  # thousands of lines and buries any real error, so strip it.
  warn "last lines of install.log, nix fetch noise removed:"
  grep -vE "copying path|^\s+/nix/store|^\s*$" "${WORK}/install.log" |
    tail -15 | sed 's/^/              /' >&2
  warn "the verifier below shows what is missing as a result."
fi

# ---------------------------------------------------------------------------
# Measure
# ---------------------------------------------------------------------------
# --no-gui: a cloud image is headless, so gui-tagged rows are out of scope and
# the verifier reports them as SKIP rather than pretending to check them.
VERIFY_FLAGS="--no-gui --no-nixos --platform linux"
(( WITH_PACKAGES )) || VERIFY_FLAGS="$VERIFY_FLAGS --skip packages"

log "running verify-applied.sh ${VERIFY_FLAGS}"
set +e
in_vm "cd ~/.sidorenko_dotfiles && ./manifests/verify-applied.sh ${VERIFY_FLAGS} 2>&1" \
  | tee "${WORK}/verify.log"
VERIFY_RC=${PIPESTATUS[0]}
in_vm "cd ~/.sidorenko_dotfiles && ./manifests/verify-applied.sh ${VERIFY_FLAGS} --tsv 2>/dev/null" \
  > "${WORK}/verify.tsv"
set -e

# SILENCE IS NOT SUCCESS. A zero exit from the verifier only means "no FAIL
# rows", which is equally true of a run that checked nothing — a bad flag, an
# early death, a manifest that parsed to zero rows. So demand evidence that
# measurements actually happened, and treat their absence as a failure of THIS
# harness rather than a pass.
TSV_ROWS=$(grep -cvE '^#|^$' "${WORK}/verify.tsv" || true)
TSV_PASS=$(grep -c '^PASS' "${WORK}/verify.tsv" || true)
log "verify.tsv: ${TSV_ROWS} rows, ${TSV_PASS} PASS"
if (( TSV_ROWS == 0 )); then
  warn "verify-applied.sh --tsv produced no rows; the run above proved nothing."
  VERIFY_RC=1
elif (( TSV_PASS < 15 )); then
  warn "only ${TSV_PASS} checks passed; expected 15+ even on a headless image."
  warn "Something is not being measured — treating this as a failure."
  VERIFY_RC=1
fi

# What install.sh's ddcutil step left behind, measured by the script that
# depends on it. Exit 2 means every piece is in place and no monitor answers,
# which is all a VM can have; 1 means a piece is missing.
if (( WITH_APT )); then
  log "running bin/monitor-input check"
  set +e
  in_vm 'cd ~/.sidorenko_dotfiles && ./bin/monitor-input check 2>&1' | tee "${WORK}/monitor-input.log"
  MI_RC=${PIPESTATUS[0]}
  set -e
  if (( MI_RC != 2 )); then
    warn "monitor-input check exited ${MI_RC}, want 2 (set up, no monitor)."
    VERIFY_RC=1
  fi
fi

# A TPM key end to end. Rebooted first: install.sh adds the user to tss, and a
# group reaches a login, and the user manager that starts ssh-tpm-agent, only
# at the next one. A reboot is the honest version of "log out and back in", and
# also shows the socket comes up by itself at login.
if (( WITH_TPM )); then
  boot_id="$(in_vm 'cat /proc/sys/kernel/random/boot_id')"
  log "rebooting, so the tss group applies as at a real next login"
  in_vm 'sudo systemctl reboot' >/dev/null 2>&1 || true
  # One read per pass, and only a well-formed id counts: a guest going down
  # still accepts logins, and a failed read is not a new boot.
  deadline=$(( SECONDS + 300 ))
  while :; do
    now_id="$(in_vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
    [[ $now_id =~ ^[0-9a-f-]{36}$ && $now_id != "$boot_id" ]] && break
    kill -0 "$QEMU_PID" 2>/dev/null || die "qemu exited during the reboot; see ${WORK}/console.log"
    (( SECONDS < deadline )) || die "the VM did not come back within 300s; see ${WORK}/console.log"
    sleep 3
  done
  wait_for_ssh
  # sshd answers before the boot is done; measure the machine once it is.
  in_vm 'systemctl is-system-running --wait >/dev/null 2>&1; true'
  log "running tests/ssh-tpm-guest.sh"
  set +e
  in_vm 'cd ~/.sidorenko_dotfiles && ./tests/ssh-tpm-guest.sh 2>&1' | tee "${WORK}/ssh-tpm.log"
  TPM_RC=${PIPESTATUS[0]}
  set -e
  if (( TPM_RC != 0 )); then
    warn "ssh-tpm-guest.sh exited ${TPM_RC}: a TPM key does not work in this VM."
    VERIFY_RC=1
  fi
fi

RESULTS_DIR="${CACHE_DIR}/last-ubuntu-${RELEASE}"
mkdir -p "$RESULTS_DIR"
cp -f "${WORK}/verify.tsv" "${WORK}/verify.log" "${WORK}/install.log" "$RESULTS_DIR/" 2>/dev/null || true
cp -f "${WORK}/monitor-input.log" "$RESULTS_DIR/" 2>/dev/null || true
cp -f "${WORK}/ssh-tpm.log" "$RESULTS_DIR/" 2>/dev/null || true
cp -f "${WORK}/console.log" "$RESULTS_DIR/" 2>/dev/null || true

if (( DROP_SHELL )); then
  log "dropping you into the guest; exit the shell to finish"
  ssh "${SSH_OPTS[@]}" -t tester@127.0.0.1 || true
fi

printf '\n'
log "results: ${RESULTS_DIR}"
log "  verify.tsv   machine-readable rows (diff this against the NixOS run)"
log "  verify.log   human-readable"
log "  install.log  what install.sh did"
log "  console.log  the guest's serial console"

if (( VERIFY_RC == 0 )); then
  printf '\033[32m[ubuntu-vm] PASS\033[0m — every check the manifests imply holds in a clean %s VM\n' "$RELEASE"
else
  printf '\033[31m[ubuntu-vm] FAIL\033[0m — see %s/verify.log\n' "$RESULTS_DIR"
fi
exit "$VERIFY_RC"
