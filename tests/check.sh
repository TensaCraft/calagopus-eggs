#!/usr/bin/env bash
# tests/check.sh                              static checks of every egg
# tests/check.sh --run <egg> [VAR=VALUE ...]  install, boot, stop and boot again in docker
#
# Run options (environment): IMAGE=<docker image>  KEEP=1 (reuse the server dir, no install)
#   NETWORK=none  ENTRY=eval (entrypoint that evals the parsed command)  STARTS=2  TIMEOUT=600
#   LIMIT=2048 (SERVER_MEMORY, 0 = unlimited)  CMD=<startup command>  STOP_TIMEOUT=120
# A start passes only if it reaches "done", exits after the egg's stop without being killed,
# and logs no "Update failed".
# The run part needs PyYAML and docker, uses one memory-limited container at a time and writes under .work/.
cd "$(dirname "$0")/.." || exit 1
exec python3 - "$@" <<'PY'
import glob, os, re, shutil, subprocess, sys, threading, time
import yaml

JAVA = ['fabric', 'forge', 'minecraft-java', 'neoforge', 'quilt', 'velocity', 'vialimbo', 'youer']
LAUNCHED = JAVA + ['generic-java', 'python']
TAIL = 'if [[ "${1:-}" == java ]]; then'
BUILT_IN = {'SERVER_IP', 'SERVER_PORT', 'SERVER_MEMORY', 'server.build.default.port'}
STOP = {'rust': ('command', 'quit'), 'velocity': ('command', 'end'), 'generic-java': ('signal', 'SIGINT'), 'python': ('signal', 'SIGINT')}
# Rule names the panel's rule-validator knows; it silently drops a variable with any other on import.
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
        if name != 'rust':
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
    cmd = ['docker', 'run', '--rm', '-i', '--name', 'eggcheck', '--memory', '2g', '--memory-swap', '2g',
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
    server = os.path.join('.work/run', os.environ.get('DIRNAME', name))
    keep = os.environ.get('KEEP') == '1'
    env = {v['env_variable']: str(v['default_value'] or '') for v in d['variables']}
    env.update(SERVER_PORT='25565', SERVER_MEMORY=os.environ.get('LIMIT', '2048'), SERVER_IP='0.0.0.0', TZ='UTC')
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


if sys.argv[1:2] == ['--run']:
    sys.exit(0 if run(sys.argv[2], sys.argv[3:]) else 1)
sys.exit(0 if static() else 1)
PY
