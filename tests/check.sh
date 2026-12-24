#!/usr/bin/env bash
# tests/check.sh                              static checks of every egg
# tests/check.sh --run <egg> [VAR=VALUE ...]  install, boot, stop and boot again in docker
#
# Run options (environment): IMAGE=<docker image>  KEEP=1 (reuse the server dir, no install)
#   NETWORK=none  ENTRY=eval (entrypoint that evals the parsed command)  STARTS=2  TIMEOUT=600
#   RESTORE=1 (one more start without the files .pteroignore keeps out of backups; off for rust)
#   LIMIT=2048 (SERVER_MEMORY, 0 = unlimited)  CMD=<startup command>  STOP_TIMEOUT=120
#   MEMORY=2g and CPUS=2 (container limits)  RUN_DIR=.work/run (where the server folders go)
#   --run rust first checks the launcher against a stub server (STUB_ONLY=1 stops there); the real
#   install and boot after it download the whole game and run it with MEMORY=6g.
# A start passes only if it reaches "done", exits after the egg's stop without being killed,
# and logs no "Update failed".
# The run part needs PyYAML and docker, uses one memory-limited container at a time and writes under .work/.
cd "$(dirname "$0")/.." || exit 1
exec python3 - "$@" <<'PY'
import glob, io, os, re, shutil, subprocess, sys, tarfile, tempfile, threading, time, zipfile
import yaml

JAVA = ['fabric', 'forge', 'minecraft-java', 'neoforge', 'quilt', 'velocity', 'vialimbo', 'youer']
LAUNCHED = JAVA + ['generic-java', 'python', 'rust']
TAIL = 'if [[ "${1:-}" == java ]]; then'
BUILT_IN = {'SERVER_IP', 'SERVER_PORT', 'SERVER_MEMORY', 'server.build.default.port'}
STOP = {'rust': ('command', 'quit'), 'velocity': ('command', 'end'), 'generic-java': ('signal', 'SIGINT'), 'python': ('signal', 'SIGINT')}
# Rule names the panel's rule-validator knows; it silently drops a variable with any other on import.
RUN_DIR = os.environ.get('RUN_DIR', '.work/run')
RULES = set("""accepted accepted_if alpha alpha_dash alpha_num ascii between boolean confirmed date date_format declined
declined_if different digits digits_between doesnt_start_with doesnt_end_with ends_with exclude exclude_if exclude_unless
exclude_with exclude_without gt gte hex_color in integer int ip ipv4 ipv6 json lt lte lowercase mac_address max max_digits
min min_digits multiple_of not_in not_regex nullable numeric num regex required required_if required_if_accepted
required_if_declined same size starts_with string str timezone uppercase url uuid""".split())
eggs = {os.path.dirname(f): yaml.safe_load(open(f)) for f in sorted(glob.glob('*/egg.yaml'))}
# Per egg: files a backup must keep, and files it must leave out.
WORLD = ['world/level.dat', 'world/region/r.0.0.mca', 'server.properties', 'ops.json', '.egg-version', 'bluemap/web/assets/icon.png']
PLUGINS = ['plugins/Shop.jar', 'plugins/Shop/config.yml', 'plugins/Shop/data.db', 'plugins/BlueMap/web/assets/icon.png']
MODS = ['mods/a.jar', 'config/a.toml']
JUNK = ['logs/latest.log', 'crash-reports/a.txt', '.egg/jq-1.8.2-amd64', 'a.hprof']
TILES = ['bluemap/web/maps/world/tiles/a.prbm', 'dynmap/web/tiles/world/a.png']
BACKUP = {
    'minecraft-java': (WORLD + PLUGINS + ['server.jar'], JUNK + TILES + ['libraries/a.jar', 'versions/1/a.jar', 'plugins/Shop/logs/a.txt']),
    'youer': (WORLD + PLUGINS + MODS + ['youer.jar', 'libraries/a.jar'], JUNK + TILES + ['plugins/Shop/logs/a.txt']),
    'fabric': (WORLD + MODS + ['fabric-server.jar'], JUNK + TILES + ['libraries/a.jar', '.fabric/server/a.jar']),
    'forge': (WORLD + MODS + ['libraries/a.jar', 'unix_args.txt'], JUNK + TILES),
    'neoforge': (WORLD + MODS + ['libraries/a.jar', 'unix_args.txt'], JUNK + TILES),
    'quilt': (WORLD + MODS + ['libraries/a.jar', 'quilt-server-launch.jar', 'server.jar'], JUNK + TILES),
    'velocity': (['velocity.toml', 'forwarding.secret', 'velocity.jar', '.egg-version'] + PLUGINS[:3], JUNK + ['plugins/Shop/logs/a.txt']),
    'vialimbo': (['server.properties', 'limbo.jar', 'plugins/ViaLimbo.jar', 'spawn.schem', '.egg-version'], JUNK),
    'generic-java': (['server.jar', 'config.yml', 'data/a.db'], JUNK),
    'python': (['app.py', 'requirements.txt', '.git/config', 'data/a.db', 'cogs/a.pyc', '.config/app/a.json',
                '.local/share/Red-DiscordBot/data/bot/core/settings.json'],
               ['.egg/a', 'a.log', 'cogs/__pycache__/a.cpython-313.pyc', '.local/lib/python3.13/site-packages/a.py', '.local/bin/pip']),
    'rust': (['carbon/plugins/a.cs', 'carbon/data/a.json', 'oxide/plugins/a.cs', 'oxide/data/a.json', 'oxide/.oxide/Oxide.Ext.Own.dll',
              'HarmonyMods/a.dll', 'server/rust/proceduralmap.1000.1.291.sav', 'server/rust/player.blueprints.5.db',
              'server/rust/cfg/server.cfg', 'RustDedicated_Data/Managed/Oxide.Ext.Own.dll'],
             ['RustDedicated', 'Bundles/a.bundle', 'data/content/a', 'bin/linux-x64/RustDedicated', 'preload/Carbon.Ferrite.dll',
              'RustDedicated_Data/Managed/Assembly-CSharp.dll', 'RustDedicated_Data/Plugins/x86_64/a.so', 'libdoorstop.so',
              'steamapps/appmanifest_258550.acf', 'steamcmd/steamcmd.sh', '.egg-version', '.egg/steamcmd.log', 'logs/a.log',
              'server/rust/a.navmesh']),
}


def launcher(d):
    return d['config']['files']['.egg/start.sh']['replace'][0]['replace_with']


def bash_ok(script):
    return subprocess.run(['bash', '-n'], input=script, text=True, capture_output=True).returncode == 0


def static():
    bad = []

    def check(ok, msg):
        if not ok:
            bad.append(msg)

    check(len(eggs) == 11, f'expected 11 eggs, found {len(eggs)}')
    uuids = [d['uuid'] for d in eggs.values()]
    check(len(set(uuids)) == len(uuids), 'duplicate uuid')
    for name, d in eggs.items():
        vs = d['variables']
        envs = {v['env_variable'] for v in vs}
        check(len(envs) == len(vs), f'{name}: duplicate env_variable')
        check([v['order'] for v in vs] == list(range(1, len(vs) + 1)), f'{name}: orders not contiguous from 1')
        for v in vs:
            env = v['env_variable']
            for field in ('name', 'description'):
                check(v.get(field) and v.get(field + '_translations', {}).get('uk'), f'{name}: {env} lacks {field} or its uk translation')
            check('change-me' not in str(v['default_value']), f'{name}: {env} has a change-me default')
            for rule in v['rules']:
                check(rule.split(':')[0] in RULES, f'{name}: {env} has an unknown rule {rule}')
        stop = (d['config']['stop']['type'], d['config']['stop']['value'])
        check(stop == STOP.get(name, ('command', 'stop')), f'{name}: unexpected stop {stop}')
        used = []
        for c in d['startup_commands'].values():
            used += re.findall(r'\{\{\s*(.*?)\s*\}\}', c)
        for f in d['config']['files'].values():
            for r in f['replace']:
                used += re.findall(r'\{\{\s*(.*?)\s*\}\}', str(r['replace_with']))
        for u in used:
            check(u in BUILT_IN or u.removeprefix('env.') in envs, f'{name}: {{{{{u}}}}} has no variable')
        check(bash_ok(d['scripts']['installation']['content']), f'{name}: install script does not parse')
        for c in d['startup_commands'].values():
            check(not re.search(r'''["'`$;|&<>]''', c), f'{name}: command has quotes or shell characters')
        if name in JAVA + ['generic-java']:
            # The panel offers the first image for a new server, and the default versions need the newest Java.
            javas = [int(image.rsplit('_', 1)[1]) for image in d['docker_images'].values()]
            check(javas == sorted(javas, reverse=True), f'{name}: the newest Java image is not the first')
        if name in LAUNCHED:
            check(next(iter(d['config']['files']), None) == '.egg/start.sh', f'{name}: launcher is not the first config file')
            check(bash_ok(launcher(d)), f'{name}: launcher does not parse')
            check('{{' not in launcher(d), f'{name}: launcher contains {{{{')
            # Whatever is in the file, Wings has to leave only the launcher and blank lines.
            conf = d['config']['files']['.egg/start.sh']['replace']
            lines = lambda s: [l for l in s.split('\n') if l]
            text = ''
            for _ in range(5):
                text = apply_plain(text, conf, {})
            check(lines(text) == lines(launcher(d)), f'{name}: repeated updates change the launcher')
            for own in ('rm -rf ~\n', '#!/bin/sh\nrm -rf ~\n', 'evil\n#!/bin/bash -x\nevil\n'):
                check(lines(apply_plain(own, conf, {})) == lines(launcher(d)), f'{name}: a user file survives the update')

    strip = lambda s: re.sub(r'\n*# >>> server type\n.*?# <<< server type\n', '\n', s, flags=re.S)
    shared = {strip(launcher(eggs[n])) for n in JAVA}
    check(len(shared) == 1, 'the shared part of the Java launchers differs')
    check(len({s[s.index(TAIL):] for s in (launcher(eggs[n]) for n in JAVA + ['generic-java'])}) == 1, 'the Java argument block differs')
    head = lambda n: launcher(eggs[n]).split('log() {')[0]
    check(len({head(n) for n in LAUNCHED}) == 1, 'the launcher header differs')
    jq = {m.group(0) for n in JAVA if (m := re.search(r'^install_jq\(\) \{.*?^\}', launcher(eggs[n]), re.M | re.S))}
    check(len(jq) == 1, 'install_jq differs between eggs')

    # The starting .pteroignore: what only the owner has stays in backups, what the server gets again does not.
    for name, d in eggs.items():
        rules = re.search(r"\[\[ -e \.pteroignore \|\| -L \.pteroignore \]\] \|\| cat > \.pteroignore <<'END'\n(.*?\n)END\n", launcher(d), re.S)
        check(rules, f'{name}: the launcher does not write .pteroignore only when there is none')
        kept, dropped = BACKUP[name]
        with tempfile.TemporaryDirectory() as server:
            for path in kept + dropped + ['.pteroignore']:
                os.makedirs(os.path.dirname(f'{server}/{path}'), exist_ok=True)
                open(f'{server}/{path}', 'w').write(rules.group(1) if rules and path == '.pteroignore' else 'x')
            out = set(left_out(server))
        check(not out & set(kept), f'{name}: backups would lose {sorted(out & set(kept))}')
        check(set(dropped) <= out, f'{name}: backups would still hold {sorted(set(dropped) - out)}')

    for msg in bad:
        print('FAIL', msg)
    print(f'static: {len(eggs)} eggs, {len(bad)} failure(s)')
    return not bad


# ---- run part -------------------------------------------------------------

def substitute(value, env):
    def look(m):
        key = m.group(1).strip()
        if key == 'server.build.default.port':
            return env['SERVER_PORT']
        return env.get(key.removeprefix('env.'), '')
    return re.sub(r'\{\{(.*?)\}\}', look, str(value))


def apply_plain(content, replace, env):
    """Port of Wings' parser/plain.rs (without if_value, which no egg here uses)."""
    values = [substitute(r['replace_with'], env) for r in replace]
    out, found = [], set()
    lines = content.split('\n')
    if lines and lines[-1] == '':
        lines.pop()
    for line in lines:
        line = line.removesuffix('\r')
        for r, v in zip(replace, values):
            if line.startswith(r['match']):
                found.add(r['match'])
                out.append(v if r['update_existing'] else line)
                break
        else:
            out.append(line)
    out += [v for r, v in zip(replace, values) if r['match'] not in found and r['insert_new']]
    return ''.join(x + '\n' for x in out)


def apply_config(d, server, env):
    for path, conf in d['config']['files'].items():
        full = os.path.join(server, path)
        if conf['parser'] not in ('file', 'properties') or not (conf['create_new'] or os.path.exists(full)):
            continue  # shortcut: yaml/toml files are left as they are; boot does not depend on them.
        os.makedirs(os.path.dirname(full), exist_ok=True)
        content = open(full, errors='replace').read() if os.path.exists(full) else ''
        if conf['parser'] == 'file':
            content = apply_plain(content, conf['replace'], env)
        else:
            props = dict(l.split('=', 1) for l in content.splitlines() if '=' in l and not l.startswith('#'))
            props.update({r['match']: substitute(r['replace_with'], env) for r in conf['replace']})
            content = ''.join(f'{k}={v}\n' for k, v in props.items())
        open(full, 'w').write(content)


def docker(image, server, env, args, mount='/home/container', network=None, user=True, extra=()):
    memory = os.environ.get('MEMORY', '2g')
    cmd = ['docker', 'run', '--rm', '-i', '--name', 'eggcheck', '--memory', memory, '--memory-swap', memory,
           '--cpus', os.environ.get('CPUS', '2'),
           '-v', f'{os.path.abspath(server)}:{mount}', *extra]
    if user:
        cmd += ['--read-only', '--tmpfs', '/tmp:exec,size=100M', '--user', '999:999']
    if network:
        cmd += ['--network', network]
    for k, v in env.items():
        cmd += ['-e', f'{k}={v}']
    return cmd + [image, *args]


def chown(server):
    for root, dirs, files in os.walk(server):
        for p in [root] + [os.path.join(root, x) for x in files + dirs]:
            os.lchown(p, 999, 999)


def install(d, server, env):
    sc = d['scripts']['installation']
    open(server + '.install.sh', 'w').write(sc['content'])
    r = subprocess.run(docker(sc['container'], server, env, ['/install.sh'], mount='/mnt/server', user=False,
                              extra=['--entrypoint', sc['entrypoint'], '-v', os.path.abspath(server + '.install.sh') + ':/install.sh:ro']),
                       text=True, capture_output=True, stdin=subprocess.DEVNULL)
    print(r.stdout[-2000:] + r.stderr[-2000:], end='')
    print('install exit', r.returncode)
    return r.returncode == 0


EVAL_ENTRY = ('cd /home/container || exit 1; PARSED=$(echo "${STARTUP}" | sed -e \'s/{{/${/g\' -e \'s/}}/}/g\' '
              '| eval echo "$(cat -)"); printf "%s\\n" "$PARSED"; eval ${PARSED}')


def boot(d, server, env, image, log):
    """Start once; send the egg's stop when it reports done. Returns (reached done, exit code, output, problem)."""
    apply_config(d, server, env)
    chown(server)
    extra, args = [], []
    if os.environ.get('ENTRY') == 'eval':
        extra, args = ['--entrypoint', 'bash'], ['-c', EVAL_ENTRY]
    p = subprocess.Popen(docker(image, server, env, args, network=os.environ.get('NETWORK'), extra=extra),
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    done_marks = d['config']['startup']['done']
    problem = []

    def kill(why):
        if p.poll() is None:
            problem.append(why)
            subprocess.run(['docker', 'kill', 'eggcheck'], capture_output=True)

    timers = [threading.Timer(float(os.environ.get('TIMEOUT', 600)), kill, ['timed out'])]
    timers[0].start()
    out, done = [], False
    for raw in p.stdout:
        line = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', raw.decode(errors='replace'))
        out.append(line)
        log.write(line)
        log.flush()
        if not done and any(m in line for m in done_marks):
            done = True
            time.sleep(3)
            if p.poll() is not None:
                problem.append('exited before the stop was sent')
            timers.append(threading.Timer(float(os.environ.get('STOP_TIMEOUT', 120)), kill, ['did not stop after the stop command']))
            timers[-1].start()
            stop = d['config']['stop']
            try:
                if stop['type'] == 'command':
                    p.stdin.write((stop['value'] + '\n').encode())
                    p.stdin.flush()
                else:
                    subprocess.run(['docker', 'kill', '--signal', stop['value'], 'eggcheck'], capture_output=True)
            except BrokenPipeError:
                pass
    code = p.wait()
    for timer in timers:
        timer.cancel()
    out = ''.join(out)
    if 'Update failed' in out:
        problem.append('the update failed')
    return done, code, out, ', '.join(problem)


def left_out(server):
    """The files .pteroignore keeps out of a backup (Wings uses the same gitignore rules)."""
    with tempfile.TemporaryDirectory() as git:
        call = ['git', f'--git-dir={git}', f'--work-tree={server}']
        subprocess.run([*call, 'init', '-q'], check=True)
        out = subprocess.run([*call, 'ls-files', '-oiz', f'--exclude-from={os.path.abspath(server)}/.pteroignore'],
                             check=True, capture_output=True, text=True).stdout
    return [f for f in out.split('\0') if f]


def restored(server):
    """Leave what a restored backup has: delete everything .pteroignore names."""
    files = left_out(server)
    for f in files:
        os.remove(os.path.join(server, f))
    return len(files)


def run(name, assigns):
    d = eggs[name]
    server = os.path.join(RUN_DIR, os.environ.get('DIRNAME', name))
    keep = os.environ.get('KEEP') == '1'
    env = {v['env_variable']: str(v['default_value'] or '') for v in d['variables']}
    env.update(SERVER_PORT='25565', SERVER_MEMORY=os.environ.get('LIMIT', '2048'), SERVER_IP='0.0.0.0', TZ='UTC')
    if name == 'rust':  # The real game needs more memory, and the launcher a password.
        env['RCON_PASS'] = 'checkpass1234'
        os.environ.setdefault('MEMORY', '6g')
    env.update(a.split('=', 1) for a in assigns)
    env['STARTUP'] = os.environ.get('CMD') or next(iter(d['startup_commands'].values()))
    images = d['docker_images']
    image = os.environ.get('IMAGE') or list(images.values())[0]  # The one the panel offers for a new server.
    if not keep:
        shutil.rmtree(server, ignore_errors=True)
        os.makedirs(server)
        if not install(d, server, env):  # Wings passes STARTUP to the install container too.
            return False
        open(server + '/eula.txt', 'w').write('eula=true\n')
    ok = True
    os.makedirs('.work/logs', exist_ok=True)
    starts = int(os.environ.get('STARTS', 2))
    restore = os.environ.get('RESTORE', '0' if name == 'rust' else '1') == '1'
    for i in range(starts + restore):
        if i == starts:
            print(f'--- {restored(server)} files left out of backups are gone, as after a restore')
        with open(f'.work/logs/{os.path.basename(server)}.{i}.log', 'w') as log:
            done, code, out, problem = boot(d, server, env, image, log)
        verdict = problem or ('ok' if done else 'never reported done')
        print(f'--- start {i + 1} of {name} on {image}: done={done} exit={code} -> {verdict}')
        keys = re.compile(r'\[Launcher\]|Done \(|For help|listening on|Picked up|ERROR|curl:|FAILED|: OK$|Stopping|Closing|Shutting|rror:')
        hits = [l.rstrip()[:220] for l in out.splitlines() if keys.search(l)]
        print('\n'.join(hits[:30]))
        ok = ok and done and not problem
    return ok


# The Rust launcher and install script with stubs: a script as RustDedicated, a stub SteamCMD and a fake curl.
# The launcher runs through the image's own entrypoint; nothing here uses the network.
FAKE_CURL = r'''#!/bin/sh
# Answers from fake/ in the server folder; anything not there is a 404, and fake/offline cuts the network.
out='' url='' code=''
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
    -w) code=1; shift ;;
    --retry|--retry-delay|--connect-timeout|--max-time) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
echo "$url" >> curl-calls
answer() { [ -z "$code" ] || printf '%s' "$1"; }
if [ -e fake/offline ]; then echo 'curl: (6) Could not resolve host' >&2; answer 000; exit 6; fi
file="fake/$(printf '%s' "$url" | sed 's|^https://||; s|[^A-Za-z0-9._-]|_|g')"
if [ ! -f "$file" ]; then echo 'curl: (22) The requested URL returned error: 404' >&2; answer 404; exit 22; fi
cat "$file" > "${out:-/dev/stdout}"
answer 200
'''


def rust_stub():
    d = eggs['rust']
    root = os.path.join(RUN_DIR, 'rust-stub')
    fake = os.path.abspath(root + '.curl')
    image = d['docker_images']['Rust']
    base = {v['env_variable']: str(v['default_value']) for v in d['variables']}
    base.update(STARTUP=d['startup_commands']['Default'], SERVER_PORT='28015', RCON_PASS='checkpass1234',
                GAME_UPDATE='0', APP_PUBLIC_IP='127.0.0.1')
    steam_ok = 'echo "Success! App \'258550\' fully installed."'
    no_login = 'echo "Connecting anonymously to Steam Public...Retrying... "\necho "FAILED (No Connection)"\nexit 5'
    logged_in = 'echo "Connecting anonymously to Steam Public...OK"\necho "Waiting for user info...OK"\nexit 8'
    carbon = 'https://github.com/CarbonCommunity/Carbon/releases/download'
    ferrite_build = f'{carbon}/rustbeta_release_ferrite_build/Carbon.Linux.Release.Ferrite.tar.gz'
    ferrite_production = f'{carbon}/production_build/Carbon.Linux.Release.Ferrite.tar.gz'
    unity_production = f'{carbon}/production_build/Carbon.Linux.Release.tar.gz'
    oxide_unity = 'https://github.com/OxideMod/Oxide.Rust/releases/latest/download/Oxide.Rust-linux.zip'
    steamcmd_url = 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz'
    bad = []

    def write(path, data, mode=0o644):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(data.encode() if isinstance(data, str) else data)
        os.chmod(path, mode)

    def read(path):
        return open(root + '/' + path, errors='replace').read() if os.path.exists(root + '/' + path) else ''

    def has(path):
        return os.path.exists(root + '/' + path)

    def tarball(files):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            for name, content in files.items():
                content = content.encode() if isinstance(content, str) else content
                info = tarfile.TarInfo(name)
                info.size, info.mode = len(content), 0o755
                tar.addfile(info, io.BytesIO(content))
        return data.getvalue()

    def zipball(files):
        data = io.BytesIO()
        with zipfile.ZipFile(data, 'w') as z:
            for name, content in files.items():
                z.writestr(name, content)
        return data.getvalue()

    def serve(url, data):
        write(root + '/fake/' + re.sub(r'[^A-Za-z0-9._-]', '_', url.removeprefix('https://')), data)

    def offline():
        write(root + '/fake/offline', '')

    def fresh(engine='ferrite', mod='vanilla', build='7', steam='exit 8', flags='4'):
        shutil.rmtree(root, ignore_errors=True)
        # The engine is told by the first bytes: a script with "#!" is the new one, anything else Unity.
        head = '#!/bin/sh\n' if engine == 'ferrite' else ': unity\n'
        write(root + '/RustDedicated', head + 'printf "%s\\0" "$@" > argv\n'
              'printf "%s\\n" "$LD_PRELOAD" "$DOORSTOP_ENABLED" "$DOORSTOP_TARGET_ASSEMBLY" > preload-env\n'
              'echo Server startup complete\n', 0o755)
        write(root + '/steamapps/appmanifest_258550.acf', f'\t"StateFlags"\t\t"{flags}"\n\t"buildid"\t\t"7"\n')
        write(root + '/.egg-version', f'branch=public\nbuild={build}\nengine={engine}\nmod={mod}\n')
        write(root + '/steamcmd/steamcmd.sh', '#!/bin/sh\necho "$@" >> steam-calls\n' + steam + '\n', 0o755)
        write(root + '/steamcmd/linux32/steamcmd', 'x', 0o755)

    def start(**env):
        env = dict(base, **env)
        if has('argv'):
            os.remove(root + '/argv')
        apply_config(d, root, env)
        chown(root)
        r = subprocess.run(docker(image, root, env, [], network='none', extra=['-v', fake + ':/usr/bin/curl:ro']),
                           capture_output=True, text=True, errors='replace', stdin=subprocess.DEVNULL, timeout=300)
        argv = read('argv').split('\0')[:-1] if has('argv') else None
        return r.returncode, r.stdout + r.stderr, argv

    def install(archive):
        sc = d['scripts']['installation']
        shutil.rmtree(root, ignore_errors=True)
        serve(steamcmd_url, archive)
        write(root + '.install.sh', sc['content'])
        r = subprocess.run(docker(sc['container'], root, dict(base, GAME_BRANCH='staging'), ['/install.sh'], mount='/mnt/server',
                                  user=False, network='none', extra=['--entrypoint', sc['entrypoint'], '-v', fake + ':/usr/bin/curl:ro',
                                                                     '-v', os.path.abspath(root + '.install.sh') + ':/install.sh:ro']),
                           capture_output=True, text=True, errors='replace', stdin=subprocess.DEVNULL, timeout=300)
        return r.returncode, r.stdout + r.stderr

    def files():
        found = {}
        for folder, dirs, names in os.walk(root):
            for n in names + dirs:
                path = os.path.join(folder, n)
                rel = os.path.relpath(path, root)
                if rel.split('/')[0] != '.egg' and rel != 'latest.log':  # The image's wrapper writes it.
                    found[rel] = (os.lstat(path).st_mtime_ns, os.lstat(path).st_size)
        return found

    def check(name, ok, out=''):
        print(('ok  ' if ok else 'FAIL'), name)
        if not ok:
            bad.append(name)
            print(out[-3000:])

    write(fake, FAKE_CURL, 0o755)

    # Values, arguments and the log.
    fresh()
    env = {'HOSTNAME': 'My "best" $(touch p1) server; touch p2', 'DESCRIPTION': 'one\\ntwo `touch p3` ; $HOME',
           'ADDITIONAL_ARGS': '+a "two words" \'$(touch p4)\' ; touch p5 ""', 'WORLD_SEED': ''}
    code, out, argv = start(**env)
    want = ['-batchmode', '-nographics', '+server.port', '28015', '+server.queryport', '28017', '+server.identity', 'rust',
            '+server.gamemode', 'vanilla', '+rcon.port', '28016', '+rcon.ip', '0.0.0.0', '+rcon.web', 'true',
            '+rcon.password', 'checkpass1234', '+server.hostname', env['HOSTNAME'], '+server.description', env['DESCRIPTION'],
            '+server.maxplayers', '50', '+server.saveinterval', '300', '+app.port', '28082', '+app.publicip', '127.0.0.1',
            '+server.level', 'Procedural Map', '+server.worldsize', '3500', '-logfile']
    want[2:2] = ['+a', 'two words', '$(touch p4)', ';', 'touch', 'p5', '']
    check('hostile values reach the game unchanged', code == 0 and argv == want, f'{code} {argv}\n{out}')
    check('nothing in the values is executed', not glob.glob(root + '/p[1-5]'), out)
    logs = ''.join(open(f).read() for f in glob.glob(root + '/logs/*.log'))
    check('the console and the log file hide the password',
          'checkpass1234' not in out + logs and '+rcon.password ***' in logs and 'Server startup complete' in logs, out + logs)
    check('GAME_UPDATE=0 does not run SteamCMD', not read('steam-calls'), out)
    check('the first start writes the backup rules', '/steamapps' in read('.pteroignore'), out)
    write(root + '/.pteroignore', 'mine\n')
    code, out, argv = start(WORLD_SEED='5', SERVER_URL='https://example.com/a?b=1&c=2')
    check('seed and URL are passed', argv and argv[argv.index('+server.seed') + 1] == '5'
          and argv[argv.index('+server.url') + 1] == 'https://example.com/a?b=1&c=2', out)
    check('an existing .pteroignore is left as it is', read('.pteroignore') == 'mine\n', out)
    code, out, argv = start(MAP_URL='https://example.com/my.map')
    check('MAP_URL replaces level, size and seed', argv and '+server.levelurl' in argv and '+server.worldsize' not in argv
          and '+server.level' not in argv, out)

    # RustWipe appends convars to the Default command, with quotes only around values with spaces and \" inside.
    # The game keeps the first value of a repeated name.
    code, out, argv = start(STARTUP=base['STARTUP'] + ' +server.hostname "My Server" +server.motd "say \\"hi\\" now" +server.pve true',
                            ADDITIONAL_ARGS='+a b')
    want = ['+server.hostname', 'My Server', '+server.motd', 'say "hi" now', '+server.pve', 'true', '+a', 'b', '+server.port']
    check('startup command arguments keep their spaces and come first',
          code == 0 and argv and argv[2:2 + len(want)] == want and '+server.hostname "My Server"' in out, f'{argv}\n{out}')
    code, out, argv = start(STARTUP='bash ./.egg/start.sh +x "y z"')
    check('another form of the command uses the arguments as the image passed them',
          code == 0 and argv and argv[2:5] == ['+x', 'y', 'z'], f'{argv}\n{out}')
    code, out, argv = start(STARTUP=base['STARTUP'] + ' +server.tags {{SERVER_TAGS}}', SERVER_TAGS='abc')
    check('panel placeholders in the command are still filled in',
          code == 0 and argv and argv[2:4] == ['+server.tags', 'abc'], f'{argv}\n{out}')

    code, out, argv = start(ADDITIONAL_ARGS='+a "unclosed')
    check('an unbalanced quote stops with an error', code != 0 and argv is None and 'unbalanced quote' in out, out)
    for value in ('', 'changeme', 'change-me-now'):
        code, out, argv = start(RCON_PASS=value)
        check(f'RCON_PASS={value!r} is refused', code != 0 and argv is None and 'ERROR: RCON_PASS' in out, out)

    # A value kept from an older egg stops the launcher before it touches anything.
    fresh()
    os.makedirs(root + '/.egg')
    before = files()
    code, out, argv = start(FRAMEWORK='vanilla', GAME_UPDATE='1', GAME_VALIDATE='1', MOD_FRAMEWORK='carbon')
    check('a FRAMEWORK other than egg stops and changes nothing',
          code == 1 and argv is None and 'must choose MOD_FRAMEWORK and set FRAMEWORK to egg' in out and files() == before
          and not os.listdir(root + '/.egg'), f'{out}\n{code} {set(files().items()) ^ set(before.items())}')

    # A variable left from an older egg makes the image update the game itself, to the public branch, before the launcher.
    fresh(steam=steam_ok)
    code, out, argv = start(AUTO_UPDATE='1')
    check('a leftover AUTO_UPDATE on the public branch starts with a warning', code == 0 and argv
          and 'WARNING: AUTO_UPDATE is on' in out and '-beta public' in read('steam-calls'), out)
    write(root + '/.egg-version', 'branch=staging\nbuild=7\nengine=ferrite\nmod=vanilla\n')
    code, out, argv = start(AUTO_UPDATE='1', GAME_BRANCH='staging')
    check('a leftover AUTO_UPDATE on another branch stops and asks for a check of all files', code == 1 and argv is None
          and 'ERROR: AUTO_UPDATE is on' in out and has('.egg/reinstall'), out)
    os.remove(root + '/steam-calls')
    code, out, argv = start(GAME_BRANCH='staging')
    check('the reinstall flag checks all files and is removed', code == 0 and argv and not has('.egg/reinstall')
          and '-beta staging validate' in read('steam-calls'), out)

    # The game update and the Steam state.
    fresh()
    code, out, argv = start(GAME_UPDATE='true')
    check('a failed update starts the same branch', code == 0 and argv and 'WARNING: the update failed' in out
          and read('steam-calls').count('app_update') == 3, out)
    check('the same branch is not validated', 'validate' not in read('steam-calls'), out)
    code, out, argv = start(GAME_BRANCH='staging')
    check('a failed branch change stops', code != 0 and argv is None and 'could not be installed' in out
          and 'branch=public' in read('.egg-version'), out)
    fresh(steam=steam_ok)
    code, out, argv = start(GAME_BRANCH='staging')
    check('a branch change validates and is recorded', code == 0 and argv and '-beta staging validate' in read('steam-calls')
          and 'branch=staging' in read('.egg-version'), out)
    fresh(flags='1026')
    code, out, argv = start()
    check('an unfinished download is not started', code != 0 and argv is None and 'could not be installed' in out, out)
    fresh(flags='6')
    code, out, argv = start()
    check('a waiting update (state 6) starts with GAME_UPDATE=0', code == 0 and argv and not read('steam-calls'), out)
    code, out, argv = start(GAME_UPDATE='1')
    check('a waiting update starts when Steam fails', code == 0 and argv and 'WARNING: the update failed' in out, out)
    code, out, argv = start(GAME_BRANCH='staging')
    check('a waiting update does not allow a branch change', code != 0 and argv is None, out)
    fresh(flags='6', steam=steam_ok)
    code, out, argv = start(GAME_BRANCH='staging')
    check('state 6 does not count as a finished download', code != 0 and argv is None and 'branch=public' in read('.egg-version'), out)

    # SteamCMD itself.
    archive = tarball({'steamcmd.sh': '#!/bin/sh\necho "$@" >> steam-calls\nmkdir -p steamapps\n'
                       'printf \'"StateFlags" "4"\\n\' > steamapps/appmanifest_258550.acf\n' + steam_ok + '\n',
                       'linux32/steamcmd': os.urandom(200000), 'linux32/steamclient.so': 'x', 'linux64/steamclient.so': 'x'})
    cut = archive[:len(archive) // 2]
    fresh()
    shutil.rmtree(root + '/steamcmd')
    serve(steamcmd_url, cut)
    code, out, argv = start(GAME_UPDATE='1')
    check('a cut SteamCMD download leaves no SteamCMD behind', code == 0 and argv and not has('steamcmd/steamcmd.sh')
          and not has('.egg/steamcmd'), out)
    fresh()
    os.remove(root + '/steamcmd/linux32/steamcmd')
    serve(steamcmd_url, archive)
    code, out, argv = start(GAME_UPDATE='1')
    check('a half-unpacked SteamCMD is replaced', code == 0 and argv and has('steamcmd/linux32/steamcmd')
          and 'app_update' in read('steam-calls') and 'WARNING: the update failed' not in out, out)
    check('the game gets the Steam client library', has('.steam/sdk32/steamclient.so') and has('.steam/sdk64/steamclient.so'), out)
    code, out = install(cut)
    check('install: a cut SteamCMD download fails and leaves none', code != 0 and not has('steamcmd/steamcmd.sh'), out)
    code, out = install(archive)
    check('install: SteamCMD is moved in and the branch recorded', code == 0 and has('steamcmd/linux32/steamcmd')
          and not has('.egg/steamcmd') and read('.egg-version') == 'branch=staging\n', out)

    # Oxide and validation.
    def oxide_installed(**kw):
        fresh(mod='oxide', **kw)
        write(root + '/preload/Oxide.Rust.Bootstrap.dll', 'x')

    oxide_installed()
    code, out, argv = start()
    check('leaving Oxide without Steam stops', code != 0 and argv is None, out)
    oxide_installed(steam=no_login)
    offline()
    code, out, argv = start(MOD_FRAMEWORK='oxide', GAME_VALIDATE='1')
    check('Oxide validate without a Steam login keeps the installed Oxide', code == 0 and argv
          and 'engine=ferrite\nmod=oxide' in read('.egg-version'), out)
    oxide_installed(steam=logged_in)
    offline()
    code, out, argv = start(MOD_FRAMEWORK='oxide', GAME_VALIDATE='1')
    check('Oxide validate that failed after the login does not trust Oxide', code != 0 and argv is None
          and 'engine=\nmod=oxide' in read('.egg-version'), out)
    oxide_installed(steam='echo "Connecting anonymously to Steam Public...Retrying... "\nkill -TERM $PPID\nsleep 1\nexit 5')
    code, out, argv = start(MOD_FRAMEWORK='oxide', GAME_VALIDATE='1')
    check('a stop before the Steam login keeps the installed Oxide', code == 0 and argv is None and 'Stopped before' in out
          and 'engine=ferrite\nmod=oxide' in read('.egg-version'), out)
    oxide_installed(build='6')
    offline()
    code, out, argv = start(MOD_FRAMEWORK='oxide', MOD_UPDATE='0')
    check('Oxide from another game build is not started', code != 0 and argv is None and 'Download failed' in out, out)

    # Mods: the owner's files stay.
    owned = ['carbon/plugins/mine.cs', 'carbon/configs/mine.json', 'oxide/plugins/mine.cs', 'HarmonyMods/mine.dll',
             'server/rust/mine.sav', 'RustDedicated_Data/Managed/Oxide.Ext.Own.dll']
    fresh(mod='oxide', steam=steam_ok)
    for path in ['preload/Oxide.Rust.Bootstrap.dll', 'RustDedicated_Data/Managed/Oxide.Rust.dll'] + owned:
        write(f'{root}/{path}', 'x')
    code, out, argv = start()
    check('leaving Oxide validates and removes only its loaders', code == 0 and 'validate' in read('steam-calls')
          and not has('preload/Oxide.Rust.Bootstrap.dll') and not has('RustDedicated_Data/Managed/Oxide.Rust.dll')
          and all(map(has, owned)) and 'mod=vanilla' in read('.egg-version'), out)
    fresh(engine='unity', mod='carbon')
    for path in owned:
        write(f'{root}/{path}', 'x')
    code, out, argv = start()
    check('leaving Carbon keeps the owner\'s files', code == 0 and argv and all(map(has, owned))
          and 'mod=vanilla' in read('.egg-version'), out)
    fresh(engine='unity', mod='carbon')
    for path in owned:
        write(f'{root}/{path}', 'x')
    serve(oxide_unity, zipball({'RustDedicated_Data/Managed/Oxide.Rust.dll': 'x'}))
    code, out, argv = start(MOD_FRAMEWORK='oxide')
    check('changing Carbon for Oxide keeps the owner\'s files', code == 0 and argv and all(map(has, owned)), out)

    # Mods: the right build, and only a safe one.
    ferrite = tarball({'preload/Carbon.Ferrite.dll': 'x'})
    fresh(engine='unity')
    serve(unity_production, tarball({'libdoorstop.so': 'x', 'carbon/managed/Carbon.Preloader.dll': 'x'}))
    serve(ferrite_build, ferrite)
    serve(ferrite_production, ferrite)
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('Unity gets seed 0, the new engine does not', argv and argv[argv.index('+server.seed') + 1] == '0', out)
    check('Unity gets the Unity Carbon build', code == 0 and argv and read('curl-calls').split() == [unity_production]
          and 'engine=unity\nmod=carbon' in read('.egg-version'), out)
    check('Unity Carbon is preloaded into the game', read('preload-env').split() ==
          ['/home/container/libdoorstop.so', '1', '/home/container/carbon/managed/Carbon.Preloader.dll'], read('preload-env') + out)
    for label, name in (('a parent folder', '../escaped'), ('an absolute path', '/home/container/escaped')):
        fresh()
        serve(ferrite_build, tarball({'preload/Carbon.Ferrite.dll': 'x', name: 'x'}))
        code, out, argv = start(MOD_FRAMEWORK='carbon')
        check(f'an archive with {label} is not unpacked', code != 0 and argv is None and 'unsafe paths' in out
              and not has('preload/Carbon.Ferrite.dll') and not has('escaped') and 'mod=vanilla' in read('.egg-version'), out)
    fresh()
    serve(ferrite_build, ferrite)
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('public on the new engine falls back to the release build without noise',
          code == 0 and argv and has('preload/Carbon.Ferrite.dll') and '404' not in out and 'curl:' not in out
          and read('curl-calls').split() == [ferrite_production, ferrite_build] and 'mod=carbon' in read('.egg-version'), out)
    serve(ferrite_production, ferrite)
    os.remove(root + '/curl-calls')
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a published production build is preferred', code == 0 and read('curl-calls').split() == [ferrite_production], out)
    serve(ferrite_production, ferrite[:len(ferrite) // 2])
    write(root + '/preload/Carbon.Ferrite.dll', 'installed')
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a cut mod download keeps the installed mod', code == 0 and argv and 'The download is broken' in out
          and read('preload/Carbon.Ferrite.dll') == 'installed' and 'engine=ferrite\nmod=carbon' in read('.egg-version'), out)
    offline()
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a failed mod update starts the installed mod', code == 0 and argv and 'could not be updated' in out, out)
    code, out, argv = start(MOD_FRAMEWORK='carbon', MOD_UPDATE='0')
    check('MOD_UPDATE=0 keeps the mod without the network', code == 0 and argv and 'Mod updates are off' in out, out)
    fresh()
    offline()
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a mod that cannot be downloaded stops', code != 0 and argv is None and 'could not be installed' in out, out)

    shutil.rmtree(root, ignore_errors=True)
    for path in (fake, root + '.install.sh'):
        os.remove(path)
    print(f'rust launcher: {len(bad)} failure(s)')
    return not bad


if sys.argv[1:2] == ['--run']:
    if sys.argv[2] == 'rust':
        ok = rust_stub()
        if not ok or os.environ.get('STUB_ONLY') == '1':
            sys.exit(0 if ok else 1)
    sys.exit(0 if run(sys.argv[2], sys.argv[3:]) else 1)
sys.exit(0 if static() else 1)
PY
