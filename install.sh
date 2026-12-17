#!/bin/sh
# POSIX entry point. Keep the implementation and its trust anchor in this file
# so piping the installer and copying it to an offline machine work identically.
set -eu
python=python3
if ! "$python" -I -c 'import plistlib, sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
    python=/usr/bin/python3
    "$python" -I -c 'import plistlib, sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null || { echo 'Agentweb installation needs Python 3.9 or newer with plistlib.' >&2; exit 1; }
fi
exec "$python" -I - "$@" <<'AGENTWEB_INSTALLER'
import argparse
import base64
import contextlib
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

KEY = b'''-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAnULdK1yX5g9fWs5caOr5mQ996XlUGcwO3WMChdENIWQ=
-----END PUBLIC KEY-----
'''
PAGES = 'https://snowfungo.github.io/agentweb-releases'
RELEASES = 'https://github.com/snowfungo/agentweb-releases'
VERSION = r'\d+\.\d+\.\d+(?:-[0-9a-zA-Z.-]+)?'
home = Path.home().resolve()
root = home / '.local/share/agentweb/binary'
current = root / 'current'
exe = current / 'agentweb'
record = root / 'install.json'
mac = sys.platform == 'darwin'
appdata = home / 'Library/Application Support' if mac else Path(os.getenv('XDG_DATA_HOME') or home / '.local/share')
source = Path(os.getenv('AGENTWEB_SERVICE_ROOT') or appdata / 'agentweb/service').resolve()
units = ('agentweb', 'agentweb-host')
domain = f'gui/{os.getuid()}'
files = [home / f'Library/LaunchAgents/io.{name}.plist' if mac else
         Path(os.getenv('XDG_CONFIG_HOME') or home / '.config') / f'systemd/user/{name}.service' for name in units]


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(*args, env=None, check=True, timeout=90):
    result = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                            env=env, timeout=timeout, cwd=home)
    if check and result.returncode:
        raise RuntimeError(f'{args[0]} failed: {result.stderr.strip() or result.stdout.strip()}')
    return result


def fetch(url, destination, limit, *, upstream=False):
    bundle = args.offline or (None if upstream else args.staged)
    if bundle:
        path = bundle / destination.name
        require(path.is_file() and path.stat().st_size <= limit, f'Missing or oversized local file: {path}')
        shutil.copyfile(path, destination)
    else:
        print('Downloading', url, flush=True)
        run('curl', '-q', '--proto', '=https', '--proto-redir', '=https', '-fsSL', '--max-filesize', str(limit),
            '--connect-timeout', '20', '--output', destination, url, timeout=1200)
    require(0 < destination.stat().st_size <= limit, f'Invalid size for {destination.name}')


def verify_signature(work, envelope):
    payload = base64.b64decode(envelope['payload'], validate=True)
    signature = base64.b64decode(envelope['signature'], validate=True)
    require(len(signature) == 64, 'Invalid manifest signature')
    key, data, sig = [work / name for name in ('key.pem', 'payload', 'signature')]
    key.write_bytes(KEY)
    data.write_bytes(payload)
    sig.write_bytes(signature)
    for openssl in (shutil.which('openssl'), '/opt/homebrew/opt/openssl@3/bin/openssl', '/usr/local/opt/openssl@3/bin/openssl'):
        if openssl and os.access(openssl, os.X_OK) and run(openssl, 'version').stdout.startswith('OpenSSL 3.'):
            result = run(openssl, 'pkeyutl', '-verify', '-pubin', '-inkey', key, '-rawin', '-in', data, '-sigfile', sig, check=False)
            break
    else:
        # Apple's system openssl is LibreSSL. CryptoKit accepts the raw 32-byte key.
        require(mac and shutil.which('swift'), 'Install OpenSSL 3 for Ed25519 verification')
        script = work / 'verify.swift'
        script.write_text('''import Foundation
import CryptoKit
let args = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[1])!)
let signature = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let payload = try Data(contentsOf: URL(fileURLWithPath: args[3]))
exit(key.isValidSignature(signature, for: payload) ? 0 : 1)
''')
        rawkey = base64.b64decode(KEY.splitlines()[1])[-32:]
        result = run('swift', script, base64.b64encode(rawkey).decode(), sig, data, check=False)
    require(result.returncode == 0, 'Ed25519 manifest verification failed')
    return json.loads(payload)


def matches_file(path, asset):
    if not path.is_file() or path.is_symlink() or path.stat().st_size != asset['size']:
        return False
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest() == asset['sha256']


def check_file(path, asset):
    require(matches_file(path, asset), f'Size or SHA-256 mismatch: {path.name}')


def stage(work, channel, mirror):
    arch = {'x86_64': 'x64', 'aarch64': 'arm64', 'arm64': 'arm64'}.get(platform.machine())
    require(arch and sys.platform in ('darwin', 'linux'), 'Supported platforms are macOS and Linux on x64 and arm64')
    target = f'{sys.platform}-{arch}'
    name = f'agentweb-{target}'
    archive = name + ('-lite' if args.lite else '') + '.tar.gz'
    runner = f'ompweb-omp-{target}'
    manifest = work / 'manifest.json'
    if mirror:
        endpoint = f'versions/{args.version}' if args.version else f'channels/{channel}'
        url = f'{mirror}/{endpoint}.json'
    elif args.version:
        url = f'{RELEASES}/releases/download/v{args.version}/manifest.json'
    elif channel == 'beta':
        url = f'{PAGES}/channels/beta.json'
    else:
        url = f'{RELEASES}/releases/latest/download/manifest.json'
    fetch(url, manifest, 1024 * 1024)
    release = verify_signature(work, json.loads(manifest.read_bytes()))
    version = release['version']
    require(re.fullmatch(VERSION, version) and release['channel'] == channel and (not args.version or args.version == version),
            'The signed version or channel does not match the request')
    assets = release['assets']
    require(runner in assets, f'No release for {target} in {version}')
    tag = assets[runner].get('runnerTag')
    if tag:
        require(tag == release['omp']['tag'] and re.fullmatch(r'v\d+\.\d+\.\d+-int\.\d{12}\.g[0-9a-f]+', tag), 'Invalid runner tag')
        archive = name + '.tar.gz'
    require(archive in assets, f'No archive {archive} in {version}')
    for filename in (archive, runner):
        require(0 < assets[filename]['size'] <= 512 * 1024 * 1024, f'Invalid asset size for {filename}')
    for filename in ([archive, runner] if args.lite and not tag else [archive]):
        fetch(f'{mirror or RELEASES}/releases/download/v{version}/{filename}', work / filename, assets[filename]['size'])
        check_file(work / filename, assets[filename])
    # Nothing from the archive is extracted or run until the signature and digest match.
    run('tar', '-xzf', work / archive, '-C', work)
    candidate = work / name
    binary, omp = candidate / 'agentweb', candidate / 'ompweb-omp'
    require((candidate / 'dist/index.html').is_file() and binary.is_file(), 'Incomplete release')
    if tag and not omp.exists():
        cached = Path(os.getenv('AGENTWEB_RUNNER_CACHE') or current / 'ompweb-omp')
        supplied = args.staged / runner if args.staged else None
        if args.offline:
            fetch('', work / runner, assets[runner]['size'])
        elif supplied and supplied.is_file():
            shutil.copyfile(supplied, work / runner)
        elif matches_file(cached, assets[runner]):
            shutil.copyfile(cached, work / runner)
        else:
            fetch(f'https://github.com/ompweb-dev/oh-my-pi/releases/download/{tag}/{runner}', work / runner, assets[runner]['size'], upstream=True)
        (work / runner).rename(omp)
    elif args.lite and not tag:
        (work / runner).rename(omp)
    check_file(omp, assets[runner])
    candidate.chmod(0o700)
    for path in (binary, omp):
        path.chmod(0o700)
    env = {**os.environ, 'PI_CODING_AGENT_DIR': str(work / 'scratch'), 'AGENTWEB_OMP_BIN': str(omp)}
    for key in ('AGENTWEB_PACKAGE_DIR', 'AGENTWEB_SERVICE_ROOT', 'AGENTWEB_PASSWORD', 'AGENTWEB_PASSWORD_HASH'):
        env.pop(key, None)
    require(run(binary, '--version', env=env).stdout.strip() == version, 'Wrong Agentweb version')
    info = json.loads(run(omp, '--runner-info', env=env).stdout)
    require(info['protocol'] == release['omp']['protocol'] and 'v' + info['omp'] == release['omp']['tag'], 'Wrong OMP runner')
    require('preflight ok:' in run(binary, 'preflight', env=env).stdout, 'Agentweb preflight failed')
    return candidate, version


def atomic_write(file, text):
    file.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=file.parent, delete=False) as fresh:
        fresh.write(text.encode())
    os.replace(fresh.name, file)


def systemctl(*commands):
    return run('systemctl', '--user', *commands).stdout.strip()


def job(index):
    if not mac:
        result = run('systemctl', '--user', 'show', units[index] + '.service', '-p', 'LoadState',
                     '-p', 'FragmentPath', '-p', 'MainPID', '-p', 'DropInPaths', check=False)
        props = dict(line.split('=', 1) for line in result.stdout.splitlines())
        require(not result.returncode or props.get('LoadState') == 'not-found', f'Could not inspect {units[index]}')
        require(not props.get('DropInPaths'), f'Refusing to change customized {units[index]}')
        return props.get('FragmentPath'), int(props.get('MainPID') or 0)
    result = run('launchctl', 'print', f'{domain}/io.{units[index]}', check=False)
    if result.returncode and 'could not find service' in result.stderr.lower():
        return None, 0
    match = re.search(r'^\s*path = (.+)$', result.stdout, re.M)
    require(match, f'Cannot inspect io.{units[index]}')
    pid = re.search(r'^\s*pid = (\d+)$', result.stdout, re.M)
    return match[1], int(pid[1]) if pid else 0


def definitions(web, host):
    result = []
    for name, config, arg in zip(units, (web, host), ('--no-open', 'host')):
        env = {'HOME': str(home), 'PATH': f'{home}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', **config}
        if mac:
            logs = home / 'Library/Logs/agentweb'
            logs.mkdir(parents=True, exist_ok=True)
            result.append(plistlib.dumps(dict(Label='io.' + name, ProgramArguments=[str(exe), arg],
                WorkingDirectory=str(home), EnvironmentVariables=env, RunAtLoad=True, KeepAlive=True,
                ThrottleInterval=5, StandardOutPath=str(logs / (name + '.log')),
                StandardErrorPath=str(logs / (name + '.err.log')))).decode())
        else:
            def escape(value):
                require(not re.search(r'[\r\n\0]', value), 'Invalid service setting')
                return value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')
            command = escape(str(exe)).replace('$', '$$')
            lines = ['[Unit]', f'Description={name}', 'StartLimitIntervalSec=0', '[Service]', 'WorkingDirectory=%h',
                     f'ExecStart="{command}" {arg}', 'Restart=always', 'RestartSec=5']
            for key, value in env.items():
                if key in ('AGENTWEB_PASSWORD_HASH', 'AGENTWEB_TRUSTED_HEADER_SHA256'):
                    continue
                lines.append(f'Environment="{key}={escape(value)}"')
            if name == 'agentweb':
                lines.append('EnvironmentFile=%h/.local/share/agentweb/binary/auth.env')
            result.append('\n'.join(lines + ['[Install]', 'WantedBy=default.target', '']))
    return result


def check_registrations(old):
    if mac:
        run('launchctl', 'print', domain)
    else:
        systemctl('show-environment')
    for i, file in enumerate(files):
        path, pid = job(i)
        require(not file.is_symlink(), f'Refusing to overwrite a symlink: {file}')
        if old:
            require(path == str(file) and pid and file.read_text() == old['definitions'][i],
                    f'{units[i]} stopped or changed. Start the original services before switching.')
        else:
            require(not path and not file.exists(), 'Existing service detected. See the migration guide for --migrate-source.')


def stop():
    if mac:
        for i, name in enumerate(units):
            if job(i)[0]:
                run('launchctl', 'bootout', f'{domain}/io.{name}')
    else:
        systemctl('stop', *units)


def start(state):
    if not mac and not state.get('source'):
        auth = ''
        for name in ('AGENTWEB_PASSWORD_HASH', 'AGENTWEB_TRUSTED_HEADER_SHA256'):
            value = state['web'].get(name)
            if value:
                require(re.fullmatch(r'[a-zA-Z0-9$_=+./:-]+', value), 'Invalid authentication setting')
                auth += f'{name}={value}\n'
        atomic_write(root / 'auth.env', auth)
    for file, contents in zip(files, state['definitions']):
        atomic_write(file, contents)
    if mac:
        for file in reversed(files):
            run('launchctl', 'bootstrap', domain, file)
    else:
        systemctl('daemon-reload')
        systemctl('enable', '--now', *units)


def remove():
    if not mac:
        systemctl('disable', *units)
    for file in files:
        file.unlink(missing_ok=True)
    if not mac:
        systemctl('daemon-reload')


def control(binary, state, action='status', *, wait=False):
    env = {**os.environ, 'PI_CODING_AGENT_DIR': state['host']['PI_CODING_AGENT_DIR']}
    options = ('--wait', '--timeout', '30m') if wait else ()
    result = run(binary, 'host', action, *options, env=env, check=False, timeout=1830 if wait else 15)
    if action == 'status' and result.returncode and re.search(r'\b(ENOENT|ECONNREFUSED)\b', result.stderr):
        return None
    require(not result.returncode, result.stderr.strip() or 'Host control failed')
    return json.loads(result.stdout)


def owns(state, status):
    if not status or job(1)[1] != status['pid']:
        return False
    if state.get('source'):
        return status['entrypoint'] == state['source']
    return status['executable'] == str(exe)


def drain(binary, state, *, wait=False):
    status = control(binary, state)
    require(owns(state, status) and not status['drained'] and not status.get('draining'), 'Host is unavailable, in maintenance or managed elsewhere')
    result = control(binary, state, 'drain', wait=wait)
    require(result['drained'] and result['pid'] == status['pid'] and owns(state, result), 'Host changed during drain')


def healthy(probe, state, version=None):
    endpoint = urlsplit(state['url'])
    for _ in range(75):
        conn = http.client.HTTPConnection(endpoint.hostname, endpoint.port, timeout=2)
        try:
            conn.request('GET', '/login')
            if conn.getresponse().status in (200, 307):
                status = control(probe, state)
                if (owns(state, status) and job(0)[1] and status.get('ompVersion') and not status['drained']
                        and state['url'] in status.get('linkedServers', []) and (not version or status['version'] == version)):
                    return
        except (OSError, RuntimeError, http.client.HTTPException):
            pass
        finally:
            conn.close()
        time.sleep(1)
    raise RuntimeError('Web or Host did not become healthy')


def source_state():
    installed = json.loads((source / 'current.json').read_bytes())
    command = installed['release']['command']
    require(Path(command).is_file() and Path(command).is_relative_to(source) and command.endswith('/bin/omp-web.js'),
            'Source installation does not match the repository service manager')
    config = installed['config']
    contents = [path.read_text() for path in files]
    for i, text in enumerate(contents):
        if mac:
            argv = plistlib.loads(text.encode())['ProgramArguments']
            matches = argv[1:] == ([command, 'host'] if i else [command])
        else:
            quoted = command.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')
            if re.search(r'\s', command):
                quoted = '"' + quoted + '"'
            matches = 'ExecStart=' + quoted + (' host' if i else '') in text.splitlines()
        require(matches, 'Source service registration does not match its recorded command')
    return {**config, 'definitions': contents, 'source': command, 'sourceRoot': str(source)}


def target_state(old, channel, mirror):
    if old:
        common = {k: v for k, v in old['host'].items() if k in ('PI_CODING_AGENT_DIR', 'PI_CONFIG_DIR', 'XDG_DATA_HOME', 'AGENTWEB_DISABLE_AUTOUPDATE')}
        web = {k: v for k, v in old['web'].items() if k in ('AGENTWEB_HOSTNAME', 'PORT', 'AGENTWEB_PASSWORD_HASH', 'AGENTWEB_TRUSTED_HEADER_SHA256')}
        require(not old['host'].get('AGENTWEB_OMP_BIN'), 'Remove the custom runner override before migration')
        require(args.port is None or str(args.port) == web['PORT'], 'Existing service port must be retained')
        url = old['url']
    else:
        require(not os.getenv('AGENTWEB_PASSWORD'), 'Use AGENTWEB_PASSWORD_HASH instead of a plaintext password')
        port = args.port if args.port is not None else int(os.getenv('PORT', '30277'))
        require(0 < port < 65536, 'Invalid port')
        common = {k: os.environ[k] for k in ('PI_CONFIG_DIR', 'XDG_DATA_HOME', 'AGENTWEB_DISABLE_AUTOUPDATE') if os.getenv(k)}
        agent = Path(os.getenv('PI_CODING_AGENT_DIR') or home / os.getenv('PI_CONFIG_DIR', '.omp') / 'agent')
        common['PI_CODING_AGENT_DIR'] = str(agent.expanduser().resolve())
        web = {k: os.environ[k] for k in ('AGENTWEB_PASSWORD_HASH', 'AGENTWEB_TRUSTED_HEADER_SHA256') if os.getenv(k)}
        web.update(AGENTWEB_HOSTNAME='127.0.0.1', PORT=str(port))
        url = f'http://127.0.0.1:{port}'
    common.update(AGENTWEB_UPDATE_CHANNEL=channel)
    if mirror:
        common['AGENTWEB_UPDATE_MIRROR'] = mirror
    if args.offline or os.getenv('AGENTWEB_DISABLE_AUTOUPDATE') is not None:
        common['AGENTWEB_DISABLE_AUTOUPDATE'] = '1' if args.offline else os.environ['AGENTWEB_DISABLE_AUTOUPDATE']
    web.update(common)
    return dict(web=web, host=common, url=url, definitions=definitions(web, common))


def switch(old, new, candidate, version):
    # Keep rollback material outside current. The in-app updater replaces that whole tree.
    probe = candidate / 'agentweb' if candidate else exe
    check_registrations(old)
    if old:
        drain(probe, old, wait=args.wait)
        if args.wait:
            check_registrations(old)
    else:
        require(not control(probe, new), 'Stop the existing Host before installing')
    backup = root / 'previous'
    moved = activated = started = False
    try:
        if old:
            stop()
        endpoint = urlsplit(new['url'] if new else old['url'])
        for _ in range(30):
            if not control(probe, old or new):
                try:
                    with socket.create_server((endpoint.hostname, endpoint.port), family=socket.AF_INET6 if ':' in endpoint.hostname else socket.AF_INET):
                        break
                except OSError:
                    pass
            time.sleep(1)
        else:
            raise RuntimeError('Host or Web port still in use')
        if candidate:
            if current.exists():
                displaced = Path(tempfile.mkdtemp(dir=root, prefix='retired-')) / 'release'
                current.rename(displaced)
                moved = True
            candidate.rename(current)
            activated = True
        started = True
        if new:
            start(new)
            healthy(exe, new, version)
        else:
            remove()
        if args.rollback and (not new or new.get('source')):
            retired = Path(tempfile.mkdtemp(dir=root, prefix='retired-'))
            current.rename(retired / 'release')
            try:
                record.rename(retired / 'install.json')
            except OSError:
                (retired / 'release').rename(current)
                raise
        else:
            if moved:
                if backup.exists():
                    shutil.rmtree(backup)
                directory = displaced.parent
                displaced.rename(backup)
                displaced = backup
                directory.rmdir()
            atomic_write(record, json.dumps({'active': new, 'previous': old}))
    except BaseException:
        print('Activation failed. Restoring previous services.', file=sys.stderr)
        if started:
            if new:
                status = control(exe, new)
                if status and owns(new, status) and not status['drained']:
                    drain(exe, new)
                stop()
            if not old:
                remove()
        if activated:
            current.rename(candidate)
        if moved:
            displaced.rename(current)
        if old:
            if not started:
                stop()
            start(old)
            healthy(current / 'agentweb' if not old.get('source') else probe, old)
        raise


def main():
    require(sys.version_info >= (3, 9), 'Python 3.9 or later is required')
    require(not args.version or re.fullmatch(VERSION, args.version), 'Use --version without the v prefix')
    require(not args.wait or not args.no_service, '--wait requires managed services')
    require(not args.rollback or not any((args.version, args.offline, args.staged, args.channel, args.mirror, args.lite, args.port, args.wait)),
            '--rollback takes no other options')
    os.umask(0o077)
    root.mkdir(parents=True, exist_ok=True)
    require(not root.is_symlink() and root.stat().st_uid == os.getuid() and root.stat().st_mode & 0o077 == 0,
            f'Expected a private directory owned by this user: {root}')
    with (root / 'install.lock').open('a') as lock, contextlib.ExitStack() as stack:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        saved = json.loads(record.read_bytes()) if record.exists() else {}
        old = saved.get('active')
        require(not current.is_symlink() and bool(old) == current.exists(), f'Unrecognized installation at {current}')
        require(not args.rollback or old, 'No managed installation to roll back')
        require(not old or not (args.migrate_source or args.no_service), 'This installation is already managed')
        previous = saved.get('previous')
        if args.migrate_source or (args.rollback and previous and previous.get('source')):
            manager = source if args.migrate_source else Path(previous['sourceRoot'])
            require((manager / 'current.json').exists(), 'No managed source installation found. See the migration guide.')
            guard = manager / 'operation.lock'
            guard.mkdir()
            stack.callback(guard.rmdir)
            owner = guard / f'owner-{os.getpid()}.json'
            owner.write_text(json.dumps({'pid': os.getpid()}))
            stack.callback(owner.unlink)
            require(not (manager / 'transaction.json').exists(), 'Recover the source installation first')
            if args.migrate_source:
                old = source_state()
            else:
                require(Path(previous['source']).is_file() and json.loads((manager / 'current.json').read_bytes())['release']['command'] == previous['source'],
                        'The original source installation has changed')
        if args.rollback:
            candidate = root / 'previous' if previous and not previous.get('source') else None
            if candidate:
                require((candidate / 'agentweb').is_file(), 'Previous binary is missing')
            switch(old, previous, candidate, None)
            if not previous or previous.get('source'):
                (root / 'auth.env').unlink(missing_ok=True)
            print('Previous installation restored.' if previous else 'Services removed. User data retained.')
            return
        defaults = old['host'] if old else {}
        channel = args.channel or os.getenv('AGENTWEB_UPDATE_CHANNEL') or defaults.get('AGENTWEB_UPDATE_CHANNEL', 'stable')
        mirror = (args.mirror if args.mirror is not None else os.getenv('AGENTWEB_UPDATE_MIRROR', defaults.get('AGENTWEB_UPDATE_MIRROR', ''))).rstrip('/')
        require(channel in ('stable', 'beta'), 'Invalid update channel')
        require(not mirror or re.fullmatch(r'https://[a-zA-Z0-9.:-]+(?:/[a-zA-Z0-9._~/-]*)?', mirror), 'Use an HTTPS mirror without credentials, query or fragment')
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            candidate, version = stage(Path(tmp), channel, mirror)
            if args.no_service:
                candidate.rename(current)
                print(f'Agentweb {version} installed at {exe}')
                return
            new = target_state(old, channel, mirror)
            switch(old, new, candidate, version)
            print(f'Agentweb {version} running at {new["url"]}\nBinary: {exe}')


parser = argparse.ArgumentParser(prog='install.sh', allow_abbrev=False)
parser.add_argument('--channel', choices=('stable', 'beta'))
parser.add_argument('--version')
parser.add_argument('--mirror')
parser.add_argument('--port', type=int)
local_files = parser.add_mutually_exclusive_group()
local_files.add_argument('--offline', type=Path, metavar='DIR', help='Install local files and disable online updates')
local_files.add_argument('--staged', type=Path, metavar='DIR', help='Install local files and preserve online update settings')
parser.add_argument('--lite', action='store_true')
parser.add_argument('--wait', action='store_true', help='Wait up to 30 minutes for the managed Host to drain before switching')
mode = parser.add_mutually_exclusive_group()
mode.add_argument('--no-service', action='store_true')
mode.add_argument('--migrate-source', action='store_true')
mode.add_argument('--rollback', action='store_true')
args = parser.parse_args()
try:
    main()
except Exception as error:
    sys.exit(f'Agentweb installation failed: {error}')
AGENTWEB_INSTALLER
