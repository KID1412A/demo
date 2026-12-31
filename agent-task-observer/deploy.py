#!/usr/bin/python3 -I
"""Run --upgrade once to build, back up, switch, check and recover. --apply accepts a sealed build."""
import argparse
import ctypes
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import stat
import subprocess as sp
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
NAME = 'AgentTaskObserver.app'
EXE = Path('Contents/MacOS/AgentTaskObserver')
WEB = Path('Contents/Resources/web.html')
LAB = os.environ.get('ATO_LAB')
if LAB is not None:
    # Tests use a private simulated Applications folder, HOME and loopback port.
    base = Path(LAB).resolve(strict=True)
    if (base.parent != Path('/tmp').resolve() or not base.name.startswith('ato-safe.')
            or base.stat().st_uid != os.getuid() or base.stat().st_mode & 0o077):
        raise SystemExit('invalid isolated root')
    HOME = base / 'home'
    APP = base / 'Applications' / NAME
    PORT = int(os.environ['ATO_PORT'])
    if not 20000 < PORT < 65536 or HOME.resolve() != HOME or APP.parent.resolve() != APP.parent:
        raise SystemExit('invalid test settings')
else:
    HOME = Path.home()
    APP = Path('/Applications') / NAME
    PORT = 17865
ROOT = HOME / 'Library/Caches/com.local.AgentTaskObserver.approvals'
STATE = HOME / 'Library/Application Support/AgentTaskObserver/deployments'
ENV = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(HOME))
if LAB:
    ENV.update(CFFIXED_USER_HOME=str(HOME), TMPDIR=str(base/'tmp')+'/', ATO_PORT=str(PORT))


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*cmd, timeout=8):
    return sp.check_output(cmd, env=ENV, text=True, stderr=sp.DEVNULL, timeout=timeout).strip()


def digest(root, entries):
    h = hashlib.sha256()
    for f in sorted(entries):
        require(not f.is_symlink(), 'unexpected symlink: '+str(f))
        if f.is_dir():
            continue
        require(f.is_file(), 'missing or irregular file: '+str(f))
        h.update(str(f.relative_to(root)).encode()+b'\0')
        h.update(hashlib.sha256(f.read_bytes()).digest())
    return h.hexdigest()


def bundle(path):
    require(path.is_dir() and not path.is_symlink() and (path/EXE).is_file(), 'invalid app bundle')
    return digest(path, path.rglob('*'))


# Files with active session-binding behavior. Never silently pair a strict
# panel with an older client or replace a locally modified plugin on upgrade.
CLIENTS = {
    'codex/observer_entry.py': '.codex/observer_entry.py',
    'codex/statusline.py': '.codex/statusline.py',
    'codex/observer.zsh': '.codex/observer.zsh',
    'pi/lib/observer.ts': '.pi/agent/extensions/lib/observer.ts',
    'opencode/tui.tsx': '.config/opencode/plugins/claude-statusline/tui.tsx',
}



# A signed copy of this receipt pins the exact client set to the app. No paths,
# login data or machine settings from the build machine go into the bundle.
RECEIPT = Path('Contents/Resources/observer-clients.json')
SHELL = '.zshrc'
SHELL_LINE = b'[[ ! -r "$HOME/.codex/observer.zsh" ]] || source "$HOME/.codex/observer.zsh"'
TARGETS = set(CLIENTS.values()) | {SHELL}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def regular(root, rel):
    path = root/rel
    require(path.parent.resolve() == path.parent, 'linked parent: '+rel)
    if not os.path.lexists(path):
        return None
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid(),
            'refusing link, special or foreign file: '+rel)
    require(not st.st_mode & 0o7022, 'unsafe permissions: '+rel)
    return {'sha256': sha(path.read_bytes()), 'mode': stat.S_IMODE(st.st_mode)}


def receipt():
    return {'source': inputs().split(':')[0],
            'clients': {name: regular(HERE, 'Clients/'+name)['sha256'] for name in CLIENTS}}


def installed_receipt(app):
    if not (app/RECEIPT).exists():
        return {}
    spec = json.loads((app/RECEIPT).read_bytes())
    require(isinstance(spec, dict) and isinstance(spec.get('clients'), dict), 'invalid client manifest')
    return spec


def shell_status(data):
    lines = [line.strip() for line in data.splitlines() if not line.lstrip().startswith(b'#')]
    refs = [line for line in lines if b'observer.zsh' in line]
    if any(re.search(rb'^(?:alias\s+codex=|(?:function\s+)?codex\s*(?:\(\)|\{)|function\s+codex\b)', line)
           for line in lines):
        return 'conflict'
    return 'ready' if refs == [SHELL_LINE] else ('conflict' if refs else 'missing')


def plan_clients(action, replace=(), shell=False, cold=False):
    """Read-only. Plan IDs bind source, app, scopes, original bytes and permissions."""
    require(set(replace) <= CLIENTS.keys(), 'unknown --replace-client name')
    require(not APP.is_symlink() and APP.parent.resolve()==APP.parent, 'unsafe application path')
    baseline = inputs()
    old = baseline.split(':')[1]
    if old != 'absent':
        verify(APP)
    installed = installed_receipt(APP) if old != 'absent' else {}
    desired = receipt()
    if action == 'install' and old != 'absent':
        require(installed == desired, 'Observer already installed; use --upgrade')
    if action != 'install':
        require(old != 'absent', 'no installed Observer; use --install')
    if action == 'repair':
        require(installed.get('clients') == desired['clients'],
                'cannot prove client compatibility; use --upgrade with a reviewed plan')
    rows = []
    for name, rel in CLIENTS.items():
        before = regular(HOME, rel)
        expected = desired['clients'][name]
        status = 'missing'
        if before:
            if before['sha256'] == expected:
                status = 'ready'
            elif before['sha256'] == installed.get('clients', {}).get(name):
                status = 'previous release'
            else:
                status = 'replace' if name in replace else 'conflict'
        rows.append(dict(name=name, rel=rel, before=before, status=status,
                         after={'sha256': expected, 'mode': before['mode'] if before else 0o600}))
    if shell:
        before = regular(HOME, SHELL)
        data = (HOME/SHELL).read_bytes() if before else b''
        status = shell_status(data)
        after = data if status == 'ready' else append_shell(data)
        rows.append(dict(name=SHELL, rel=SHELL, before=before, status=status,
                         after={'sha256':sha(after), 'mode':before['mode'] if before else 0o600}))
    require(inputs() == baseline, 'source or app changed during preview')
    return dict(action=action, home=str(HOME), app=str(APP), baseline=baseline,
                replace=sorted(set(replace)), cold=cold, rows=rows)


def append_shell(data):
    return data + (b'\n' if data and not data.endswith(b'\n') else b'') + SHELL_LINE + b'\n'


def plan_id(plan):
    return sha(json.dumps(plan, sort_keys=True).encode())


def client_checklist():
    """Inspect only known local entry points. Never run the user's shell or approve trust."""
    def read(rel):
        return (HOME/rel).read_bytes() if regular(HOME, rel) else b''

    def hook(client, rel):
        settings = json.loads(read(rel) or b'{}')
        groups = settings.get('hooks', {}).get('PermissionRequest', [])
        cmd = '/Applications/AgentTaskObserver.app/Contents/MacOS/AgentTaskObserver --permission-hook '+client
        commands = [item.get('command') for group in groups for item in group.get('hooks', [])]
        return commands.count(cmd) == 1 and sum('--permission-hook '+client in (s or '') for s in commands) == 1

    def codex():
        config = read('.codex/config.toml').decode()
        section = re.search(r'(?ms)^\[mcp_servers\.claude_statusline\]\s*$(.*?)(?=^\[|\Z)', config)
        if not section:
            return False
        args = re.search(r'(?m)^\s*args\s*=\s*(\[.*\])\s*$',section[1])
        return bool(args and json.loads(args[1]) == ['-I','-u',str(HOME/'.codex/statusline.py')])

    def plugin():
        cfg = json.loads(read('.config/opencode/cli.json') or b'{}')
        entries = [p for p in cfg.get('plugins',[]) if isinstance(p,dict)
                   and p.get('package') == './plugins/claude-statusline']
        return len(entries)==1 and not entries[0].get('disabled') and entries[0].get('enabled') is not False

    def exported():
        package=json.loads(read('.config/opencode/plugins/claude-statusline/package.json') or b'{}')
        return package.get('exports',{}).get('./tui')=='./tui.tsx'

    checks = [
        ('Codex shell',lambda: shell_status(read(SHELL))=='ready'),
        ('Codex statusline path',codex),
        ('Codex permission hook',lambda:hook('codex','.codex/hooks.json')),
        ('Claude permission hook',lambda:hook('claude','.claude/settings.json')),
        ('iTerm2 it2',lambda:os.access(HOME/'.config/iterm2/it2',os.X_OK)),
        ('Pi registration',lambda:b'./lib/observer.ts' in read('.pi/agent/extensions/prompt.ts')),
        ('Pi approval gate',lambda:b'AgentTaskObserver' in read('.pi/agent/extensions/approval-gate.ts')),
        ('OpenCode plugin',plugin), ('OpenCode export',exported)]
    for rel in ('.pi/agent/extensions/lib/outcomes.ts','.pi/agent/extensions/lib/reporting.ts',
                '.pi/agent/extensions/lib/catpaw-response.ts','.config/opencode/scripts/statusline.mjs',
                '.config/opencode/plugins/claude-statusline/session-state.mjs',
                '.config/opencode/plugins/claude-statusline/observer-approvals.mjs'):
        checks.append((rel,lambda path=rel: bool(regular(HOME,path))))
    missing=[]
    for label, probe in checks:
        try:
            if probe():continue
        except (OSError,RuntimeError,ValueError,AttributeError,TypeError):
            pass
        missing.append(label)
    print('Config: '+('check '+', '.join(missing) if missing else 'entry points present')+
          '; permissions, trust and loaded client versions not inferred')
    return missing


def doctor():
    issues = []
    for name,rel in CLIENTS.items():
        src=regular(HERE,'Clients/'+name)
        try:
            dest=regular(HOME,rel)
            status='missing' if not dest else ('ready' if src and src['sha256']==dest['sha256'] else 'different')
        except (OSError,RuntimeError):
            status='unsafe'
        print(name+': '+status)
        if status!='ready':issues.append(name)
    issues.extend(client_checklist())
    require(not APP.is_symlink(), 'unsafe application path')
    if not APP.exists():
        print('Observer: not installed')
        return 2
    supported=verify(APP)
    if installed_receipt(APP).get('clients')!=receipt()['clients']:
        issues.append('release')
        print('No matching installed client manifest; use a reviewed upgrade')
    procs=running()
    if len(procs)!=1 or not supported:
        print('Live validation unavailable: stopped, busy, or old protocol')
        return 2
    check(procs[0])
    print('Installed app process, Web and approval health verified')
    probe_bindings(APP/EXE)
    return 2 if issues else 0


def prepare_clients(tx, plan):
    """Stage private files and rollback bytes before starting the guardian."""
    rows = plan['rows'] if plan else []
    for row in rows:
        require(row['status']!='conflict', 'unapproved client conflict: '+row['name'])
        rel = row['rel']
        require(regular(HOME,rel)==row['before'], 'client changed: '+rel)
        if row['status']=='ready':
            continue
        path=HOME/rel
        saved=tx/'original'/rel
        pending=tx/'pending'/rel
        pending.parent.mkdir(parents=True,exist_ok=True)
        if row['before']:
            saved.parent.mkdir(parents=True,exist_ok=True)
            saved.write_bytes(path.read_bytes())
            require(sha(saved.read_bytes())==row['before']['sha256'],'backup drift: '+rel)
        body=(append_shell(saved.read_bytes() if row['before'] else b'') if rel==SHELL
              else (HERE/'Clients'/row['name']).read_bytes())
        pending.write_bytes(body)
        pending.chmod(row['after']['mode'])
        require(regular(tx,'pending/'+rel)==row['after'],'candidate drift: '+rel)
        # Identity distinguishes a published file from a concurrent identical edit.
        row['inode']=pending.stat().st_ino
        row['dirs']=[str(p.relative_to(HOME)) for p in path.parents if p!=HOME and HOME in p.parents and not p.exists()]
    (tx/'clients.json').write_text(json.dumps(rows))


def publish_clients(tx, rows, checkpoint):
    for row in rows:
        rel=row['rel']
        require(regular(HOME,rel)==row['before'],'changed since preview: '+rel)
        if row['status']=='ready':continue
        target=HOME/rel
        for folder in reversed(row['dirs']):
            (HOME/folder).mkdir(mode=0o700,exist_ok=True)
        require(regular(HOME,rel)==row['before'],'changed during installation: '+rel)
        pending=tx/'pending'/rel
        require(regular(tx,'pending/'+rel)==row['after'],'staging changed: '+rel)
        if row['before']:
            rename_atomic(pending,target,2)
            if regular(tx,'pending/'+rel)!=row['before']:
                rename_atomic(pending,target,2)
                raise RuntimeError('concurrent edit; kept existing file: '+rel)
        else:
            rename_atomic(pending,target,4)
        require(regular(HOME,rel)==row['after'],'client write verification failed: '+rel)
        checkpoint('client:'+row['name'])


def restore_clients(tx):
    failed=[]
    for row in reversed(json.loads((tx/'clients.json').read_bytes())):
        if row['status']=='ready':continue
        rel= row['rel']
        require(rel in TARGETS,'invalid rollback path')
        target=HOME/rel
        try:
            actual=regular(HOME,rel)
            if actual==row['before']:continue
            require(actual==row['after'] and target.stat().st_ino==row['inode'],'file edited externally')
            pending=tx/'pending'/rel
            if row['before']:
                require(regular(tx,'pending/'+rel)==row['before'],'unexpected displaced file')
                rename_atomic(pending,target,2)
            else:
                rename_atomic(target,pending,4)
            require(regular(HOME,rel)==row['before'],'client rollback verification failed')
            for parent in target.parents:
                if parent==HOME or str(parent.relative_to(HOME)) not in row['dirs']:break
                try:parent.rmdir()
                except OSError:break
        except (OSError,RuntimeError):
            failed.append(rel)
    return failed


def probe_bindings(binary):
    result=sp.run([binary,'--check-bindings'],env=ENV,stdin=sp.DEVNULL,stdout=sp.PIPE,text=True,timeout=25)
    require(result.returncode==0,'unverified foreground bindings')
    print(result.stdout.strip() or 'No foreground sessions verified; live client coverage pending')


def check_bindings(binary):
    probe_bindings(binary)
    for name, target in CLIENTS.items():
        path = HOME/target
        require(path.is_file() and not path.is_symlink() and path.read_bytes()==(HERE/'Clients'/name).read_bytes(),
                'client not ready: '+name)


def inputs():
    files = list(HERE.glob('*.swift')) + list(HERE.glob('*.png'))
    files += [HERE/'Clients'/name for name in CLIENTS]
    files += [HERE/n for n in ('deploy.py', 'build.sh', 'web.html')]
    # A clean checkout must build even if this Mac has no installed app.
    return digest(HERE, files)+':'+(bundle(APP) if APP.exists() else 'absent')


def verify(app):
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
    require(info['CFBundleIdentifier']=='com.local.AgentTaskObserver' and info['CFBundleExecutable']==EXE.name,
            'not an Observer release')
    return info.get('ObserverDeploymentProtocol') == 1


def seal(out, expected):
    require(inputs()==expected, 'sources or installed version changed during build')
    require(verify(out/NAME), 'candidate lacks signed approval probe')
    require(installed_receipt(out/NAME).get('clients')==receipt()['clients'], 'client manifest mismatch')
    require((out/NAME/WEB).read_bytes()==(HERE/'web.html').read_bytes(), 'wrong web resources')
    with (out/'seal.json').open('x') as f:
        json.dump(dict(inputs=expected, candidate=bundle(out/NAME)), f)


def private(folder):
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    st=folder.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid==os.getuid() and st.st_mode & 0o077 == 0,
            'not a private deployment directory')


def lock(path, message):
    fd=os.open(path,os.O_CREAT|os.O_NOFOLLOW|os.O_RDWR,0o600)
    try:
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise RuntimeError(message) from None
    return fd


def running():
    rows=run('/bin/ps','-ww','-axo','pid=,stat=,comm=').splitlines()
    return [int(f[0]) for f in (row.split(None,2) for row in rows)
            if len(f)==3 and not f[1].startswith('Z') and f[2]==str(APP/EXE)]


def same_process(pid):
    lines=run('/usr/sbin/lsof','-nP','-a','-p',str(pid),'-d','txt','-Fin').splitlines()
    return any(i and line=='n'+str(APP/EXE) and lines[i-1]=='i'+str((APP/EXE).stat().st_ino)
               for i,line in enumerate(lines))


def stop(pid):
    require(running()==[pid] and same_process(pid),'refusing to stop a different process')
    # Ask only this GUI instance to terminate; no group kill, no Hook or Agent signals.
    script='''ObjC.import('AppKit');function run(args){
        const app=$.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(args[0]));
        if (app.executableURL.path.js!==args[1]) throw Error('unexpected process');
        return app.terminate;
    }'''
    require(run('/usr/bin/osascript','-l','JavaScript','-e',script,str(pid),str(APP/EXE))=='true',
            'normal quit refused')
    deadline=time.monotonic()+7
    while time.monotonic()<deadline:
        if not running():return
        time.sleep(.1)
    raise RuntimeError('quit timed out')


def legacy_listener(pid):
    # A legacy app does NOT implement --approval-health. Passing it that flag
    # could start a second GUI. Check the existing listener without a fake approval.
    sock=ROOT/'panel.sock'
    st=sock.lstat()
    require(stat.S_ISSOCK(st.st_mode) and st.st_uid==os.getuid(),'legacy socket missing or foreign')
    names=run('/usr/sbin/lsof','-nP','-a','-p',str(pid),'-U','-Fn').splitlines()
    # lsof and Foundation can spell the same macOS socket /tmp or /private/tmp.
    matches=[p for p in names if p.startswith('n/') and Path(p[1:]).resolve()==sock.resolve()]
    require(len(matches)==1,'legacy panel is busy or not listening')


def check(pid):
    require(same_process(pid),'process is not the installed binary')
    owner=run('/usr/sbin/lsof','-nP','-tiTCP:'+str(PORT),'-sTCP:LISTEN')
    require(owner==str(pid),'wrong Web listener')
    token=(ROOT/'web.token').read_text().strip()
    require(len(token)>=24,'missing Web credential')
    conn=http.client.HTTPConnection('127.0.0.1',PORT,timeout=2)
    try:
        conn.request('GET','/api/snapshot',headers={'Authorization':'Bearer '+token})
        reply=conn.getresponse(); require(reply.status==200,'snapshot unavailable')
        tasks=json.loads(reply.read())['tasks']
        require(isinstance(tasks,list) and all(not t['approvals'] for t in tasks),'pending approvals')
    finally:
        conn.close()
    conn=http.client.HTTPConnection('127.0.0.1',PORT,timeout=2)
    try:
        conn.request('GET','/');reply=conn.getresponse()
        require(reply.status==200 and reply.read()==(APP/WEB).read_bytes(),'served web version mismatch')
    finally:
        conn.close()
    if verify(APP):
        run(APP/EXE,'--approval-health',str(pid),timeout=5)
    else:
        legacy_listener(pid)


def start():
    require(not running(),'another Observer is already running')
    child=sp.Popen([APP/EXE],env=ENV,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True)
    deadline=time.monotonic()+12
    while time.monotonic()<deadline:
        require(child.poll() is None,'application exited at startup')
        try:
            check(child.pid)
        except (sp.SubprocessError,OSError,ValueError,KeyError,RuntimeError,http.client.HTTPException) as exc:
            last=type(exc).__name__
            time.sleep(.2)
            continue
        time.sleep(.35)
        require(child.poll() is None,'application exited during health check')
        check(child.pid)
        return child.pid
    raise RuntimeError('startup health failed: '+last)


def rename_atomic(src, dest, flags):
    require(src.parent.stat().st_dev==dest.parent.stat().st_dev,'different volumes')
    swap=ctypes.CDLL(None,use_errno=True).renamex_np
    swap.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint]
    swap.restype=ctypes.c_int
    if swap(os.fsencode(src),os.fsencode(dest),flags)!=0:
        err=ctypes.get_errno()
        raise OSError(err,os.strerror(err))


def exchange(other):
    rename_atomic(APP,other,2)  # macOS RENAME_SWAP; 4 is RENAME_EXCL


def parked_socket(tx):
    return ROOT/('panel.'+tx.name+'.parked')


def unpark(tx, old_alive):
    path=parked_socket(tx)
    if not path.exists():return
    require(path.is_socket() and not path.is_symlink(),'unexpected parked socket')
    if old_alive:
        require(not os.path.lexists(ROOT/'panel.sock'),'another panel took the socket')
        path.rename(ROOT/'panel.sock')
    else:
        path.unlink()


def confirm_restored(pid):
    # A read-only network timeout is inconclusive, not a failed swap. Never
    # retry mutations or ignore a process, signature, approval or HTTP mismatch.
    for attempt in range(2):
        try:
            check(pid)
            time.sleep(.5)
            check(pid)
            return
        except socket.timeout:
            if attempt or running()!=[pid] or not same_process(pid):
                raise


def restore(tx, old, new, was_running):
    # Detect an interrupted atomic swap by inspecting both bundles, not a phase flag.
    current=bundle(APP) if os.path.lexists(APP) else 'absent'
    require(current in (old,new),'unexpected third-party update; preserving both versions')
    if old==new:  # Repair never owns the App or its running state.
        failed=restore_clients(tx)
        require(not failed,'preserved concurrent changes: '+', '.join(failed))
        require(bundle(APP)==old,'app changed during client rollback')
        print('RESTORED previous clients',flush=True)
        return
    if old=='absent':
        if current==new:
            require(not os.path.lexists(tx/NAME),'installation was not published by this transaction')
            procs=running()
            if procs:stop(procs[0])
            require(bundle(APP)==new,'installation changed before rollback')
            rename_atomic(APP,tx/NAME,4)
        failed=restore_clients(tx)
        require(not failed,'preserved concurrent changes: '+', '.join(failed))
        require(not os.path.lexists(APP),'unexpected app after install rollback')
        print('RESTORED absent app and previous clients',flush=True)
        return
    unpark(tx, current==old and bool(running()))
    if current==new:
        saved=tx/'backup'/NAME
        require(bundle(saved)==old,'rollback image changed')
        verify(saved)
        procs=running()
        if procs:stop(procs[0])
        require(bundle(APP)==new,'installation changed before rollback')
        exchange(saved)
    require(bundle(APP)==old,'rollback verification failed')
    verify(APP)
    failed=restore_clients(tx)
    if was_running:
        procs=running()
        if procs:
            require(len(procs)==1,'unexpected process count')
            # A worker can die after requesting a normal quit but before it completes.
            try:
                confirm_restored(procs[0])
            except (sp.SubprocessError,OSError,ValueError,KeyError,RuntimeError,http.client.HTTPException):
                require(not running(),'old panel still present but health uncertain')
        if not running():start()
    require(not failed,'preserved concurrent changes: '+', '.join(failed))
    print('RESTORED previous bundle and running state',flush=True)


def guard(fd,tx,old,new,was_running):
    # Inherit both flock descriptors. EOF (including SIGKILL of the deployer)
    # means rollback unless a healthy commit was explicitly acknowledged.
    with socket.socket(fileno=fd) as channel:
        channel.sendall(b'R')
        try:status=channel.recv(1)
        except OSError:status=b''
        if status==b'C':
            print('COMMITTED',flush=True)
        else:
            restore(tx,old,new,was_running)


def switch(out, cold=False, checkpoint=lambda phase:None, plan=None):
    require(STATE.resolve()==STATE and ROOT.resolve()==ROOT and APP.parent.resolve()==APP.parent
            and not APP.is_symlink(),
            'unsafe deployment path')
    private(STATE);private(ROOT)
    exclusive=lock(STATE/'deploy.lock','another deployment is running')
    admission=None
    awake=None
    try:
        first = plan is not None and plan['action']=='install'
        repair = plan is not None and plan['action']=='repair'
        if plan:
            require(plan['baseline']==inputs(),'preview stale: source or installed app changed')
        if repair:
            old=new=bundle(APP)
            require(verify(APP) and installed_receipt(APP).get('clients')==receipt()['clients'],
                    'installed app does not match client sources')
            spec={'inputs':plan['baseline']}
        else:
            spec=json.loads((out/'seal.json').read_text())
            require(spec['inputs']==inputs(),'stale build or concurrent edit')
            old=spec['inputs'].split(':')[1]; new=spec['candidate']
            require((old=='absent')==first,'wrong install mode; use --install for an absent app')
            require(old!=new and bundle(out/NAME)==new,'unchanged or modified candidate')
            require(verify(out/NAME),'candidate missing health protocol')
            require(installed_receipt(out/NAME).get('clients')==receipt()['clients'],'wrong client release')
        supported=first or verify(APP)
        require(APP.parent.stat().st_dev==STATE.stat().st_dev,'atomic swap unsupported across volumes')
        tx=Path(tempfile.mkdtemp(prefix='switch-',dir=STATE))
        try:
            candidate=APP if repair else tx/NAME
            (tx/'backup').mkdir(mode=0o700)
            if not repair:
                run('/usr/bin/ditto',out/NAME,candidate,timeout=30)
                require(bundle(candidate)==new and verify(candidate),'staging verification failed')
                if not first:
                    run('/usr/bin/ditto',APP,tx/'backup'/NAME,timeout=30)
                    require(bundle(tx/'backup'/NAME)==old and verify(tx/'backup'/NAME)==supported,
                            'old bundle backup is not restorable')
            prepare_clients(tx,plan)
            checkpoint('staged')
            clients=sp.run([candidate/EXE,'--check-pi-fallback'],env=ENV,stdin=sp.DEVNULL,timeout=8)
            require(clients.returncode==0,'unverified Pi approval fallback; installation unchanged')
            if plan:probe_bindings(candidate/EXE)
            else:check_bindings(candidate/EXE)
            admission=lock(ROOT/'switch.lock','active approval; no changes made')
            procs=running()
            if repair:
                require(len(procs)<=1,'unexpected panel count')
            else:
                require(len(procs)==(0 if first or cold else 1),'expected one live panel or explicit cold transition')
            if procs:check(procs[0])
            require(spec['inputs']==inputs() and bundle(candidate)==new,'source or package changed before quit')
        except BaseException:
            # Only our private staging copy exists at this point. Never remove a rollback image.
            import shutil
            shutil.rmtree(tx)
            raise
        if procs and not LAB:
            awake=sp.Popen(['/usr/bin/caffeinate','-i','-w',str(os.getpid())],
                           env=ENV,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        parent,child=socket.socketpair()
        with parent,child,(tx/'recovery.log').open('xb') as log:
            watchdog=sp.Popen([sys.executable,'-I',str(Path(__file__).resolve()),'--guard',str(child.fileno()),
                               str(tx),old,new,'1' if procs else '0'],pass_fds=(exclusive,admission,child.fileno()),
                              start_new_session=True,stdin=sp.DEVNULL,stdout=log,stderr=log)
            child.close()
            parent.settimeout(8)
            require(parent.recv(1)==b'R','recovery process not ready')
            try:
                require(watchdog.poll() is None,'recovery process exited before quit')
                if procs and not repair:
                    if not supported:
                        # Legacy Hooks do not observe switch.lock. Stop accepting new
                        # connections first; existing connections survive the rename.
                        legacy_listener(procs[0])
                        require(not os.path.lexists(parked_socket(tx)),'socket path occupied')
                        (ROOT/'panel.sock').rename(parked_socket(tx))
                        checkpoint('parked')
                        require(running()==procs,'legacy request in flight before quit')
                    stop(procs[0])
                    unpark(tx,False)
                if not repair:
                    checkpoint('stopped')
                require(running()==(procs if repair else []) and spec['inputs']==inputs() and bundle(candidate)==new,
                        'state changed before publication')
                require(watchdog.poll() is None,'lost recovery process')
                rows=plan['rows'] if plan else []
                publish_clients(tx,rows,checkpoint)
                require(watchdog.poll() is None and spec['inputs']==inputs(),'state changed during client install')
                if repair:
                    pid=procs[0] if procs else None
                    require(running()==procs,'panel changed during repair')
                else:
                    if first:rename_atomic(candidate,APP,4)
                    else:exchange(candidate)
                    checkpoint('swapped')
                    require(bundle(APP)==new and verify(APP),'wrong version after swap')
                    if not first:require(bundle(candidate)==old,'unexpected displaced bundle')
                    require(watchdog.poll() is None,'lost recovery process after swap')
                    pid=start()
                    checkpoint('started')
                require(inputs()==spec['inputs'].split(':')[0]+':'+new,'source or app changed during startup')
                if pid:check(pid)
                check_bindings(APP/EXE)
                for row in rows:
                    require(regular(HOME,row['rel'])==row['after'],'client changed during startup: '+row['name'])
                require(watchdog.poll() is None, 'lost guardian during binding check')
                parent.sendall(b'C')
            finally:
                parent.close()
                if watchdog.wait(timeout=55)!=0:
                    # If the watchdog itself died, the surviving deployer still owns both locks.
                    restore(tx,old,new,bool(procs))
                    raise RuntimeError('recovery process failed; previous release restored')
            print('Verified release',new,'PID',pid if pid else 'stopped','transaction:',tx)
    finally:
        if awake is not None:
            awake.terminate()
            try: awake.wait(timeout=3)
            except sp.TimeoutExpired: awake.kill(); awake.wait(timeout=2)
        if admission is not None:os.close(admission)
        os.close(exclusive)


def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser(description=__doc__)
    action=parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--inputs',action='store_true')
    action.add_argument('--seal',nargs=2,metavar=('BUILD','FINGERPRINT'))
    action.add_argument('--upgrade',action='store_true',help='build and deliver in a single invocation')
    action.add_argument('--doctor',action='store_true')
    action.add_argument('--client-manifest',action='store_true',help=argparse.SUPPRESS)
    action.add_argument('--install',action='store_true',help='first installation; preview before confirmation')
    action.add_argument('--repair-clients',action='store_true',help='repair a matching signed release without restarting')
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--dry-run',action='store_true')
    mode.add_argument('--confirm',metavar='PLAN')
    parser.add_argument('--with-shell',action='store_true',help='append only the Codex loader to .zshrc')
    parser.add_argument('--replace-client',choices=sorted(CLIENTS),action='append',default=[])
    action.add_argument('--apply',metavar='BUILD')
    action.add_argument('--guard',nargs=5,help=argparse.SUPPRESS)
    parser.add_argument('--cold',action='store_true',help='only if the app was already stopped; preserve that state on rollback')
    a=parser.parse_args()
    if (a.dry_run or a.confirm is not None or a.replace_client or a.with_shell) and not (
            a.install or a.repair_clients or a.upgrade):
        parser.error('client planning flags require --install, --repair-clients or --upgrade')
    if a.cold and not (a.upgrade or a.apply):parser.error('--cold requires --upgrade or --apply')
    if a.inputs:print(inputs());return
    if a.client_manifest:print(json.dumps(receipt(),sort_keys=True));return
    if a.doctor:raise SystemExit(doctor())
    if a.guard:
        fd,folder,old,new,started=a.guard
        tx=Path(folder).resolve(strict=True)
        require(tx.parent==STATE.resolve() and tx.name.startswith('switch-'),'invalid transaction')
        guard(int(fd),tx,old,new,started=='1');return
    plan=None
    if a.install or a.repair_clients or a.dry_run or a.confirm is not None or a.with_shell or a.replace_client:
        action='install' if a.install else ('repair' if a.repair_clients else 'upgrade')
        plan=plan_clients(action,a.replace_client,a.with_shell,a.cold)
        for row in plan['rows']:print(row['status'],row['name'],'->',row['rel'])
        client_checklist()
        require(not any(row['status']=='conflict' for row in plan['rows']),
                'conflicting client or shell entry; no changes made')
        if a.dry_run:
            print('Plan:',plan_id(plan))
            return
        require(a.confirm==plan_id(plan),'missing or stale --confirm plan; preview again with --dry-run')
        if a.repair_clients or (a.install and APP.exists()):
            if all(row['status']=='ready' for row in plan['rows']):
                print('Already installed; no files changed')
                return
            require(a.repair_clients,'use --repair-clients for the installed app')
            switch(None,plan=plan)
            return
    if a.upgrade or a.install:
        baseline=inputs()
        if plan:require(plan['baseline']==baseline,'sources changed since preview')
        built=sp.run(['/bin/bash',str(HERE/'build.sh')],cwd=HERE,stdout=sp.PIPE,text=True,check=True,timeout=300)
        lines=[s[len('Built only: '):] for s in built.stdout.splitlines() if s.startswith('Built only: ')]
        require(len(lines)==1 and Path(lines[0]).name==NAME,'build did not produce one sealed bundle')
        require(baseline==inputs(),'sources or installed bundle changed during upgrade')
        a.apply=str(Path(lines[0]).parent)
    out=Path(a.apply or a.seal[0]).resolve(strict=True)
    require(out.parent==HERE and out.name.startswith('.build.'),'not a local private build')
    if a.seal:seal(out,a.seal[1])
    else:switch(out,a.cold,plan=plan)

if __name__=='__main__':main()
