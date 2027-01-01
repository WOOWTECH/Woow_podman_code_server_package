#!/usr/bin/env bash
# tests/ci-image-smoke.sh: start a freshly built image in a throwaway rootless podman container
# the way quadlet/code-server.container runs it (keep-id, the config secret, named volumes,
# 127.0.0.1 publish), then run the parity suites against it through PODMAN_CONTAINER (see
# tests/lib/parity.sh). CI only (build.yml, pull_request, amd64): it refuses to run outside CI
# or next to an existing code-server-config secret, and removes its container, volumes and
# secret at the end. No LLM calls; smoke-toolchain.sh installs one npm package in the container.
#
#   tests/ci-image-smoke.sh <image already in podman storage>
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
IMAGE=${1:?usage: tests/ci-image-smoke.sh <image>}
NAME=cs-ci-smoke
PORT=18443
SECRET=code-server-config # the name scripts/show-password.sh reads
VOLS=(cs-ci-smoke-pi cs-ci-smoke-ide cs-ci-smoke-ext)
EXPECT_VERSION='4.151.0 65ea9ef6762a592e3cf1bf0d5ca810d8d86b86f4 with Code 1.151.0'
EXPECT_NODE='v24.22.3'

[[ ${CI:-} == true ]] || { echo "ci-image-smoke: CI only (CI=true not set)" >&2; exit 2; }
if podman secret inspect "$SECRET" >/dev/null 2>&1; then
  echo "ci-image-smoke: a podman secret $SECRET already exists; refusing to touch it" >&2
  exit 2
fi

WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ci-image-smoke.XXXXXX")
cleanup() {
  podman logs --tail 40 "$NAME" >"$WORK/container.log" 2>&1 && sed 's/^/  log  /' "$WORK/container.log"
  podman rm -f "$NAME" >/dev/null 2>&1
  podman volume rm -f "${VOLS[@]}" >/dev/null 2>&1
  podman secret rm "$SECRET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

pass=0 fail=0
ok() { printf '  PASS  %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$*"; fail=$((fail + 1)); }

# Same YAML scripts/install.sh writes; the password never reaches argv or the log.
pw=$(python3 -c 'import secrets; print(secrets.token_hex(12))')
printf 'auth: password\npassword: "%s"\ncert: false' "$pw" | podman secret create "$SECRET" - >/dev/null \
  || { echo "ci-image-smoke: podman secret create failed" >&2; exit 1; }
unset pw
mkdir -p "$WORK/workspace"

echo "== start $IMAGE as $NAME (127.0.0.1:$PORT)"
# As quadlet/code-server.container: Pull=never, NoNewPrivileges=true, its PATH.
if ! podman run -d --pull=never --name "$NAME" \
  --security-opt no-new-privileges \
  -p "127.0.0.1:$PORT:8080" \
  --userns keep-id:uid=1000,gid=1000 \
  --secret "$SECRET,type=mount,target=/run/secrets/code-server-config.yaml,uid=1000,gid=1000,mode=0400" \
  -e CODE_SERVER_CONFIG=/run/secrets/code-server-config.yaml \
  -e TZ=Asia/Taipei -e LOG_LEVEL=info \
  -e PATH=/mnt/host-local-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  -e PI_AGENT_DATA_DIR=/data/pi-agent -e PI_CODING_AGENT_DIR=/data/pi-agent \
  -e PI_TELEMETRY=0 -e PI_SKIP_VERSION_CHECK=1 -e CODEX_HOME=/data/pi-agent/codex \
  -v cs-ci-smoke-pi:/data/pi-agent \
  -v cs-ci-smoke-ide:/home/coder/.local/share/code-server/User \
  -v cs-ci-smoke-ext:/home/coder/.local/share/code-server/extensions \
  -v "$WORK/workspace:/workspace:rw" -w /workspace \
  --health-cmd 'curl -sf http://127.0.0.1:8080/healthz' \
  --health-interval 30s --health-timeout 10s --health-start-period 30s --health-retries 3 \
  "$IMAGE" >/dev/null; then
  echo "ci-image-smoke: podman run failed" >&2
  exit 1
fi

# Active check: a runner may have no systemd timer to run the healthcheck on its own.
healthy=0
for _ in $(seq 1 60); do
  if podman healthcheck run "$NAME" >/dev/null 2>&1; then healthy=1; break; fi
  sleep 3
done
if ((healthy)); then ok "container became healthy"; else bad "container not healthy after 180s"; fi

echo
echo "== versions the image really runs"
v=$(podman exec -u coder "$NAME" code-server --version 2>/dev/null)
if grep -qxF "$EXPECT_VERSION" <<<"$v"; then ok "code-server --version = $EXPECT_VERSION"; else bad "code-server --version = ${v:-<none>} (expected $EXPECT_VERSION)"; fi
v=$(podman exec -u coder "$NAME" /usr/lib/code-server/lib/node --version 2>/dev/null)
if [[ $v == "$EXPECT_NODE" ]]; then ok "bundled node = $v"; else bad "bundled node = ${v:-<none>} (expected $EXPECT_NODE)"; fi

export PARITY_TARGET=podman PODMAN_CONTAINER=$NAME CODE_SERVER_HOST=127.0.0.1 CODE_SERVER_PORT=$PORT
for s in smoke-container.sh smoke-acp.sh smoke-pi-integration.sh smoke-toolchain.sh; do
  echo
  echo "== tests/$s"
  if "$REPO/tests/$s"; then ok "tests/$s"; else bad "tests/$s"; fi
done

echo
echo "== $pass passed, $fail failed"
((fail == 0))
