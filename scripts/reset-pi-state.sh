#!/usr/bin/env bash
# scripts/reset-pi-state.sh: wipe this deployment's private agent state and start over with a
# freshly seeded store. The Podman counterpart of the HA add-on's one-shot reset_pi_state.
#
#   scripts/reset-pi-state.sh --yes
#
# Deletes the volume woow-code-server-pi-data, which is /data/pi-agent in the container: the
# pi, Claude Code and Codex logins, sessions, skills, the shared MCP config, pi's settings and
# models, and npm globals installed into /data/pi-agent/npm-global. The HA add-on removes the
# same directory (rm -rf /data/pi-agent). Kept: the workspace, the IDE settings and user
# extensions (their own volumes), the login password, the tailscale sidecar and its state,
# ~/.ssh and ~/.gitconfig.
#
# A running code-server is stopped, the volume is removed and created again by its Quadlet
# unit, and code-server is started: podman fills the empty volume from the image and pi-seed
# (woow-code-server-entry, every start) writes settings.json from PI_DEFAULT_PROVIDER /
# PI_DEFAULT_MODEL. A stopped code-server stays stopped and is seeded when it starts. If a
# step fails after the stop, code-server is started again. There is no undo: back up first
# with scripts/backup.sh if the logins or sessions matter.
#
# The Cockpit settings page runs it as the maintenance action reset-pi-state
# (config/settings.json) after its own confirmation; from a shell it needs --yes.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
APP=woow-code-server
UNIT='code-server.service'
CONTAINER='code-server'
VOLUME='woow-code-server-pi-data'
VOLUME_UNIT='woow-code-server-pi-volume.service'

yes=0
while (($#)); do
  case $1 in
    --yes) yes=1 ;;
    -h | --help) sed -n '2,22p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done
((yes)) || ql_die "this deletes the pi, Claude Code and Codex logins, sessions and skills of this deployment; add --yes to confirm"
export QL_APP=$APP
ql_require_rootless
ql_require_user_systemd
ql_lock "$APP"
for u in "$UNIT" "$VOLUME_UNIT"; do
  [[ $(systemctl --user show -p LoadState --value "$u" 2>/dev/null) == loaded ]] \
    || ql_die "$u is not installed; run scripts/install.sh first"
done

start_again() {
  ql_info "starting $UNIT again"
  systemctl --user start "$UNIT" || ql_warn "could not start $UNIT; run: systemctl --user start $UNIT"
}
running=0
if systemctl --user is-active --quiet "$UNIT"; then running=1; fi
if ((running)); then
  # From here on, a failure must not leave the IDE down.
  ql_cleanup start_ide start_again
  ql_info "stopping $UNIT"
  systemctl --user stop "$UNIT" || ql_die "could not stop $UNIT"
fi

if podman volume exists "$VOLUME"; then
  podman volume rm "$VOLUME" >/dev/null \
    || ql_die "cannot remove the volume $VOLUME (another container uses it? podman ps -a --filter volume=$VOLUME); nothing was reset"
  ql_info "removed the volume $VOLUME (pi, Claude Code and Codex state)"
fi
systemctl --user restart "$VOLUME_UNIT" || ql_die "cannot create $VOLUME again through $VOLUME_UNIT"
podman volume exists "$VOLUME" || ql_die "$VOLUME_UNIT did not create $VOLUME"
ql_info "created an empty $VOLUME"

if ((running)); then
  ql_cleanup_clear start_ide
  ql_info "starting $UNIT (the new store is seeded at start)"
  systemctl --user start "$UNIT" || ql_die "could not start $UNIT; see: journalctl --user -u $UNIT -n 100"
  ql_wait_container_healthy "$CONTAINER" 600 \
    || ql_die "$CONTAINER did not become healthy; see: journalctl --user -u $UNIT -n 100"
  podman exec -u coder "$CONTAINER" test -f /data/pi-agent/.woow-pi-store \
    || ql_die "the new pi state was not seeded (/data/pi-agent/.woow-pi-store is missing)"
  ql_info "the pi state is reset and seeded again"
else
  ql_info "$UNIT is not running; the new pi state is seeded when it starts (systemctl --user start $UNIT)"
fi
ql_info "sign in again in the IDE terminal: pi login, claude, codex login --device-auth"
