# Woow code-server — browser IDE with the pi coding agent + ACP client wired in.
#
# Starts from the upstream codercom/code-server image (Debian trixie; the IDE
# runs on code-server's own bundled Node, 24.22.3 in 4.151.0) and adds:
#   - Node 22.x from nodesource. code-server ships with a bundled Node used
#     only for the IDE process itself; the pi CLI runs as a subprocess and
#     needs a >=22 runtime, so we install a system Node next to the bundled one.
#   - Python 3, git, openssh-client, curl, jq — the "what you always end up
#     apt-get installing on the first day" minimum set for a dev sandbox.
#   - @earendil-works/pi-coding-agent (pi CLI), pinned to the version this
#     org aligns across all three code-server deployments (podman, the HA
#     add-on, the k3s chart) — see PARITY_CONTRACT.md. pi's state here is
#     private to THIS deployment; it is not shared with any other package.
#   - pi-acp: the community bridge that translates ACP JSON-RPC (what the ACP
#     Client VS Code extension speaks) to pi's own `--mode rpc` protocol.
#   - The ACP Client extension itself, from open-vsx (code-server's default
#     registry — the Microsoft Marketplace ToS forbids code-server users).
#
# The pi-code wrapper in rootfs/ scopes HOME to /data/pi-agent/home for the
# pi subprocess only, without moving code-server's own HOME. /data/pi-agent
# is an internal, deployment-private volume (see quadlet/woow-code-server-pi.volume)
# seeded from /opt/pi-agent-skel at build time — first run needs one
# `pi login` inside this container (see README "First run").

ARG CODE_SERVER_VERSION=4.151.0
FROM docker.io/library/node:22.23.2-bookworm-slim AS connector-vsix
WORKDIR /build/extensions
RUN apt-get update && apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
COPY extensions/ ./
RUN npm ci --ignore-scripts --no-audit --no-fund && npm run package

FROM docker.io/codercom/code-server:${CODE_SERVER_VERSION}

# All apt / npm / extension work runs as root; the ENTRYPOINT drops back to
# coder before starting code-server.
USER root

# Explicit, backed-up GPT-6 gateway migration; never runs on startup.
COPY patches/configure-pi-responses.mjs /opt/woow-agent-tools/configure-pi-responses.mjs

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Asia/Taipei \
    PI_TELEMETRY=0 \
    PI_SKIP_VERSION_CHECK=1

# --- System packages -----------------------------------------------------
# Node 22 lives at /usr/bin/node after this block; code-server's bundled
# Node stays where it was, so the IDE itself is unaffected by the version
# bump. `git` + `openssh-client` are what makes the workspace usable at
# all — clone, commit, push. Python 3 covers script tooling users install
# via pip in the terminal.
#
# nodesource distributes their apt keyring separately from the repo
# definition; installing them together is the standard pattern documented
# by nodesource itself. We use apt over the "one-liner install script" so
# there is exactly one place that decides which repo we trust.
#
# python3 + venv + pip (NOT python3-minimal). An earlier revision dropped
# these citing a Debian Trixie metadep deadlock under
# --no-install-recommends (commit cbb964b). Re-tested against this exact
# base on 2026-09-10: no deadlock, clean install, pip 25.1.1. The
# minimal-only image was actively harmful — a field test found pi unable
# to run a pytest suite it had just written (`pytest` -> 127,
# `python3 -m pip` -> No module named pip, `ensurepip` also absent,
# `python3 -m venv` failing), with no working escape hatch: the old
# comment's advice to `apt install` at runtime via SUDO_PASSWORD is dead
# because the quadlet sets NoNewPrivileges=true (and k3s sets
# allowPrivilegeEscalation:false + drop ALL), so sudo cannot elevate.
# The HA add-on never had this problem — it layers on a base that already
# ships pip — which made this a real three-platform parity break.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git gnupg jq openssh-client \
      python3 python3-venv python3-pip \
      tzdata \
 && mkdir -p /etc/apt/keyrings \
 && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends nodejs \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* \
 && ln -sf /usr/bin/python3 /usr/local/bin/python

# --- pi CLI + ACP adapter ------------------------------------------------
# pi and pi-acp are pinned to the versions PARITY_CONTRACT.md (1.4) locks
# across all three code-server deployments (podman/HA/k3s). Bump all three
# repos together; see PARITY_CONTRACT.md §2.1 and §8 before changing.
#
# Since contract 1.4 they install with `npm ci` from their own lockfile in
# /opt/woow-pi (a §2.4 shared file), not with an unpinned `npm install -g`:
# pi 1.0.1 stopped shipping npm-shrinkwrap.json, so a global install would
# let every indirect dependency float with the build date. The Codex tools
# keep their separate lockfile in /opt/woow-agent-tools. /usr/local/bin is on
# the PATH /etc/profile sets for login shells, like the codex links below.
#
# pi-acp spawns `pi --mode rpc` (found on PATH) and bridges it to ACP
# JSON-RPC over stdio, which is what the ACP Client extension consumes.
ARG PI_CODING_AGENT_VERSION=1.7.0
ARG PI_ACP_VERSION=0.0.35
COPY rootfs/opt/woow-pi/package*.json /opt/woow-pi/
RUN npm ci --prefix /opt/woow-pi --omit=dev --no-fund --no-audit \
 && ln -sf /opt/woow-pi/node_modules/.bin/pi /usr/local/bin/pi \
 && ln -sf /opt/woow-pi/node_modules/.bin/pi-acp /usr/local/bin/pi-acp \
 && test "$(pi --version)" = "${PI_CODING_AGENT_VERSION}" \
 && test "$(jq -r .version /opt/woow-pi/node_modules/pi-acp/package.json)" = "${PI_ACP_VERSION}" \
 && command -v pi-acp >/dev/null

# --- Claude Code CLI + its ACP adapter (PARITY_CONTRACT.md v1.1) -----------
# Claude Code joins pi as a second agent on all three deployments:
#   - `claude` on the terminal PATH (the official CLI; npm pulls the native
#     linux-x64 / linux-arm64 binary through its optionalDependencies),
#   - `claude-agent-acp` as a second agent in the ACP Client sidebar (the
#     Agent Client Protocol adapter built on the Claude Agent SDK),
#   - the official VS Code extension, installed further down.
# Same install rule as pi above and for the same reason: npm's DEFAULT
# prefix (/usr), so the launchers land in /usr/bin and survive /etc/profile.
# All three read one state dir, CLAUDE_CONFIG_DIR=/data/pi-agent/claude on
# the persistent pi volume, so one `claude` login serves the terminal, the
# sidebar and the extension, and survives a container recreate.
ARG CLAUDE_CODE_VERSION=2.1.331
ARG CLAUDE_AGENT_ACP_VERSION=0.114.0
RUN npm install -g --omit=dev --no-fund --no-audit \
      "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
      "@agentclientprotocol/claude-agent-acp@${CLAUDE_AGENT_ACP_VERSION}" \
 && v=$(claude --version | awk '{print $1}') \
 && test "$v" = "${CLAUDE_CODE_VERSION}" \
 && test -x "$(command -v claude-agent-acp)" \
 && npm ls -g --depth 0 "@agentclientprotocol/claude-agent-acp" | grep -q "@${CLAUDE_AGENT_ACP_VERSION}"
# The CLI would otherwise try to self-update into the root-owned /usr prefix
# (uid 1000 cannot write it) and drift off the pinned version.
ENV CLAUDE_CONFIG_DIR=/data/pi-agent/claude \
    DISABLE_AUTOUPDATER=1

# Codex CLI and ACP versions are locked with the shared tools below.
ARG CODEX_CLI_VERSION=0.172.0
ARG CODEX_ACP_VERSION=2.12.1

# --- Stop silent Unicode-space path corruption ---------------------------
# pi folds U+00A0, U+2000-200A, U+202F, U+205F and U+3000 to an ASCII space
# on every read/write/edit, and builds its read fallback chain from the
# ALREADY-FOLDED path — so the exact path the caller asked for is never
# tried. Reproduced end to end on this image (pi 0.83.0):
#
#   - read of `Q1<U+3000>報告.txt` returned the contents of the sibling
#     `Q1<SPACE>報告.txt`, with isError:false. A confidential/public pair
#     differing only by space type cross-reads.
#   - write to `V1<U+3000>DOC.txt` reported success and OVERWROTE the
#     ASCII-space sibling instead — silent data loss.
#   - an existing file containing U+3000 is simply unreachable, and the
#     ENOENT prints the folded path, which looks identical to the request.
#
# U+3000 IDEOGRAPHIC SPACE is ordinary in Traditional Chinese and Japanese
# filenames, so for a zh-TW deployment this is data loss, not an edge case.
# The patch turns folding into a READ-ONLY FALLBACK (a path pasted with a
# non-breaking space still resolves) while writes are never rewritten.
#
# The sibling pi-agent product line has carried this fix since its own
# 0.14.x; the code-server images never picked it up, which is what this
# block corrects. The script asserts every hunk and fails the build on an
# unrecognised shape, so an upstream bump cannot silently drop the fix.
#
# Layout note for 0.83.0 (differs from the 0.85.1 the patch was written
# against): the folding helper in dist/utils/paths.js is generic and only
# folds when a caller passes normalizeUnicodeSpaces:true, so it needs no
# change — the call sites are what actually opt in.
#
# Since pi 0.84.3 the `pi` command runs dist/bundle/cli.js, which carries its
# own minified copy of the path code in a dist/bundle/chunks/*.js file whose
# name changes every release. Until pipeline #222 only the module files were
# patched, so terminal pi, the ACP sidebar (`pi --mode rpc`) and Omnigent kept
# folding. The file list is therefore every path-utils.js plus every bundle
# chunk that defines resolveToCwd/normalizeToolPath, picked by content. The
# script fails the build on any hunk that does not match exactly once, on an
# unrecognised file, and when a required shape (module core tools, bundle
# core tools) is missing from the list — that replaced the old ">= 2
# path-utils.js" count; pi 1.x has a single path-utils.js and one bundle chunk
# (checked on 1.7.0 for contract 1.4: both hunks still apply).
# f1-verify.mjs then runs in the build too, driving the bundle's own
# read/write/edit tools; tests/smoke-pi-integration.sh runs it again live.
#
# NOTE: written for POSIX sh, not bash. This Containerfile sets no SHELL
# directive, so RUN executes under dash — the sibling pi-agent Dockerfile's
# `mapfile -d '' … < <(find …)` form dies here with
# "Syntax error: redirection unexpected". xargs -0 gives the same
# any-filename safety without needing bash. Without pipefail, an empty grep
# is still caught: the script refuses a list with no bundle chunk.
COPY patches/ /opt/patches/
RUN set -eu; \
    ROOT=/opt/woow-pi/node_modules/@earendil-works; \
    { find "${ROOT}" -path '*/dist/*/tools/path-utils.js' -print0; \
      find "${ROOT}" -path '*/pi-coding-agent/dist/bundle/chunks/*.js' \
        -exec grep -lZE 'function (resolveToCwd|normalizeToolPath)\(' {} +; } \
    | xargs -0 node /opt/patches/fix-unicode-space-paths.mjs; \
    node /opt/patches/f1-verify.mjs

# --- Keep secrets out of code-server's own debug and trace log ------------
# At debug and trace (CODE_SERVER_LOG_LEVEL, the container's LOG_LEVEL) code-server
# logs whole environments (at start and for every new terminal), its start
# arguments (the login password from the code-server-config secret among them)
# and what is typed and printed in terminals. The patch is the HA add-on's,
# byte-identical: environments are logged with variable names only, the start
# arguments without password / hashed-password / github-auth, an OAuth token
# request with its field names only, the settings database (trace with
# VSCODE_TRACE_STORAGE) without values, and the terminal process stays at info.
# /usr/lib/code-server is where the upstream image's .deb puts code-server (its
# lib/vscode/out files are the same as the release tarball's; checked on 4.151.0).
# It fails the build on another code-server version or when a line does not match
# exactly once; the command substitution fails it under `set -e` and the test
# fails it when the script prints nothing (dash: no pipefail, so no pipe here).
RUN set -eu; \
    out=$(node /opt/patches/patch-code-server-log-secrets.mjs /usr/lib/code-server); \
    test "$out" = 'code-server logs environment variable names only; no terminal content'

# --- What the image really runs -------------------------------------------
# The patch above only reads package.json. Ask the code-server binary itself
# (PARITY_CONTRACT P01, and the commit P32/P34 build their path from) and the
# bundled Node the IDE process runs on. Update these with CODE_SERVER_VERSION.
# Output goes to a file first: dash has no pipefail, and grep -x then needs
# the whole line to match. CODE_SERVER_CONFIG=/dev/null: without it code-server
# writes ~/.config/code-server/config.yaml (a random password) even for --version.
RUN set -eu; \
    CODE_SERVER_CONFIG=/dev/null code-server --version > /tmp/cs-version; cat /tmp/cs-version; \
    grep -qxF '4.151.0 65ea9ef6762a592e3cf1bf0d5ca810d8d86b86f4 with Code 1.151.0' /tmp/cs-version; \
    /usr/lib/code-server/lib/node --version > /tmp/cs-node; cat /tmp/cs-node; \
    grep -qxF 'v24.22.3' /tmp/cs-node; \
    rm -f /tmp/cs-version /tmp/cs-node

# --- npm global prefix, for RUNTIME installs only -------------------------
# Deliberately declared AFTER pi/pi-acp are installed above, not before.
#
# The build-time CLIs must have launchers in a bin dir that survives
# /etc/profile, which unconditionally overwrites PATH for every LOGIN shell
# (and code-server's integrated terminal is a login shell): /usr/bin for
# Claude Code (npm's default prefix), /usr/local/bin for the pi and Codex
# links into their lockfile directories. An earlier
# attempt at this fix set NPM_CONFIG_PREFIX before the install; `pi` then
# resolved fine in a non-login shell via the image ENV and vanished with
# "command not found" the moment anyone opened a terminal — which would
# have broken both terminal pi and the pi-acp -> pi lookup the ACP panel
# depends on. Caught by verifying the built image, not by reading it.
#
# So: the build-time install stays where it was, and only what a USER
# installs at runtime is redirected to a coder-writable prefix — fixing
# the EACCES that `npm install -g <pkg>` used to hit as uid 1000 under
# NoNewPrivileges. rootfs/etc/profile.d/npm-global.sh puts that prefix's
# bin dir back on PATH for login shells (profile.d runs after the reset).
#
# Runtime globals live in the image layer and are lost on container
# recreate, same as VS Code extensions (PARITY_CONTRACT.md §6). For a
# persistent one, install with an explicit prefix on the state volume:
#   npm install -g --prefix /data/pi-agent/npm-global <pkg>
ENV NPM_CONFIG_PREFIX=/opt/npm-global
RUN mkdir -p /opt/npm-global/bin /opt/npm-global/lib \
 && chown -R coder:coder /opt/npm-global

# Codex CLI + maintained ACP adapter. npm lock also pins transitive dependencies.
COPY rootfs/opt/woow-agent-tools/package*.json /opt/woow-agent-tools/
RUN npm ci --prefix /opt/woow-agent-tools --omit=dev \
 && ln -sf /opt/woow-agent-tools/node_modules/.bin/codex /usr/local/bin/codex \
 && ln -sf /opt/woow-agent-tools/node_modules/.bin/codex-acp /usr/local/bin/codex-acp \
 && test "$(codex --version)" = "codex-cli ${CODEX_CLI_VERSION}" \
 && test "$(codex-acp --version)" = "@agentclientprotocol/codex-acp ${CODEX_ACP_VERSION}"
ENV CODEX_HOME=/data/pi-agent/codex \
    CODEX_PATH=/usr/local/bin/codex

# --- Paseo / Omnigent connector runtimes and installable VSIX -------------
# bzip2: Paseo's local speech models (dictation, voice mode) are .tar.bz2
# archives and GNU tar runs the standalone `bzip2` program for them. The base
# ships only libbz2, so every model download failed with "tar exited with
# code 2" and the archive stayed on the data volume. The probe below unpacks
# a real .tar.bz2 so a base change that drops it fails the build.
COPY connectors/ /opt/woow-connectors/
COPY --from=connector-vsix /build/extensions/dist/ /opt/woow-connector-vsix/
RUN apt-get update \
 && apt-get install -y --no-install-recommends tmux bubblewrap util-linux bzip2 \
 && rm -rf /var/lib/apt/lists/* \
 && probe="$(mktemp -d)" && echo ok > "${probe}/f" \
 && tar -cjf "${probe}/f.tar.bz2" -C "${probe}" f && rm "${probe}/f" \
 && tar -xjf "${probe}/f.tar.bz2" -C "${probe}" && grep -qx ok "${probe}/f" && rm -rf "${probe}" \
 && chmod +x /opt/woow-connectors/install-runtime.sh \
             /opt/woow-connectors/paseo/install-runtime.sh \
             /opt/woow-connectors/omnigent/install-runtime.sh \
 && /opt/woow-connectors/install-runtime.sh

# --- Rootfs overlay ------------------------------------------------------
# Contains:
#   - /usr/local/bin/pi-code — the HOME-scoping wrapper used as the ACP
#     command in settings.json.
#   - /usr/local/bin/pi-seed — idempotent pi-state-store seeder. Byte-
#     identical across all three deployments (see rootfs/opt/SHA256SUMS);
#     the HA add-on and k3s chart vendor these same three files.
#   - /etc/profile.d/pi.sh — scopes terminal `pi` invocations to the same
#     state directory the ACP chat panel uses.
#   - /etc/profile.d/claude.sh — the same for terminal `claude`
#     (CLAUDE_CONFIG_DIR + no self-update), also byte-identical x3.
#   - /etc/skel/.local/share/code-server/User/settings.json — first-boot
#     default VS Code settings pre-wiring the ACP Client extension to
#     the pi adapter. code-server copies /etc/skel into the coder user's
#     $HOME on first run.
COPY rootfs/ /
# Replace the npm symlink after copying rootfs; never write through it into npm.
RUN chmod 0755 /usr/local/bin/woow-codex /opt/woow-agent-tools/sandbox-bin/bwrap \
 && rm -f /usr/local/bin/codex && ln -s /usr/local/bin/woow-codex /usr/local/bin/codex \
 && sh -n /usr/local/bin/woow-codex && bash -n /opt/woow-agent-tools/sandbox-bin/bwrap \
 && test -x /usr/bin/bwrap && codex --version
RUN chmod +x /usr/local/bin/pi-code /usr/local/bin/pi-seed \
             /usr/local/bin/codex-code /usr/local/bin/woow-agent-sync /usr/local/bin/woow-code-server-entry \
             /usr/local/bin/woow-connectors /usr/local/bin/woow-connectors-service \
 && sha256sum -c /opt/SHA256SUMS

# --- pi state skeleton -----------------------------------------------------
# /opt/pi-agent-skel is the canonical empty store, copied into the image at
# /data/pi-agent too: podman populates an empty NAMED volume from the
# image's own content the first time it is mounted, so the internal
# woow-code-server-pi-data volume comes up pre-seeded with no runtime hook
# needed. The HA add-on and the k3s chart instead run pi-seed at startup
# (an s6 oneshot / an initContainer, respectively) to copy the identical
# skeleton onto their own storage substrate — same skeleton, three ways of
# getting it onto disk.
RUN mkdir -p /opt/pi-agent-skel/home/.pi/agent \
             /opt/pi-agent-skel/sessions \
             /opt/pi-agent-skel/skills \
             /opt/pi-agent-skel/npm-global/bin \
             /opt/pi-agent-skel/claude \
             /opt/pi-agent-skel/codex \
 && touch /opt/pi-agent-skel/.woow-pi-store \
 && mkdir -p /data \
 && cp -a /opt/pi-agent-skel /data/pi-agent \
 && ln -sfn /data/pi-agent/skills /data/pi-agent/home/.pi/agent/skills \
 && chown -R coder:coder /opt/pi-agent-skel /data/pi-agent \
 && chmod 700 /data/pi-agent /opt/pi-agent-skel/claude /data/pi-agent/claude \
              /opt/pi-agent-skel/codex /data/pi-agent/codex

# --- Terminal pi shares state with the ACP chat panel ---------------------
# code-server's default HOME is /home/coder, but the ACP chat panel scopes
# its pi process to /data/pi-agent/home via the pi-code wrapper. When a
# user opens the code-server terminal and types plain `pi`, the CLI runs
# under HOME=/home/coder and looks for auth at /home/coder/.pi/agent/auth.json
# — which never exists, so the TUI would prompt for login even though the
# ACP panel is already signed in.
#
# The fix is PI_CODING_AGENT_DIR=/data/pi-agent, exported by
# /etc/profile.d/pi.sh (shipped via rootfs/) and by the image ENV, so pi
# reads state from there regardless of HOME.
#
# The /home/coder/.pi symlink below is a SKILLS BRIDGE, not a second layer
# of defence. An earlier version of this comment claimed pi versions that
# "fall back to $HOME/.pi still resolve to the same store" — that is false
# and was verified false: the only thing under that tree is
# `agent/skills -> /data/pi-agent/skills`. auth.json, settings.json,
# models-store.json and sessions/ all live one level up, directly in
# /data/pi-agent. Strip PI_CODING_AGENT_DIR and pi finds its skills and
# then fails with "No API key found".
#
# Do NOT try to make the claim true by symlinking auth.json in: pi rewrites
# it write-temp-then-rename on OAuth refresh, which would replace the
# symlink with a real file and split the credential store in two. The env
# is set on every shipped path; that is what this relies on.
#
# The symlink target already exists at build time (the skeleton step above
# populates /data/pi-agent/home/.pi), but the link is created
# unconditionally so it also self-heals if a future image build ever
# changes that.
RUN ln -sfn /data/pi-agent/home/.pi /home/coder/.pi \
 && chown -h coder:coder /home/coder/.pi

# --- ACP Client extension ------------------------------------------------
# Pinned version so a background upstream refresh cannot silently change
# the sidebar behaviour or the settings.json schema out from under a
# working deployment. Bump manually after verifying a new release.
#
# code-server hardcodes the OpenVSX registry — the Microsoft Marketplace
# ToS explicitly forbids third-party clients, so the environment overrides
# below are the correct-and-only way to fetch extensions from a public
# source in this image. Do NOT swap for marketplace.visualstudio.com.
#
# The official Claude Code extension (anthropic.claude-code) rides the same
# route and pin discipline. Open VSX publishes it per target platform
# (linux-x64 / linux-arm64); code-server picks the one matching the build
# arch. It runs the same Claude Code and reads the same CLAUDE_CONFIG_DIR
# as the terminal `claude` and the sidebar's claude-agent-acp.
ARG ACP_CLIENT_VERSION=0.2.0
ARG CLAUDE_CODE_EXTENSION_VERSION=2.1.331
USER coder
RUN SERVICE_URL=https://open-vsx.org/vscode/gallery \
    ITEM_URL=https://open-vsx.org/vscode/item \
    code-server --install-extension "formulahendry.acp-client@${ACP_CLIENT_VERSION}" \
 && SERVICE_URL=https://open-vsx.org/vscode/gallery \
    ITEM_URL=https://open-vsx.org/vscode/item \
    code-server --install-extension "anthropic.claude-code@${CLAUDE_CODE_EXTENSION_VERSION}" \
 && code-server --list-extensions --show-versions | grep -qx "anthropic.claude-code@${CLAUDE_CODE_EXTENSION_VERSION}" \
 && code-server --list-extensions --show-versions | grep -qx "formulahendry.acp-client@${ACP_CLIENT_VERSION}"

# Keep the pinned extensions in code-server's built-in directory. User-installed
# extensions get a persistent named volume in Quadlet; leaving the pins in that
# user directory would let an older volume hide a newer image's pinned versions.
# The PaaS derivative uses this same built-in layout for its tenant PVC.
USER root
RUN set -eu; \
    builtin=/usr/lib/code-server/lib/vscode/extensions; \
    userdir=/home/coder/.local/share/code-server/extensions; \
    test -d "$builtin"; \
    for id in "formulahendry.acp-client-${ACP_CLIENT_VERSION}" "anthropic.claude-code-${CLAUDE_CODE_EXTENSION_VERSION}"; do \
      src=$(find "$userdir" -mindepth 1 -maxdepth 1 -type d -name "${id}*" | head -n1); \
      test -n "$src" || { echo "missing pinned extension $id" >&2; exit 1; }; \
      mv "$src" "$builtin/$(basename "$src")"; \
    done; \
    rm -rf "$userdir"; \
    mkdir -p "$userdir"; \
    chown coder:coder "$userdir"; \
    for id in "formulahendry.acp-client-${ACP_CLIENT_VERSION}" "anthropic.claude-code-${CLAUDE_CODE_EXTENSION_VERSION}"; do \
      manifest=$(find "$builtin" -mindepth 2 -maxdepth 2 -path "*/${id}*/package.json" | head -n1); \
      test -n "$manifest" || { echo "missing built-in manifest $id" >&2; exit 1; }; \
      test "$(jq -r .version "$manifest")" = "${id##*-}"; \
    done

# Serialize simultaneous approval prompts instead of cancelling earlier requests.
# Applied to the built-in extension so a persistent user volume cannot hide the fix.
RUN set -eu; \
    acp=$(find /usr/lib/code-server/lib/vscode/extensions -mindepth 1 -maxdepth 1 -type d -name "formulahendry.acp-client-${ACP_CLIENT_VERSION}*"); \
    test -n "$acp"; \
    node /opt/patches/patch-acp-permission-queue.mjs "$acp/dist/extension.js"

# Copy the pre-wired settings.json into the coder user's config dir. It
# gets set up by /etc/skel on a fresh $HOME, but users who mount their
# host $HOME as /home/coder skip /etc/skel entirely, so we also install
# it directly here. First-boot with an empty settings.json wins; a
# non-empty file is left alone (documented behaviour of code-server).
USER root
RUN mkdir -p /home/coder/.local/share/code-server/User \
 && cp /etc/skel/.local/share/code-server/User/settings.json \
       /home/coder/.local/share/code-server/User/settings.json \
 && chown -R coder:coder /home/coder/.local

# code-server's own ENTRYPOINT expects to run as coder.
USER coder

# --- Healthcheck ---------------------------------------------------------
# code-server exposes /healthz on its internal port (8080). Pointing at
# 127.0.0.1 inside the container is the correct target — the host publish
# maps <CODE_SERVER_BIND>:<CODE_SERVER_PORT>:8080 externally (127.0.0.1:18443
# by default, see config/woow-code-server.env.example), but internally the
# server always binds 8080. The quadlet sets the same probe as HealthCmd=, so
# health no longer depends on building with --format=docker, and the systemd
# timer in ../systemd/code-server-health.timer re-triggers it every 30s so
# `podman ps` STATUS is fresh between the built-in interval ticks.
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD curl -sf http://127.0.0.1:8080/healthz || exit 1

# --- OCI labels ----------------------------------------------------------
ARG BUILD_VERSION=dev
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.title="Woow Podman code-server" \
      org.opencontainers.image.description="code-server + Pi, Claude Code, Codex and ACP client; private agent state on a rootless Podman volume" \
      org.opencontainers.image.source="https://github.com/WOOWTECH/Woow_podman_code_server_package" \
      org.opencontainers.image.vendor="WOOWTECH" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${BUILD_VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}"

ENTRYPOINT ["/usr/bin/dumb-init", "--", "/usr/local/bin/woow-code-server-entry", "--bind-addr", "0.0.0.0:8080", "."]

# Direct CLI/SDK calls must use the same store as login shells and ACP.
ENV PI_AGENT_DATA_DIR=/data/pi-agent \
    PI_CODING_AGENT_DIR=/data/pi-agent
