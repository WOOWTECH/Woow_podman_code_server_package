#!/usr/bin/env python3
"""Real Home Assistant OS + Supervisor gate: the released add-on 0.1.18 installed from the WOOW HA App Store (2026-11-29).

The add-on is NOT a local add-on here: the gate adds the public WOOW HA App Store repository, lets Supervisor read its
catalog and install woow_ha_code_server exactly as a user does, then checks the bzip2 release on a real HAOS:

  boot HAOS -> onboarding -> add the WOOW HA App Store -> catalog offers 0.1.18 (stable) -> Supervisor install + start
  -> released GHCR image -> bzip2 in the image -> Agent Connect configure/start -> voice (default model unpacks,
  SenseVoice downloads and unpacks) -> three-client core suite (47) -> native panel through real HA login + Ingress
  -> add-on restart / stop+start / disabled-stays-disabled / host reboot -> voice models and choice kept.
Public log: stage names, PASS/FAIL, codes, hashes and versions only.
"""
import asyncio
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import suite  # noqa: E402
from common import run, say, sha  # noqa: E402
from qga import Guest  # noqa: E402
import websockets  # noqa: E402

TMP = Path(os.environ.get('RUNNER_TEMP', '/tmp')) / 'haos'
HAOS_VERSION = os.environ.get('HAOS_VERSION', '18.3')
HAOS_URL = f'https://github.com/home-assistant/operating-system/releases/download/{HAOS_VERSION}/haos_ova-{HAOS_VERSION}.qcow2.xz'
# HA Core 2026.11 under Supervisor serves on port 80; 8123 is only a 307 redirect until onboarding completes.
# The runner's 127.0.0.1:8123 forwards to the guest's port 80 (Host header stays 127.0.0.1:8123).
BASE = 'http://127.0.0.1:8123'
CLIENT = BASE + '/'
STORE_URL = 'https://github.com/WOOWTECH/Woow_HA_App_Store'
STORE_ADDON = 'woow_ha_code_server'
VERSION = '0.1.18'
IMAGE_REPO = 'woowtech/woow-ha-code-server-amd64'
SLUG = None                                    # '<repository hash>_woow_ha_code_server', read from the catalog
WS = '/share/agent-connect-acceptance'
NAME = 'Agent Connect bzip2 store QA (haos-amd64)'
MARKERS = {'piState': '/data/pi-agent/qa-realhost-marker.txt', 'vscode': '/data/vscode/qa-realhost-marker.txt',
           'share': '/share/projects/qa-realhost-marker.txt'}

receipt = {'schemaVersion': 1, 'gate': 'haos-store-amd64', 'modelCalls': 0, 'accountLogins': 0,
           'qaBranchHead': os.environ.get('GITHUB_SHA'), 'checks': []}
if os.environ.get('GITHUB_RUN_ID'):
    receipt['runUrl'] = f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
checks = common.Checks(receipt)
guest = Guest(str(TMP / 'qga.sock'))
state = {'container': None}
AUTH = {}


# ------------------------------------------------------------------ VM
def prepare_and_boot():
    TMP.mkdir(parents=True, exist_ok=True)
    disk = TMP / 'haos.qcow2'
    started = time.monotonic()
    with urllib.request.urlopen(HAOS_URL, timeout=600) as response, open(TMP / 'haos.qcow2.xz', 'wb') as out:
        shutil.copyfileobj(response, out, 1 << 20)
    run(['xz', '-d', '-T0', '-f', str(TMP / 'haos.qcow2.xz')], timeout=1200)
    run(['qemu-img', 'resize', str(disk), '64G'])
    shutil.copy('/usr/share/OVMF/OVMF_VARS_4M.fd', TMP / 'OVMF_VARS.fd')
    run(['qemu-system-x86_64', '-enable-kvm', '-cpu', 'host', '-smp', '3', '-m', '8192', '-machine', 'q35',
         '-drive', 'if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd',
         '-drive', f'if=pflash,format=raw,file={TMP / "OVMF_VARS.fd"}',
         '-drive', f'file={disk},if=virtio,format=qcow2,cache=writeback,discard=unmap',
         '-netdev', 'user,id=n0,ipv6=off,hostfwd=tcp:127.0.0.1:8123-:80', '-device', 'virtio-net-pci,netdev=n0',
         '-chardev', f'socket,path={TMP / "qga.sock"},server=on,wait=off,id=qga0',
         '-device', 'virtio-serial-pci', '-device', 'virtserialport,chardev=qga0,name=org.qemu.guest_agent.0',
         '-serial', f'file:{TMP / "serial.log"}', '-display', 'none', '-daemonize', '-pidfile', str(TMP / 'qemu.pid')])
    checks.add('haos_ova_booted_under_kvm', haosVersion=HAOS_VERSION, seconds=round(time.monotonic() - started))


def http_json(method, path, body=None, token=None, form=False, timeout=60):
    data = None
    headers = {'User-Agent': 'agent-connect-realhost-qa'}
    if body is not None:
        data = urllib.parse.urlencode(body).encode() if form else json.dumps(body).encode()
        headers['Content-Type'] = 'application/x-www-form-urlencoded' if form else 'application/json'
    if token:
        headers['Authorization'] = 'Bearer ' + token
    request = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(request, timeout=timeout) as response:
        raw = response.read()
        return json.loads(raw) if raw else {}


def wait_for(predicate, timeout, interval=5, code='WAIT_TIMEOUT'):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception:
            pass
        time.sleep(interval)
    raise AssertionError(code)


def front_door():
    """What answers on the forwarded port: status code and kind, never the body. Before onboarding only HA Core
    answers the onboarding step list; once onboarded that view is gone (404) and the authenticated API is the check."""
    try:
        if AUTH.get('token'):
            request = urllib.request.Request(BASE + '/api/', headers={'User-Agent': 'agent-connect-realhost-qa',
                                                                      'Authorization': 'Bearer ' + AUTH['token']})
            with urllib.request.urlopen(request, timeout=20) as response:
                body = json.loads(response.read() or b'{}')
                return {'status': response.status, 'apiRunning': body.get('message') == 'API running.'}
        request = urllib.request.Request(BASE + '/api/onboarding', headers={'User-Agent': 'agent-connect-realhost-qa'})
        with urllib.request.urlopen(request, timeout=20) as response:
            kind = response.headers.get('Content-Type', '').split(';')[0]
            body = response.read()
            return {'status': response.status, 'contentType': kind,
                    'onboardingList': kind == 'application/json' and isinstance(json.loads(body), list)}
    except urllib.error.HTTPError as error:
        return {'status': error.code}
    except urllib.error.URLError as error:
        return {'error': 'URLError', 'reason': type(error.reason).__name__, 'detail': suite.redact(error.reason)[:120]}
    except Exception as error:
        return {'error': type(error).__name__, 'detail': suite.redact(error)[:120]}


def inside_view():
    """Is Core listening inside the guest, and does it answer locally? (separates Core from the port forward)"""
    view = {}
    for name, script in [
            ('listeners', "ss -ltn 2>/dev/null | grep -E ':8123|:80 ' | head -5 || netstat -ltn 2>/dev/null | grep 8123 | head -5"),
            ('hostCurl', "curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/api/onboarding 2>&1 || echo curl-failed"),
            ('hostCurlIface', "curl -s -m 10 -o /dev/null -w '%{http_code}' http://10.0.2.15/api/onboarding 2>&1 || echo curl-failed"),
            ('coreCurl', "docker exec homeassistant curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/api/onboarding 2>&1 || echo exec-failed"),
            ('firewall', "nft list ruleset 2>/dev/null | grep -c -E 'drop|reject' || iptables -S 2>/dev/null | grep -c -E 'DROP|REJECT'")]:
        try:
            _, out, err = guest.sh(script, check=False, timeout=60)
            view[name] = suite.redact((out or err).decode(errors='replace').strip())[:300]
        except Exception as error:
            view[name] = type(error).__name__
    return view


def guest_progress():
    """Sanitized view from inside the HAOS host: containers, Core state, Supervisor jobs."""
    view = {'qga': guest.ping()}
    if not view['qga']:
        return view
    try:
        _, out, _ = guest.sh("docker ps --format '{{.Names}}|{{.Status}}'", check=False, timeout=60)
        view['containers'] = [line.split('|')[0] + ':' + line.split('|')[1].split(' ')[0] for line in out.decode().split()
                              if '|' in line]
        _, out, _ = guest.sh('docker exec hassio_cli ha core info --raw-json 2>/dev/null', check=False, timeout=90)
        core = (json.loads(out or b'{}').get('data') or {})
        view['core'] = {k: core.get(k) for k in ('version', 'version_latest', 'state', 'image')}
        _, out, _ = guest.sh('docker exec hassio_cli ha jobs info --raw-json 2>/dev/null', check=False, timeout=90)
        jobs = (json.loads(out or b'{}').get('data') or {}).get('jobs') or []
        view['runningJobs'] = sorted({j.get('name') for j in jobs if not j.get('done')})[:10]
    except Exception as error:
        view['guestError'] = type(error).__name__
    return view


def diagnostics():
    facts = {'frontDoor': front_door(), 'guest': guest_progress(), 'inside': inside_view()}
    try:
        _, out, _ = guest.sh('docker logs --tail 50 hassio_supervisor 2>&1', check=False, timeout=60)
        facts['supervisorLogTail'] = [suite.redact(l, common.SECRETS)[:240] for l in out.decode(errors='replace').splitlines()[-50:]]
        _, out, _ = guest.sh('ip -4 -o addr show 2>&1; ip route 2>&1 | head -3; nmcli -t -f CONNECTIVITY general 2>&1', check=False, timeout=60)
        facts['network'] = out.decode(errors='replace').splitlines()[:12]
    except Exception as error:
        facts['guestLogError'] = type(error).__name__
    try:
        serial = (TMP / 'serial.log').read_text(errors='replace').splitlines()[-40:]
        facts['serialTail'] = [suite.redact(l, common.SECRETS)[:200] for l in serial]
    except Exception:
        pass
    return facts


def wait_core(timeout=2400):
    started = time.monotonic()
    wait_for(guest.ping, 900, code='QGA_NOT_RESPONDING')
    deadline, report, core_up_since = time.monotonic() + timeout, 0, None
    while time.monotonic() < deadline:
        door = front_door()
        # Only HA Core answers the onboarding step list (200, also once onboarded); the Supervisor landing page that
        # serves port 80 while Core is still being installed answers 401, which must not count as ready.
        if door.get('onboardingList') or door.get('apiRunning'):
            return round(time.monotonic() - started)
        if time.monotonic() - started >= report:
            progress = guest_progress()
            if core_up_since is None and 'homeassistant:Up' in progress.get('containers', []):
                core_up_since = time.monotonic()
            say('waiting_for_core', elapsed=round(time.monotonic() - started), frontDoor=door, guest=progress,
                inside=inside_view() if core_up_since else None)
            report += 60 if core_up_since else 120
        if core_up_since and time.monotonic() - core_up_since > 420:
            raise AssertionError('FRONT_DOOR_UNREACHABLE_WHILE_CORE_UP')
        time.sleep(10)
    raise AssertionError('HA_CORE_NOT_READY')


# ------------------------------------------------------------------ HA + Supervisor API
class HA:
    async def __aenter__(self):
        self.n = 0
        self.ws = await websockets.connect(BASE.replace('http', 'ws') + '/api/websocket', max_size=None, open_timeout=60)
        await self.ws.recv()
        await self.ws.send(json.dumps({'type': 'auth', 'access_token': AUTH['token']}))
        if json.loads(await self.ws.recv()).get('type') != 'auth_ok':
            raise AssertionError('HA_WS_AUTH_FAILED')
        return self

    async def __aexit__(self, *_):
        await self.ws.close()

    async def call(self, payload, timeout=60):
        self.n += 1
        await self.ws.send(json.dumps({'id': self.n, **payload}))
        async with asyncio.timeout(timeout):
            while True:
                reply = json.loads(await self.ws.recv())
                if reply.get('id') == self.n and reply.get('type') == 'result':
                    if reply.get('success') is not True:
                        error = reply.get('error') or {}
                        raise RuntimeError('HA_API ' + suite.redact(f"{error.get('code')} {error.get('message')}", common.SECRETS))
                    return reply.get('result')


async def sv(endpoint, method='get', data=None, timeout=120, retries=6):
    for attempt in range(retries):
        try:
            async with HA() as h:
                return await h.call({'type': 'supervisor/api', 'endpoint': endpoint, 'method': method, 'data': data or {},
                                     'timeout': timeout}, timeout=timeout + 20)
        except Exception:
            if attempt == retries - 1:
                raise
            await asyncio.sleep(10)


def onboard():
    password = common.remember_secret(secrets.token_urlsafe(18))
    created = http_json('POST', '/api/onboarding/users', {'client_id': CLIENT, 'name': 'QA Owner', 'username': 'qa',
                                                          'password': password, 'language': 'en'})
    token = http_json('POST', '/auth/token', {'grant_type': 'authorization_code', 'code': created['auth_code'],
                                              'client_id': CLIENT}, form=True)
    AUTH.update(password=password, token=common.remember_secret(token['access_token']),
                refresh=common.remember_secret(token['refresh_token']), expires=token['expires_in'], obtained=time.time())
    for step, body in [('core_config', {}), ('analytics', {}), ('integration', {'client_id': CLIENT, 'redirect_uri': CLIENT})]:
        http_json('POST', '/api/onboarding/' + step, body, token=AUTH['token'])

    async def long_lived():
        async with HA() as h:
            return await h.call({'type': 'auth/long_lived_access_token', 'client_name': 'agent-connect-realhost-qa', 'lifespan': 1})
    AUTH['token'] = common.remember_secret(asyncio.run(long_lived()))


async def wait_supervisor(timeout=1800):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            info = await sv('/supervisor/info', retries=1)
            jobs = await sv('/jobs/info', retries=1)
            busy = [j for j in (jobs or {}).get('jobs', []) if not j.get('done')]
            if info.get('version') and not busy:
                return info
        except Exception:
            pass
        await asyncio.sleep(10)
    raise AssertionError('SUPERVISOR_NOT_IDLE')


async def facts():
    supervisor = await sv('/supervisor/info')
    core, os_info, resolution = await sv('/core/info'), await sv('/os/info'), await sv('/resolution/info')
    host_info = await sv('/info')
    return {'supervisor': supervisor.get('version'), 'core': core.get('version'), 'os': os_info.get('version'),
            'arch': host_info.get('arch'), 'machine': host_info.get('machine'), 'supported': supervisor.get('supported'),
            'healthy': supervisor.get('healthy'), 'unsupported': resolution.get('unsupported'), 'unhealthy': resolution.get('unhealthy')}


async def addon_info():
    return await sv(f'/addons/{SLUG}/info')


async def wait_addon(version, want_state='started', timeout=3600):
    deadline = time.monotonic() + timeout
    info = {}
    while time.monotonic() < deadline:
        try:
            info = await addon_info()
            jobs = await sv('/jobs/info', retries=1)
            busy = any(not j.get('done') for j in (jobs or {}).get('jobs', []))
            if info.get('version') == version and info.get('state') == want_state and not busy:
                return info
        except Exception:
            pass
        await asyncio.sleep(10)
    raise AssertionError('ADDON_STATE_NOT_REACHED')


# ------------------------------------------------------------------ guest helpers
def container_name():
    _, out, _ = guest.sh("docker ps --format '{{.Names}}'")
    names = [n for n in out.decode().split() if n.endswith(SLUG)]
    assert len(names) == 1, 'ADDON_CONTAINER_NOT_FOUND'
    state['container'] = names[0]
    host.t.container = names[0]
    return names[0]


def container_facts():
    name = container_name()
    _, out, _ = guest.sh(f"docker inspect --format '{{{{.Image}}}}|{{{{.Config.Image}}}}|{{{{.State.Status}}}}|{{{{.RestartCount}}}}' {name}")
    image_id, config_image, status, restarts = out.decode().strip().split('|')
    _, digests, _ = guest.sh(f"docker image inspect --format '{{{{json .RepoDigests}}}}' {image_id}")
    return {'imageId': image_id, 'configImage': config_image, 'status': status, 'restartCount': int(restarts),
            'repoDigests': json.loads(digests.decode())}


def healthz():
    """The add-on's own watchdog endpoint (config.yaml: watchdog http://[HOST]:[PORT:1337]/healthz)."""
    out = host.remote(['node', '-e', 'fetch("http://127.0.0.1:1337/healthz").then(r=>console.log(r.status)).catch(()=>console.log(0))'],
                      allow_failure=True, timeout=60)
    return out.decode().strip() == '200'


def image_is(facts, identity):
    """HAOS Docker uses the containerd image store, where the image ID is the manifest digest, not the config digest.
    Accept either, and require the registry digest in RepoDigests when Docker records one."""
    ids = {identity['configDigest'], identity['manifestDigest'], identity['topDigest']}
    by_id = facts['imageId'] in ids
    by_repo = any(d.split('@', 1)[-1] in ids for d in facts.get('repoDigests') or [])
    return by_id or by_repo


def write_marker(path):
    value = uuid.uuid4().hex
    host.remote(['sh', '-c', 'mkdir -p "$(dirname "$1")" && cat > "$1"', '_', path], value.encode())
    return sha(value)


def read_marker(path):
    return sha(host.remote(['cat', path]))


class GuestDocker(suite.GuestDockerTransport):
    docker = '/usr/bin/docker'

    def remote(self, args, data=None, timeout=180, allow_failure=False):
        code, out, _ = self.guest.run([self.docker, 'exec', '-i', self.container, *args], stdin=data or b'', timeout=timeout)
        if code and not allow_failure:
            raise RuntimeError('REMOTE_QA_COMMAND_FAILED')
        return out


host = suite.Host(GuestDocker(guest, 'unset'), WS, NAME)


# ------------------------------------------------------------------ browser through HA
async def open_ingress(page):
    """Real HA login form, then the add-on's panel; returns the Ingress frame hosting the workbench."""
    await page.goto(BASE + '/', wait_until='domcontentloaded', timeout=90000)
    await page.wait_for_function("() => location.pathname.startsWith('/auth/')", timeout=90000)
    user = page.locator('input[autocomplete="username"], input[name="username"]')
    secret_field = page.locator('input[autocomplete="current-password"], input[name="password"], input[type="password"]')
    try:
        await user.first.wait_for(timeout=60000)
    except Exception:
        user = page.get_by_label('Username')
        secret_field = page.get_by_label('Password')
    await user.first.fill('qa')
    await secret_field.first.fill(AUTH['password'])
    await secret_field.first.press('Enter')
    await page.wait_for_function("() => !location.pathname.startsWith('/auth/')", timeout=90000)
    receipt['haLoginForm'] = 'real-login-form'
    for path in (f'/app/{SLUG}', f'/hassio/ingress/{SLUG}'):
        await page.goto(BASE + path, wait_until='domcontentloaded', timeout=90000)
        for _ in range(90):
            frame = next((f for f in page.frames if '/api/hassio_ingress/' in f.url), None)
            if frame:
                receipt['haPanelPath'] = path.replace(SLUG, '<slug>')
                return frame
            await asyncio.sleep(1)
    raise AssertionError('INGRESS_FRAME_NOT_FOUND')


# ------------------------------------------------------------------ gate
def persistence_actions():
    def restart_addon():
        before = container_facts()['imageId'], state['container']
        asyncio.run(sv(f'/addons/{SLUG}/restart', 'post', timeout=600))
        wait_for(healthz, 600, code='ADDON_NOT_HEALTHY_AFTER_RESTART')

    def stop_start():
        asyncio.run(sv(f'/addons/{SLUG}/stop', 'post', timeout=600))
        asyncio.run(sv(f'/addons/{SLUG}/start', 'post', timeout=600))
        wait_for(healthz, 600, code='ADDON_NOT_HEALTHY_AFTER_START')

    def disabled_restart():
        host.okay(host.cli('stop'))
        restart_addon()
        time.sleep(45)

    def enable():
        host.okay(host.cli('start'))

    def reboot():
        try:
            asyncio.run(sv('/host/reboot', 'post', timeout=120, retries=1))
        except Exception:
            pass                                    # the connection drops while the host goes down
        time.sleep(30)
        wait_core()
        asyncio.run(wait_addon(VERSION))
        container_name()
        wait_for(healthz, 900, code='ADDON_NOT_HEALTHY_AFTER_REBOOT')

    return [('supervisor_addon_restart_keeps_trust', restart_addon, True),
            ('supervisor_addon_stop_start_keeps_trust', stop_start, True),
            ('agent_connect_disabled_stays_disabled_across_addon_restart', disabled_restart, False),
            ('agent_connect_reenabled_same_identity', enable, True),
            ('haos_host_reboot_boot_auto_keeps_trust', reboot, True)]


async def gate():
    global SLUG
    stage = 'boot'
    try:
        receipt['runnerHost'] = common.host_facts()
        await asyncio.to_thread(prepare_and_boot)
        stage = 'core_first_start'
        seconds = await asyncio.to_thread(wait_core)
        await asyncio.to_thread(onboard)
        _, docker, _ = guest.sh('command -v docker')
        GuestDocker.docker = docker.decode().strip()
        assert GuestDocker.docker.startswith('/'), 'GUEST_DOCKER_NOT_FOUND'
        checks.add('ha_core_installed_and_onboarded_by_api', seconds=seconds)
        await wait_supervisor()
        receipt['haos'] = await facts()
        assert receipt['haos']['arch'] == 'amd64' and receipt['haos']['os'] == HAOS_VERSION, 'HAOS_FACTS_UNEXPECTED'
        checks.add('real_supervisor_ready', **{k: receipt['haos'][k] for k in ('supervisor', 'core', 'os', 'supported', 'healthy')})

        stage = 'add_store'
        await sv('/store/repositories', 'post', {'repository': STORE_URL}, timeout=600)
        await wait_supervisor()
        repositories = await sv('/store/repositories')
        repo = next((r for r in repositories if (r.get('source') or '').rstrip('/') == STORE_URL), None)
        assert repo, 'STORE_REPOSITORY_NOT_ADDED'
        catalog = await sv('/store/addons')
        addons = (catalog.get('addons') if isinstance(catalog, dict) else catalog) or []
        matches = [a for a in addons if a.get('slug', '').endswith('_' + STORE_ADDON)]
        entry = next((a for a in matches if a.get('repository') == repo.get('slug')), None) or (matches[0] if len(matches) == 1 else None)
        assert entry, 'STORE_ADDON_NOT_IN_CATALOG'
        SLUG = entry['slug']
        offered = await sv(f'/store/addons/{SLUG}')
        assert offered.get('version_latest') == VERSION, 'STORE_DOES_NOT_OFFER_0_1_18'
        assert offered.get('available') is True and offered.get('stage') == 'stable', 'STORE_ENTRY_NOT_STABLE_OR_AVAILABLE'
        checks.add('woow_store_added_and_offers_code_server', repository=repo.get('slug'), slug=SLUG, version=VERSION,
                   catalogStage=offered.get('stage'), arch=offered.get('arch'))

        stage = 'store_install'
        identity = common.ghcr_identity(IMAGE_REPO, VERSION, 'amd64')
        t0 = time.monotonic()
        await sv(f'/store/addons/{SLUG}/install', 'post', {'background': True}, timeout=600)
        installed = await wait_addon(VERSION, 'stopped')
        await sv(f'/addons/{SLUG}/options', 'post', {'options': {**installed['options'], 'timezone': 'Asia/Taipei'}})
        await sv(f'/addons/{SLUG}/start', 'post', timeout=900)
        info = await wait_addon(VERSION)
        container_name()
        await asyncio.to_thread(wait_for, healthz, 900, 5, 'STORE_ADDON_NOT_HEALTHY')
        facts_now = container_facts()
        assert image_is(facts_now, identity), 'STORE_IMAGE_IS_NOT_THE_RELEASE'
        checks.add('supervisor_installs_0_1_18_from_store', imageId=facts_now['imageId'], manifestDigest=identity['manifestDigest'],
                   seconds=round(time.monotonic() - t0), ingress=info.get('ingress'), boot=info.get('boot'),
                   watchdog=info.get('watchdog'))

        stage = 'bzip2'
        probe = host.remote(['sh', '-c', 'command -v bzip2 && d=$(mktemp -d) && echo ok > "$d/f" && tar -cjf "$d/f.tar.bz2" -C "$d" f '
                                         '&& rm "$d/f" && tar -xjf "$d/f.tar.bz2" -C "$d" && cat "$d/f" && rm -rf "$d"']).decode().split()
        assert len(probe) == 2 and probe[0].startswith('/') and probe[1] == 'ok', 'BZIP2_ROUND_TRIP_FAILED'
        checks.add('bzip2_round_trip_in_addon_container', bzip2=probe[0])

        stage = 'agent_connect'
        receipt['fixtureSha256'] = host.fixtures()
        host.okay(host.cli('configure', workspace=WS, hostName=NAME, target='paseo'))
        host.okay(host.cli('start'))
        runtime = host.runtime_identity()
        checks.add('agent_connect_runtime_ready', revision=runtime['managed'])

        stage = 'voice'
        await suite.voice_models_unpack(host, checks, 0)

        stage = 'core_suite'
        receipt['coreSuite'] = await suite.core_suite(host)
        stage = 'native_panel_ingress'
        receipt['nativePanel'] = await suite.native_panel(open_ingress, 'haos-ingress')
        stage = 'persistence'
        receipt['persistence'] = await suite.trust_persistence(host, persistence_actions())

        stage = 'final'
        suite.voice_models_kept(host, checks, 'after_restarts_and_reboot')
        assert image_is(container_facts(), identity), 'IMAGE_CHANGED'
        receipt['haosFinal'] = await facts()
        _, logs, _ = guest.sh(f"docker logs {state['container']} 2>&1 | tail -n 2000", check=False)
        receipt['addonLogErrorLines'] = sum(1 for line in logs.decode(errors='replace').splitlines() if re.search(r'\berror\b', line, re.I))
        parts = [receipt.get(k, {}) for k in ('coreSuite', 'nativePanel', 'persistence')]
        receipt['result'] = 'PASS' if checks.all_passed() and all(p.get('result') == 'PASS' for p in parts) else 'FAIL'
    except Exception as error:
        receipt.update(result='FAIL', failedStage=stage, **suite.failure(error, common.SECRETS))
        try:
            receipt['diagnostics'] = await asyncio.to_thread(diagnostics)
        except Exception:
            pass
        try:
            receipt['haosAtFailure'] = await facts()
        except Exception:
            pass
    finally:
        common.write_receipt(receipt['gate'], receipt)
    return 0 if receipt['result'] == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(asyncio.run(gate()))
