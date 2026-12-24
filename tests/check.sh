#!/usr/bin/env bash
# tests/check.sh                              static checks of every egg
# tests/check.sh --run <egg> [VAR=VALUE ...]  install, boot, stop and boot again in docker
#
# Run options (environment): IMAGE=<docker image>  KEEP=1 (reuse the server dir, no install)
#   NETWORK=none  ENTRY=eval (entrypoint that evals the parsed command)  STARTS=2  TIMEOUT=600
#   LIMIT=2048 (SERVER_MEMORY, 0 = unlimited)  CMD=<startup command>  STOP_TIMEOUT=120
#   MEMORY=2g and CPUS=2 (container limits)  RUN_DIR=.work/run (where the server folders go)
#   --run rust first checks the launcher against a stub server (STUB_ONLY=1 stops there); the real
#   install and boot after it download the whole game and run it with MEMORY=6g.
# A start passes only if it reaches "done", exits after the egg's stop without being killed,
# and logs no "Update failed".
# The run part needs PyYAML and docker, uses one memory-limited container at a time and writes under .work/.
cd "$(dirname "$0")/.." || exit 1
exec python3 - "$@" <<'PY'
import glob, os, re, shutil, subprocess, sys, threading, time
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
    image = os.environ.get('IMAGE') or list(images.values())[-1]
    if not keep:
        shutil.rmtree(server, ignore_errors=True)
        os.makedirs(server)
        if not install(d, server, env):  # Wings passes STARTUP to the install container too.
            return False
        open(server + '/eula.txt', 'w').write('eula=true\n')
    ok = True
    os.makedirs('.work/logs', exist_ok=True)
    for i in range(int(os.environ.get('STARTS', 2))):
        with open(f'.work/logs/{os.path.basename(server)}.{i}.log', 'w') as log:
            done, code, out, problem = boot(d, server, env, image, log)
        verdict = problem or ('ok' if done else 'never reported done')
        print(f'--- start {i + 1} of {name} on {image}: done={done} exit={code} -> {verdict}')
        keys = re.compile(r'\[Launcher\]|Done \(|For help|listening on|Picked up|ERROR|curl:|FAILED|: OK$|Stopping|Closing|Shutting|rror:')
        hits = [l.rstrip()[:220] for l in out.splitlines() if keys.search(l)]
        print('\n'.join(hits[:30]))
        ok = ok and done and not problem
    return ok


# The Rust launcher through the image's own entrypoint, with a script as RustDedicated (read as the new
# engine) and a stub SteamCMD. Only the Carbon cases use the network.
def rust_stub():
    d = eggs['rust']
    root = os.path.join(RUN_DIR, 'rust-stub')
    image = d['docker_images']['Rust']
    base = {v['env_variable']: str(v['default_value']) for v in d['variables']}
    base.update(STARTUP=d['startup_commands']['Default'], SERVER_PORT='28015', RCON_PASS='checkpass1234',
                GAME_UPDATE='0', APP_PUBLIC_IP='127.0.0.1')
    steam_ok = 'echo "Success! App \'258550\' fully installed."'
    bad = []

    def write(path, text, mode=0o644):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w') as f:
            f.write(text)
        os.chmod(path, mode)

    def read(path):
        return open(root + '/' + path, errors='replace').read() if os.path.exists(root + '/' + path) else ''

    def fresh(mod='vanilla', build='7', steam='exit 8'):
        shutil.rmtree(root, ignore_errors=True)
        write(root + '/RustDedicated', '#!/bin/sh\nprintf "%s\\0" "$@" > argv\necho Server startup complete\n', 0o755)
        write(root + '/steamapps/appmanifest_258550.acf', '\t"StateFlags"\t\t"4"\n\t"buildid"\t\t"7"\n')
        write(root + '/.egg-version', f'branch=public\nbuild={build}\nengine=ferrite\nmod={mod}\n')
        write(root + '/steamcmd/steamcmd.sh', '#!/bin/sh\necho "$@" >> steam-calls\n' + steam + '\n', 0o755)

    def start(network='none', **env):
        env = dict(base, **env)
        if os.path.exists(root + '/argv'):
            os.remove(root + '/argv')
        apply_config(d, root, env)
        chown(root)
        r = subprocess.run(docker(image, root, env, [], network=network), capture_output=True, text=True,
                           errors='replace', stdin=subprocess.DEVNULL, timeout=300)
        argv = read('argv').split('\0')[:-1] if os.path.exists(root + '/argv') else None
        return r.returncode, r.stdout + r.stderr, argv

    def check(name, ok, out=''):
        print(('ok  ' if ok else 'FAIL'), name)
        if not ok:
            bad.append(name)
            print(out[-3000:])

    fresh()
    env = {'HOSTNAME': 'My "best" $(touch p1) server; touch p2', 'DESCRIPTION': 'one\\ntwo `touch p3` ; $HOME',
           'ADDITIONAL_ARGS': '+a "two words" \'$(touch p4)\' ; touch p5 ""', 'WORLD_SEED': ''}
    code, out, argv = start(**env)
    want = ['-batchmode', '-nographics', '+server.port', '28015', '+server.queryport', '28017', '+server.identity', 'rust',
            '+server.gamemode', 'vanilla', '+rcon.port', '28016', '+rcon.ip', '0.0.0.0', '+rcon.web', 'true',
            '+rcon.password', 'checkpass1234', '+server.hostname', env['HOSTNAME'], '+server.description', env['DESCRIPTION'],
            '+server.maxplayers', '50', '+server.saveinterval', '300', '+app.port', '28082', '+app.publicip', '127.0.0.1',
            '+server.level', 'Procedural Map', '+server.worldsize', '3500', '+server.seed', '0', '-logfile']
    want[2:2] = ['+a', 'two words', '$(touch p4)', ';', 'touch', 'p5', '']
    check('hostile values reach the game unchanged', code == 0 and argv == want, f'{code} {argv}\n{out}')
    check('nothing in the values is executed', not glob.glob(root + '/p[1-5]'), out)
    logs = ''.join(open(f).read() for f in glob.glob(root + '/logs/*.log'))
    check('the console and the log file hide the password',
          'checkpass1234' not in out + logs and '+rcon.password ***' in logs and 'Server startup complete' in logs, out + logs)
    check('GAME_UPDATE=0 does not run SteamCMD', not read('steam-calls'), out)

    code, out, argv = start(WORLD_SEED='5', SERVER_URL='https://example.com/a?b=1&c=2', FRAMEWORK='vanilla')
    check('seed and URL are passed', argv and argv[argv.index('+server.seed') + 1] == '5'
          and argv[argv.index('+server.url') + 1] == 'https://example.com/a?b=1&c=2', out)
    check('a FRAMEWORK other than egg is warned about', code == 0 and 'WARNING: FRAMEWORK is not "egg"' in out, out)
    # RustWipe appends convars to the Default command, with quotes only around values with spaces.
    # The image's "eval echo" drops those quotes, so such a value arrives as separate words.
    # The game keeps the first value of a repeated name.
    code, out, argv = start(STARTUP=base['STARTUP'] + ' +server.maxplayers 7 +server.motd "two words"', ADDITIONAL_ARGS='+a b')
    want = ['-batchmode', '-nographics', '+server.maxplayers', '7', '+server.motd', 'two', 'words', '+a', 'b', '+server.port']
    check('arguments of the startup command come before the variables and are printed',
          code == 0 and argv and argv[:len(want)] == want and ' '.join(want) in out, f'{argv}\n{out}')
    code, out, argv = start(MAP_URL='https://example.com/my.map')
    check('MAP_URL replaces level, size and seed', argv and '+server.levelurl' in argv and '+server.worldsize' not in argv
          and '+server.level' not in argv, out)

    code, out, argv = start(ADDITIONAL_ARGS='+a "unclosed')
    check('an unbalanced quote stops with an error', code != 0 and argv is None and 'unbalanced quote' in out, out)
    for value in ('', 'changeme', 'change-me-now'):
        code, out, argv = start(RCON_PASS=value)
        check(f'RCON_PASS={value!r} is refused', code != 0 and argv is None and 'ERROR: RCON_PASS' in out, out)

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
    fresh()
    write(root + '/steamapps/appmanifest_258550.acf', '\t"StateFlags"\t\t"1026"\n')
    code, out, argv = start()
    check('an unfinished download is not started', code != 0 and argv is None and 'could not be installed' in out, out)
    fresh(mod='oxide')
    write(root + '/preload/Oxide.Rust.Bootstrap.dll', 'x')
    code, out, argv = start()
    check('leaving Oxide without Steam stops', code != 0 and argv is None, out)
    fresh(mod='oxide', steam=steam_ok)
    for path in ('preload/Oxide.Rust.Bootstrap.dll', 'RustDedicated_Data/Managed/Oxide.Rust.dll',
                 'RustDedicated_Data/Managed/Oxide.Ext.Own.dll', 'oxide/plugins/mine.cs'):
        write(f'{root}/{path}', 'x')
    code, out, argv = start()
    check('leaving Oxide validates and removes only its loaders', code == 0 and 'validate' in read('steam-calls')
          and not os.path.exists(root + '/preload/Oxide.Rust.Bootstrap.dll')
          and not os.path.exists(root + '/RustDedicated_Data/Managed/Oxide.Rust.dll')
          and os.path.exists(root + '/RustDedicated_Data/Managed/Oxide.Ext.Own.dll')
          and os.path.exists(root + '/oxide/plugins/mine.cs') and 'mod=vanilla' in read('.egg-version'), out)

    fresh()
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a mod that cannot be downloaded stops', code != 0 and argv is None and 'could not be installed' in out, out)
    fresh()
    code, out, argv = start(network=None, MOD_FRAMEWORK='carbon')
    check('public on the new engine falls back to the release build without noise',
          code == 0 and argv and os.path.exists(root + '/preload/Carbon.Ferrite.dll') and '404' not in out and 'curl:' not in out
          and 'rustbeta_release_ferrite_build/Carbon.Linux.Release.Ferrite' in out and 'mod=carbon' in read('.egg-version'), out)
    code, out, argv = start(MOD_FRAMEWORK='carbon')
    check('a failed mod update starts the installed mod', code == 0 and argv and 'could not be updated' in out, out)
    code, out, argv = start(MOD_FRAMEWORK='carbon', MOD_UPDATE='0')
    check('MOD_UPDATE=0 keeps the mod without the network', code == 0 and argv and 'Mod updates are off' in out, out)
    fresh(mod='oxide', build='6')
    write(root + '/preload/Oxide.Rust.Bootstrap.dll', 'x')
    code, out, argv = start(MOD_FRAMEWORK='oxide', MOD_UPDATE='0')
    check('Oxide from another game build is not started', code != 0 and argv is None and 'Download failed' in out, out)

    shutil.rmtree(root, ignore_errors=True)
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
