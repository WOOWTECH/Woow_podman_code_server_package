#!/usr/bin/env bash
# tests/reset-pi-state.sh: scripts/reset-pi-state.sh (the settings page's "重設 pi 狀態" action)
# against the podman and systemctl doubles in tests/shims. No container, no unit, no real
# volume: every test runs under its own temporary HOME and shim state.
#
#   running   code-server is stopped, only woow-code-server-pi-data is removed and created
#             again through its Quadlet unit, code-server is started and checked; the IDE and
#             extension volumes, the secrets and the lock are left as they were
#   stopped   the volume is recreated and code-server stays stopped
#   busy      a volume another container uses: nothing is reset, code-server runs again
#   refused   without --yes, or before scripts/install.sh, nothing is touched
#
# Two wrappers sit in front of the doubles: the volume unit creates its volume when it starts
# (what Quadlet's -volume.service does), and `podman volume rm` fails while
# $SHIM_STATE/volume-busy exists.
# shellcheck disable=SC2030,SC2031 # each test runs in its own subshell on purpose
set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
SHIMS=$REPO/tests/shims
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/reset-pi-state.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()
VOL=woow-code-server-pi-data

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
calls() { cat "$SHIM_STATE/calls"; }
has() { grep -qxF -- "$1" "$SHIM_STATE/calls" || die_t "no call [$1]"; }
hasnt() { ! grep -qF -- "$1" "$SHIM_STATE/calls" || die_t "unexpected call [$1]"; }
# before <a> <b>: call a happened before call b
before() {
  local a b
  a=$(grep -nxF -- "$1" "$SHIM_STATE/calls" | head -n1 | cut -d: -f1)
  b=$(grep -nxF -- "$2" "$SHIM_STATE/calls" | head -n1 | cut -d: -f1)
  [[ -n $a && -n $b && $a -lt $b ]] || die_t "[$1] is not before [$2]"
}
active() { cat "$SHIM_STATE/units/$1/active" 2>/dev/null || echo inactive; }
reset() { bash "$REPO/scripts/reset-pi-state.sh" "$@"; }

# installed: the Quadlet sources the systemctl double reads, three volumes with content, and a
# running code-server
installed() {
  local q=$HOME/.config/containers/systemd
  mkdir -p "$q" "$SHIM_STATE/secrets"
  : >"$q/code-server.container"
  : >"$q/woow-code-server-pi.volume"
  for v in "$VOL" woow-code-server-ide woow-code-server-extensions; do
    mkdir -p "$SHIM_STATE/volumes/$v"
    printf 'data of %s\n' "$v" >"$SHIM_STATE/volumes/$v/file"
  done
  printf '{"openai-codex":{}}\n' >"$SHIM_STATE/volumes/$VOL/auth.json"
  printf 'auth: password\n' >"$SHIM_STATE/secrets/code-server-config"
  mkdir -p "$SHIM_STATE/units/code-server.service"
  echo active >"$SHIM_STATE/units/code-server.service/active"
}

kept_untouched() {
  for v in woow-code-server-ide woow-code-server-extensions; do
    [[ $(cat "$SHIM_STATE/volumes/$v/file" 2>/dev/null) == "data of $v" ]] || die_t "$v was touched"
  done
  [[ -f $SHIM_STATE/secrets/code-server-config ]] || die_t "the password secret was touched"
  hasnt 'podman secret'
  hasnt 'podman volume rm woow-code-server-ide'
  hasnt 'podman volume rm woow-code-server-extensions'
  [[ ! -e $HOME/.local/state/woow-quadlet/woow-code-server/lock.d ]] || die_t "the lock was not given back"
}

t_running_ide_is_reset_and_started_again() {
  installed
  reset --yes || die_t "reset failed"
  before 'systemctl --user stop code-server.service' "podman volume rm $VOL"
  before "podman volume rm $VOL" 'systemctl --user restart woow-code-server-pi-volume.service'
  before 'systemctl --user restart woow-code-server-pi-volume.service' 'systemctl --user start code-server.service'
  has 'podman exec -u coder code-server test -f /data/pi-agent/.woow-pi-store'
  [[ -d $SHIM_STATE/volumes/$VOL && ! -e $SHIM_STATE/volumes/$VOL/auth.json ]] || die_t "the pi volume was not recreated empty"
  [[ $(active code-server.service) == active ]] || die_t "code-server is not running again"
  kept_untouched
}

t_stopped_ide_stays_stopped() {
  installed
  echo inactive >"$SHIM_STATE/units/code-server.service/active"
  reset --yes || die_t "reset failed"
  has "podman volume rm $VOL"
  has 'systemctl --user restart woow-code-server-pi-volume.service'
  hasnt 'systemctl --user stop code-server.service'
  hasnt 'systemctl --user start code-server.service'
  [[ ! -e $SHIM_STATE/volumes/$VOL/auth.json ]] || die_t "the pi volume still holds the login"
  [[ $(active code-server.service) == inactive ]] || die_t "a stopped code-server was started"
  kept_untouched
}

t_busy_volume_resets_nothing_and_restarts_the_ide() {
  installed
  : >"$SHIM_STATE/volume-busy"
  if reset --yes; then die_t "reset succeeded although the volume is in use"; fi
  [[ -f $SHIM_STATE/volumes/$VOL/auth.json ]] || die_t "the pi volume lost data"
  hasnt 'systemctl --user restart woow-code-server-pi-volume.service'
  before 'systemctl --user stop code-server.service' 'systemctl --user start code-server.service'
  [[ $(active code-server.service) == active ]] || die_t "code-server was left stopped"
  kept_untouched
}

t_refused_without_yes_or_before_install() {
  installed
  if reset; then die_t "ran without --yes"; fi
  [[ ! -s $SHIM_STATE/calls ]] || die_t "touched something without --yes: $(calls)"
  rm -f "$HOME/.config/containers/systemd/code-server.container"
  if reset --yes; then die_t "ran although code-server is not installed"; fi
  hasnt 'systemctl --user stop'
  hasnt 'podman volume rm'
  [[ -f $SHIM_STATE/volumes/$VOL/auth.json ]] || die_t "the pi volume lost data"
}

run() {
  local t=$1 log rc
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/state" "$T/run" "$T/bin"
    export HOME=$T/home SHIM_STATE=$T/state XDG_RUNTIME_DIR=$T/run TMPDIR=$T SHIMS
    export QL_POLL_INTERVAL=0.05 QL_LOG_PREFIX=reset-pi-state SHIM_DEFAULT_HEALTHY=1
    unset QL_DRY_RUN QL_STATE_ROOT QL_CONFIG_ROOT QL_QUADLET_DIR QL_SYSTEMD_USER_DIR QL_LOCK_HELD
    cat >"$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
# the Quadlet volume unit creates its volume when it (re)starts
if [[ $* == '--user restart woow-code-server-pi-volume.service' ]]; then
  mkdir -p "$SHIM_STATE/volumes/woow-code-server-pi-data"
fi
exec "$SHIMS/systemctl" "$@"
EOF
    cat >"$T/bin/podman" <<'EOF'
#!/usr/bin/env bash
# a volume in use by another container cannot be removed
if [[ ${1:-} == volume && ${2:-} == rm && -e $SHIM_STATE/volume-busy ]]; then
  printf 'podman %s\n' "$*" >>"$SHIM_STATE/calls"
  echo "Error: volume ${3:-} is being used by the following container(s): 0123abcd" >&2
  exit 2
fi
exec "$SHIMS/podman" "$@"
EOF
    chmod +x "$T/bin/systemctl" "$T/bin/podman"
    export PATH="$T/bin:$SHIMS:$PATH"
    : >"$SHIM_STATE/calls"
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1))
    printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1))
    FAILED+=("$t")
    printf 'FAIL  %s\n' "$t"
    tail -n 25 "$log" | sed 's/^/      | /'
  fi
}

for t in $(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p'); do run "$t"; done
printf '\n%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
