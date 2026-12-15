"""Use real Git and pi-code in a synthetic container filesystem, without starting services."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / 'rootfs/usr/local/bin'


def run(*cmd, env):
    return subprocess.check_output(cmd, cwd=work, text=True, env=env, stderr=subprocess.PIPE).strip()


def start(name='', email='', system=None, *, failure=False, temp=None):
    script = (BIN / 'woow-code-server-entry').read_text()
    startup = script[script.index('# Keep the read-only'):script.index('/usr/local/bin/pi-seed')]
    startup = startup.replace('/tmp/', f'{temp or work}/').replace('/usr/local/bin/', f'{BIN}/')
    env = dict(clean, CODE_SERVER_GIT_USER_NAME=name, CODE_SERVER_GIT_USER_EMAIL=email)
    if system is not None:
        env['GIT_CONFIG_SYSTEM'] = system
    result = subprocess.run(['sh', '-eu', '-c', startup + 'printenv GIT_CONFIG_SYSTEM || :'],
                            env=env, cwd=work, capture_output=True, text=True, check=True)
    if failure:
        assert 'Git author defaults unavailable' in result.stderr
        assert name not in result.stderr and not result.stdout
    return result.stdout.strip()


def settings(name='', email=''):
    path = start(name, email)
    if not path:
        return base
    layer = Path(path)
    assert layer.parent in (work, work / 'run')
    assert layer.stat().st_mode & 0o077 == 0
    # Redirect only the read-only system include to this test's synthetic mount.
    config = layer.read_text()
    assert config.count('path = /etc/gitconfig') == 1
    layer.write_text(config.replace('/etc/gitconfig', str(mount)))
    return dict(base, GIT_CONFIG_SYSTEM=path)


def check(env, name, email, *, committer=None):
    for command in (['git'], ['sh', str(BIN / 'pi-code')]):
        for key in ('AUTHOR', 'COMMITTER'):
            who = committer if key == 'COMMITTER' and committer else name
            identity = run(*command, 'var', f'GIT_{key}_IDENT', env=env)
            assert identity.startswith(f'{who} <{email}> '), (key, identity)


with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    home = work / 'home'
    home.mkdir()
    (work / 'pi/home').mkdir(parents=True)
    # pi-code still performs its real HOME switch. Its final command probes Git.
    (work / 'pi-acp').write_text('#!/bin/sh\ntest "$HOME" = "$PI_AGENT_DATA_DIR/home" || exit 2\nexec git "$@"\n')
    (work / 'pi-acp').chmod(0o700)
    mount = work / 'mounted.gitconfig'
    original = '[user]\n name = Original\n email = old@example.test\n[demo]\n keep = yes\n'
    mount.write_text(original)
    mount.chmod(0o400)
    clean = dict(HOME=str(home), PATH=f'{work}:/usr/bin:/bin', LANG='C.UTF-8',
                 PI_AGENT_DATA_DIR=str(work / 'pi'))
    base = dict(clean, GIT_CONFIG_SYSTEM=str(mount))
    assert start() == ''
    # An existing env file can bypass page checks. Neither failure may abort set -eu.
    assert start('A\u200bB', failure=True) == ''
    assert start('Valid Author', temp=work / 'missing', failure=True) == ''
    assert not list(work.glob('woow-code-server.gitconfig.*'))
    run('git', 'init', '-q', env=base)
    check(base, 'Original', 'old@example.test')
    check(settings("陳 O'Neil"), "陳 O'Neil", 'old@example.test')
    check(settings('', 'new@example.test'), 'Original', 'new@example.test')
    both = settings('New Name', 'new+dev@example.test')
    check(both, 'New Name', 'new+dev@example.test')
    other = settings('Second', 'second@example.test')
    assert both['GIT_CONFIG_SYSTEM'] != other['GIT_CONFIG_SYSTEM']
    check(other, 'Second', 'second@example.test')
    check(both, 'New Name', 'new+dev@example.test')
    assert run('git', 'config', '--get', 'demo.keep', env=both) == 'yes'
    check(dict(both, GIT_AUTHOR_NAME='Custom'), 'Custom', 'new+dev@example.test', committer='New Name')
    override = work / 'override.gitconfig'
    override.write_text('[user]\n email = custom@example.test\n')
    check(dict(both, GIT_CONFIG_GLOBAL=str(override)), 'New Name', 'custom@example.test')
    global_file = home / '.gitconfig'
    personal = '[user]\n name = Personal\n'
    global_file.write_text(personal)
    check(both, 'Personal', 'new+dev@example.test')
    run('git', 'config', '--local', 'user.name', 'Project', env=both)
    check(both, 'Project', 'new+dev@example.test')
    run('git', 'config', '--local', '--unset', 'user.name', env=both)
    assert global_file.read_text() == personal
    global_file.unlink()
    assert start() == ''
    check(base, 'Original', 'old@example.test')
    assert start('Ignored', 'ignored@example.test', str(mount)) == str(mount)
    assert mount.read_text() == original
    assert not list(home.iterdir())
    for name, email in [('fake\n[user]', ''), ('bad<name>', ''), ('x' * 101, ''), ('', 'bad')]:
        proc = subprocess.run(['/usr/bin/python3', '-I', '-B', BIN / 'woow-git-defaults.py', name, email],
                              env=base, capture_output=True)
        assert proc.returncode and not proc.stdout
print('Git identity OK: terminal + Pi, partial fields, overrides, clear, invalid input')
