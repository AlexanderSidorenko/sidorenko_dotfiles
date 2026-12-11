#!/usr/bin/env bash
# bin/monitor-input against a fake ddcutil: which input each command asks
# the monitor for, and what it does when the monitor misbehaves. No monitor,
# no i2c, no root, so it runs anywhere, including the flake check sandbox
# (`nix build .#checks.x86_64-linux.monitor-input`).
#
#   ./tests/monitor-input.sh [path/to/monitor-input]
#
# The fake records every call it gets, one line each, and answers getvcp 60
# with FAKE_INPUT (two hex digits), or fails when FAKE_READ_FAIL=1.
set -euo pipefail

SCRIPT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/monitor-input}"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/run"

cat >"$T/bin/ddcutil" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CALLS"
case " $* " in
  *" --version "*) echo "ddcutil 2.2.7" ;;
  *" getvcp 60 "*)
    if [[ ${FAKE_READ_FAIL:-0} == 1 ]]; then echo "Display not found"; exit 1; fi
    echo "VCP 60 SNC x${FAKE_INPUT}" ;;
  *" setvcp 60 "*) exit "${FAKE_SET_RC:-0}" ;;
esac
EOF
# The journal is not the test's to write to.
printf '#!/bin/sh\nexit 0\n' >"$T/bin/logger"
chmod +x "$T/bin/ddcutil" "$T/bin/logger"
sed -i "1s|.*|#!$(command -v bash)|" "$T/bin/ddcutil"
sed -i "1s|.*|#!$(command -v sh)|" "$T/bin/logger"

export PATH="$T/bin:$PATH" CALLS="$T/calls" XDG_RUNTIME_DIR="$T/run"
FAILED=0

# run EXPECTED_RC ARGS... : run the script, record its rc and output.
run() {
  local want="$1"; shift
  : >"$CALLS"
  set +e
  OUT="$(bash "$SCRIPT" "$@" 2>&1)"; RC=$?
  set -e
  if [[ $RC != "$want" ]]; then
    bad "monitor-input $* exited ${RC}, want ${want}: ${OUT}"
  fi
}
bad()  { printf 'FAIL  %s\n' "$*"; FAILED=1; }
pass() { printf 'ok    %s\n' "$*"; }

# expect_set CODE : the one write was setvcp 60 CODE, to the monitor by model.
expect_set() {
  if grep -qx -- "--model PG32UCDM --noverify setvcp 60 $1" "$CALLS" &&
     [[ $(grep -c 'setvcp' "$CALLS") == 1 ]]; then
    pass "$2"
  else
    bad "$2 — calls were: $(tr '\n' ';' <"$CALLS")"
  fi
}
expect_no_set() {
  if grep -q 'setvcp' "$CALLS"; then bad "$1 — it wrote: $(tr '\n' ';' <"$CALLS")"; else pass "$1"; fi
}

FAKE_INPUT=11 run 0 toggle;  expect_set 0x1a "toggle from HDMI-1 goes to USB-C"
FAKE_INPUT=1a run 0 toggle;  expect_set 0x11 "toggle from USB-C goes to HDMI-1"
FAKE_INPUT=0f run 0 toggle;  expect_set 0x11 "toggle from DisplayPort goes to HDMI-1"
FAKE_INPUT=11 run 0;         expect_set 0x1a "no argument means toggle"
FAKE_INPUT=1A run 0 toggle;  expect_set 0x11 "an upper-case reply is read the same"

run 0 hdmi-2; expect_set 0x12 "hdmi-2 asks for 0x12"
if grep -q getvcp "$CALLS"; then bad "a named input still read the monitor first"; else pass "a named input does not read first"; fi
run 0 dp;     expect_set 0x0f "dp asks for 0x0f"
run 0 usb-c;  expect_set 0x1a "usb-c asks for 0x1a"

FAKE_INPUT=1a run 0 get
if [[ $OUT == usb-c ]]; then pass "get names the input"; else bad "get printed: ${OUT}"; fi

FAKE_READ_FAIL=1 run 1 get
if [[ $OUT == *"cannot read"* ]]; then pass "get on an unreadable monitor fails"; else bad "get printed: ${OUT}"; fi
FAKE_READ_FAIL=1 run 1 toggle; expect_no_set "an unreadable input switches nothing"
FAKE_INPUT=zz run 1 toggle;    expect_no_set "a garbled reply switches nothing"
FAKE_INPUT=11 FAKE_SET_RC=1 run 1 toggle
if [[ $OUT == *"cannot switch to usb-c"* ]]; then pass "a failed write says so"; else bad "failed write printed: ${OUT}"; fi

run 2 hdmi-3
if [[ -s $CALLS ]]; then bad "an unknown input reached ddcutil"; else pass "an unknown input is refused before ddcutil"; fi

# A second press while the first holds the lock is dropped, not queued.
exec 8>"$XDG_RUNTIME_DIR/monitor-input.lock"
flock 8
FAKE_INPUT=11 run 0 toggle
if [[ -s $CALLS ]]; then bad "a press during a switch reached ddcutil"; else pass "a press during a switch is dropped"; fi
exec 8>&-

if (( FAILED )); then echo "monitor-input: FAILED"; exit 1; fi
echo "monitor-input: all passed"
