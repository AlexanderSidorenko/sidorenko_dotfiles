# shellcheck shell=bash
# ssh-keys.sh — what bin/ssh-host-setup.sh and bin/ssh-restore-yk must agree on.
#
# Sourced, never executed. One script makes SSH keys, the other puts a
# YubiKey's handles back after a wipe, and both then name the handle in
# ~/.ssh/config. If they disagree on a file name, or on where a line goes in a
# Host block, a restored handle lands where the config does not look. So the
# names, the config edits and the reading of a token's PIN state live here.
#
# NAMES
#   safe_name TEXT       lowercase, spaces to _, then only [a-z0-9_-]. This is
#                        the <name> in application ssh:<name>-<label> and in
#                        every key file name.
#   yk_handle NAME LABEL id_ed25519_yk_<name>_<label>
#
# ~/.ssh/config. Each function reads CONFIG, which need not exist, and prints;
# none of them writes. The caller shows the diff and writes the result back
# with `cat new >CONFIG`, which leaves a config that is a link (it_infra's
# desktop/ssh_config) a link.
#   ssh_config_block CONFIG HOST       the `Host HOST` block, if there is one
#   ssh_config_hosts_for CONFIG NAME   each single-name Host whose safe_name is
#                                      NAME: `Host git.example` for gitexample
#   ssh_config_names CONFIG FILE       true when an IdentityFile line names FILE
#   ssh_config_add_ids CONFIG HOST FILE...
#                                      the config with every FILE the HOST block
#                                      lacks added to it, and IdentitiesOnly yes
#   ssh_config_new_block CONFIG HOST ADDRESS USER PORT FILE...
#                                      the config with a new block above the
#                                      dotfiles Include, so it wins over Host *.
#                                      PORT empty or 22 writes no Port line
#   ssh_config_add_yk CONFIG HOST SERIAL FILE
#                                      the config with FILE, the handle of a key
#                                      on YubiKey SERIAL, in a Match block of its
#                                      own after the HOST block (below). Fails,
#                                      printing CONFIG unchanged, when there is
#                                      no HOST block
#   ssh_config_add_agent CONFIG HOST AGENT
#                                      the config with `IdentityAgent AGENT` in
#                                      the HOST block, after its last key that is
#                                      not on a token. Unchanged when the block
#                                      already names an agent; fails, printing
#                                      CONFIG unchanged, when there is no block
# A block ends at the next Host or Match line, or at the dotfiles Include.
# Handles of keys on a token (id_*_sk_*, id_*_yk_*) go after the block's other
# keys, so ssh tries those before asking for a touch.
#
# A HANDLE WHOSE TOKEN IS KNOWN gets a block of its own, offered only while
# that token is plugged in, one block per token, straight after the Host block
# and after any such blocks already there:
#   Match originalhost HOST exec "<this repo>/bin/yk-plugged SERIAL"
#     IdentityFile FILE
# An sk key signs on its own token alone, and ssh finds that out only after
# the PIN and the touch, so offering both tokens' handles costs a wasted PIN
# whenever the other one is plugged in (bin/yk-plugged has the details, and
# why it is quick). `originalhost` comes first so that ssh runs the exec for
# this host's connections alone. ssh_config_add_ids is for a handle whose
# token is not known (no ykman): it goes in the Host block, offered always.
#
# YUBIKEY. `ykman fido info` is the only place the PIN state shows, and its
# wording changed between versions:
#   ykman 4   PIN is set, with 8 attempt(s) remaining.  PIN is not set.
#             PIN is set, but has been blocked.
#   ykman 5   PIN:  8 attempt(s) remaining   PIN:  Not set   PIN:  Blocked
#   both      PIN is temporarily blocked. ...   (three wrong in a row)
#   yk_pin_state INFO   set, notset, blocked, temporary, or unknown when the
#                       output matches neither: say so, do not guess
#   yk_pin_tries INFO   the tries left, or nothing

safe_name() { printf '%s' "$1" | tr '[:upper:] ' '[:lower:]_' | tr -cd '[:alnum:]_-'; }

yk_handle() { printf 'id_ed25519_yk_%s_%s' "$1" "$2"; }

ssh_config_block() {
  [[ -f $1 ]] || return 0
  awk -v h="$2" '
    inb && (tolower($1) == "host" || tolower($1) == "match" || /^# >>> sidorenko_dotfiles/) { exit }
    !inb && tolower($1) == "host" && NF == 2 && $2 == h { inb = 1 }
    inb { print }
  ' "$1"
}

ssh_config_hosts_for() {
  [[ -f $1 ]] || return 0
  awk -v n="$2" '
    function safe(s) { s = tolower(s); gsub(/ /, "_", s); gsub(/[^a-z0-9_-]/, "", s); return s }
    tolower($1) == "host" && NF == 2 && safe($2) == n && !seen[$2]++ { print $2 }
  ' "$1"
}

ssh_config_names() {
  [[ -f $1 ]] || return 1
  awk -v f="$2" '
    BEGIN { home = ENVIRON["HOME"] }
    function norm(p) { return substr(p, 1, 2) == "~/" ? home substr(p, 2) : p }
    tolower($1) == "identityfile" && norm($2) == norm(f) { found = 1; exit }
    END { exit !found }
  ' "$1"
}

# Two passes over the config: the first finds the block and what is in it, the
# second prints it back with the new lines. A key not on a token goes in front
# of the block's first token handle.
ssh_config_add_ids() {
  local config=$1 host=$2
  shift 2
  awk -v h="${host}" -v ids="$(printf '%s\n' "$@")" '
    BEGIN { n = split(ids, idl, "\n"); home = ENVIRON["HOME"] }
    function norm(p) { return substr(p, 1, 2) == "~/" ? home substr(p, 2) : p }
    function is_sk(p) { return p ~ /id_(ed25519|ecdsa)_(sk|yk)_/ }
    NR == FNR {
      if (inb && (tolower($1) == "host" || tolower($1) == "match" || /^# >>> sidorenko_dotfiles/)) { inb = 0; done = 1 }
      if (!inb && !done && tolower($1) == "host" && NF == 2 && $2 == h) { inb = 1; last = FNR; next }
      if (inb) {
        if ($0 ~ /[^[:space:]]/) last = FNR
        if (indent == "" && match($0, /^[[:space:]]+[^[:space:]#]/)) {
          match($0, /^[[:space:]]+/); indent = substr($0, 1, RLENGTH)
        }
        k = tolower($1)
        if (k == "identitiesonly") hasonly = 1
        if (k == "identityfile") {
          have[norm($2)] = 1
          if (!firstid) firstid = FNR
          if (is_sk($2) && !firstsk) firstsk = FNR
        }
      }
      next
    }
    FNR == 1 {
      if (indent == "") indent = "  "
      for (i = 1; i <= n; i++) {
        p = idl[i]
        if (p == "" || (norm(p) in have)) continue
        if (!is_sk(p) && firstsk) before[firstsk] = before[firstsk] indent "IdentityFile " p "\n"
        else after[last] = after[last] indent "IdentityFile " p "\n"
      }
      if (!hasonly) {
        if (firstid) before[firstid] = indent "IdentitiesOnly yes\n" before[firstid]
        else after[last] = indent "IdentitiesOnly yes\n" after[last]
      }
    }
    {
      if (FNR in before) printf "%s", before[FNR]
      print
      if (FNR in after) printf "%s", after[FNR]
    }
  ' "${config}" "${config}"
}

ssh_config_new_block() {
  local config=$1 host=$2 address=$3 user=$4 port=$5 block f
  shift 5
  block="Host ${host}
  HostName ${address}
  User ${user}"
  if [[ -n ${port} && ${port} != 22 ]]; then
    block+="
  Port ${port}"
  fi
  block+="
  IdentitiesOnly yes"
  for f in "$@"; do
    block+="
  IdentityFile ${f}"
  done
  if [[ -f ${config} ]]; then
    awk -v blk="${block}" '
      !done && /^# >>> sidorenko_dotfiles >>>/ { printf "%s\n\n", blk; done = 1 }
      { print }
      END { if (!done) printf "\n%s\n", blk }
    ' "${config}"
  else
    printf '%s\n' "${block}"
  fi
}

# The yk-plugged beside this library, by absolute path: ssh runs a Match exec
# from whatever directory it was started in.
yk_plugged_cmd() { printf '%s/yk-plugged' "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; }

# Two passes, as in ssh_config_add_ids. The first finds the HOST block and the
# run of `Match originalhost HOST` blocks straight after it, and the run's last
# line that is neither blank nor a comment: a comment there belongs to the
# block below. The second prints the config with the new block after that line.
ssh_config_add_yk() {
  local config=$1 host=$2 serial=$3 file=$4
  awk -v h="${host}" -v f="${file}" \
    -v m="Match originalhost ${host} exec \"$(yk_plugged_cmd) ${serial}\"" '
    function opens(line, k) { k = tolower(line); return k ~ /^[[:space:]]*(host|match)[[:space:]]/ || line ~ /^# >>> sidorenko_dotfiles/ }
    NR == FNR {
      if (state == 1 || state == 2) {
        if (opens($0)) state = (tolower($1) == "match" && tolower($2) == "originalhost" && $3 == h) ? 2 : 3
        if (state != 3 && $0 ~ /[^[:space:]]/ && $0 !~ /^[[:space:]]*#/) {
          last = FNR
          if (indent == "" && match($0, /^[[:space:]]+/)) indent = substr($0, 1, RLENGTH)
        }
      } else if (state == 0 && tolower($1) == "host" && NF == 2 && $2 == h) {
        state = 1; last = FNR
      }
      next
    }
    FNR == 1 && indent == "" { indent = "  " }
    { print }
    FNR == last { print m; print indent "IdentityFile " f }
    END { exit !last }
  ' "${config}" "${config}"
}

# Two passes, as in ssh_config_add_ids. The first finds the HOST block, whether
# it names an agent already, its last IdentityFile that is not a token handle,
# and its last line that is neither blank nor a comment (a comment there
# belongs to the block below). The second prints the config with the agent
# after the first of those two lines that it found.
ssh_config_add_agent() {
  local config=$1 host=$2 agent=$3
  awk -v h="${host}" -v a="${agent}" '
    function is_sk(p) { return p ~ /id_(ed25519|ecdsa)_(sk|yk)_/ }
    NR == FNR {
      if (inb && (tolower($1) == "host" || tolower($1) == "match" || /^# >>> sidorenko_dotfiles/)) { inb = 0; done = 1 }
      if (!inb && !done && tolower($1) == "host" && NF == 2 && $2 == h) { inb = 1; found = 1; last = FNR; next }
      if (inb) {
        k = tolower($1)
        if (k == "identityagent") has = 1
        if (k == "identityfile" && !is_sk($2)) lastid = FNR
        if ($0 ~ /[^[:space:]]/ && $0 !~ /^[[:space:]]*#/) {
          last = FNR
          if (indent == "" && match($0, /^[[:space:]]+/)) indent = substr($0, 1, RLENGTH)
        }
      }
      next
    }
    FNR == 1 {
      if (indent == "") indent = "  "
      at = has ? 0 : (lastid ? lastid : last)
    }
    { print }
    FNR == at { print indent "IdentityAgent " a }
    END { exit !found }
  ' "${config}" "${config}"
}

yk_pin_state() {
  if grep -qi 'PIN is temporarily blocked' <<<"$1"; then
    echo temporary
  elif grep -qiE '^PIN:[[:space:]]*Not set|^PIN is not set' <<<"$1"; then
    echo notset
  elif grep -qiE '^PIN:[[:space:]]*Blocked|^PIN is set, but has been blocked' <<<"$1"; then
    echo blocked
  elif grep -qiE '^PIN:[[:space:]]*[0-9]+ attempt|^PIN is set, with [0-9]+ attempt' <<<"$1"; then
    echo set
  else
    echo unknown
  fi
}

yk_pin_tries() {
  grep -iE '^PIN(:| is set, with)' <<<"$1" | grep -oE '[0-9]+ attempt' | head -1 | grep -oE '[0-9]+' || true
}
