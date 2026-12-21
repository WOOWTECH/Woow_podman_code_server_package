#!/usr/bin/env bash
# tests/install-pending.sh: scripts/install.sh leaves nothing behind in pending-restart, the
# list the Cockpit settings page shows as "services still waiting for a restart".
#
# The real scripts/install.sh runs against the podman and systemctl doubles in tests/shims, a
# stand-in Quadlet generator and a stub tests/smoke.sh. No container, unit or port is touched:
# every test has its own copy of the scripts, its own HOME and its own state.
#
#   fresh      after a first install the list is gone; the health oneshot was not started
#   rerun      an unchanged second run restarts, stops and starts nothing
#   leftover   the entry an earlier version left behind goes away without touching a service
#   new file   a changed health.service only needs the daemon-reload
#   real one   a unit that does need a restart stays listed (--no-start), then is restarted
#   dry run    --dry-run changes nothing, not even a leftover
# shellcheck disable=SC2030,SC2031 # each test runs in its own subshell on purpose
set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/install-pending.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()
HEALTH=code-server-health.service

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
# installs <args...>: one run of install.sh, with only this run's calls in $SHIM_STATE/calls
installs() {
  : >"$SHIM_STATE/calls"
  bash "$T/repo/scripts/install.sh" --yes "$@" || die_t "install.sh $* failed"
}
no_list() { [[ ! -e $PENDING ]] || die_t "pending-restart still lists: $(tr '\n' ' ' <"$PENDING")"; }
# no call may start, stop or restart a unit
services_untouched() {
  local c
  c=$(grep -E '^systemctl --user (start|stop|restart|try-restart|reload) ' "$SHIM_STATE/calls") || return 0
  die_t "a service was touched: $c"
}
health_never_run() {
  ! grep -E '^systemctl --user (start|restart) ' "$SHIM_STATE/calls" | grep -qF "$HEALTH" \
    || die_t "install.sh ran $HEALTH itself"
}

t_fresh_install_leaves_no_pending_restart() {
  installs
  grep -q '^systemctl --user restart .*code-server\.service' "$SHIM_STATE/calls" || die_t "code-server was not started"
  health_never_run
  no_list
}

t_unchanged_rerun_touches_no_service() {
  installs
  installs
  services_untouched
  no_list
}

t_leftover_of_an_earlier_version_goes_away_without_a_restart() {
  installs
  printf '%s\n' "$HEALTH" >"$PENDING"
  installs
  services_untouched
  no_list
}

t_a_changed_health_service_needs_only_the_daemon_reload() {
  installs
  printf '# a later release\n' >>"$T/repo/systemd/$HEALTH"
  installs
  grep -qx '# a later release' "$HOME/.config/systemd/user/$HEALTH" || die_t "the new file was not installed"
  grep -qx 'systemctl --user daemon-reload' "$SHIM_STATE/calls" || die_t "no daemon-reload"
  services_untouched
  no_list
}

t_a_real_pending_restart_is_kept_and_then_done() {
  installs
  printf '%s\n' "$HEALTH" >"$PENDING"
  installs --set CODE_SERVER_TZ=Asia/Tokyo --no-start
  services_untouched
  [[ $(cat "$PENDING") == code-server.service ]] || die_t "want code-server.service listed, got: $(cat "$PENDING" 2>&1)"
  installs
  grep -qx 'systemctl --user restart code-server.service' "$SHIM_STATE/calls" || die_t "code-server was not restarted"
  health_never_run
  no_list
}

t_dry_run_changes_nothing() {
  installs
  printf '%s\n' "$HEALTH" >"$PENDING"
  installs --dry-run
  services_untouched
  [[ $(cat "$PENDING") == "$HEALTH" ]] || die_t "--dry-run changed pending-restart"
}

run() {
  local t=$1 log rc
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/shim/images" "$T/bin" "$T/linger" "$T/tmp" "$T/repo/tests"
    cp -pR "$REPO/scripts" "$REPO/quadlet" "$REPO/systemd" "$REPO/config" "$REPO/VERSION" "$T/repo/"
    printf '#!/bin/sh\nexit 0\n' >"$T/repo/tests/smoke.sh"
    # the image exists, and so do the volumes once their Quadlet files are there
    mkdir -p "$T/shim/volumes"/woow-code-server-{pi-data,ide,extensions}
    # stand-ins for the host tools install.sh asks: linger is on, the port is free, /healthz is 200
    printf '#!/bin/sh\nexit 0\n' >"$T/bin/systemd-analyze"
    printf '#!/bin/sh\nexit 0\n' >"$T/bin/ss"
    printf '#!/bin/sh\necho yes\n' >"$T/bin/loginctl"
    printf '#!/bin/sh\nprintf 200\n' >"$T/bin/curl"
    # the generator: one empty unit for every Quadlet file
    cat >"$T/bin/quadlet" <<'GEN'
#!/usr/bin/env bash
for f in "$QUADLET_UNIT_DIRS"/*; do
  b=${f##*/}
  case $b in
    *.container) u=${b%.container}.service ;;
    *.volume) u=${b%.volume}-volume.service ;;
    *) continue ;;
  esac
  printf -- '---%s---\n[Service]\n' "$u"
done
GEN
    # podman exec: the settings merge has nothing to change; everything else is the double
    cat >"$T/bin/podman" <<GEN
#!/usr/bin/env bash
if [[ \${1:-} == exec ]]; then
  printf 'podman %s\n' "\$*" >>"\$SHIM_STATE/calls"
  if [[ " \$* " == *" sh -s "* ]]; then cat >/dev/null; echo unchanged; fi
  exit 0
fi
exec "$REPO/tests/shims/podman" "\$@"
GEN
    ln -s "$REPO/tests/shims/systemctl" "$T/bin/systemctl"
    chmod +x "$T/bin"/{systemd-analyze,ss,loginctl,curl,quadlet,podman} "$T/repo/tests/smoke.sh"
    export HOME=$T/home TMPDIR=$T/tmp SHIM_STATE=$T/shim PATH=$T/bin:$PATH
    export SHIM_IMAGES_ALL=1 SHIM_DEFAULT_HEALTHY=1 QL_POLL_INTERVAL=0
    export QL_QUADLET_BIN=$T/bin/quadlet QL_USER_GENERATOR=$T/bin/quadlet QL_LINGER_DIR=$T/linger
    export QL_SD_PRIVATE=$T/no-socket QL_SHADOW_DIRS=$T/none XDG_RUNTIME_DIR=$T/tmp
    export GIT_USER_NAME=Test GIT_USER_EMAIL=test@example.com
    unset QL_STATE_ROOT QL_QUADLET_DIR QL_SYSTEMD_USER_DIR QL_CONFIG_ROOT QL_LOCK_HELD QL_APP QL_DRY_RUN QL_HOLD_UNITS WOOW_SETTINGS_CHANGES
    PENDING=$HOME/.local/state/woow-quadlet/woow-code-server/pending-restart
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1)) && printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1)) && FAILED+=("$t") && printf 'FAIL  %s\n' "$t" && sed 's/^/      /' "$log"
  fi
}

while read -r t; do run "$t"; done < <(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p')
printf '%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
