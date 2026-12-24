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


def check_bindings(binary):
    result = sp.run([binary,'--check-bindings'],env=ENV,stdin=sp.DEVNULL,timeout=25)
    require(result.returncode==0,'unverified foreground bindings')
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


def exchange(other):
    require(APP.parent.stat().st_dev==other.parent.stat().st_dev,'different volumes')
    swap=ctypes.CDLL(None,use_errno=True).renamex_np
    swap.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint]
    swap.restype=ctypes.c_int
    if swap(os.fsencode(APP),os.fsencode(other),2)!=0:  # macOS RENAME_SWAP
        err=ctypes.get_errno()
        raise OSError(err,os.strerror(err))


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


def restore(tx, old, new, was_running):
    # Detect an interrupted atomic swap by inspecting both bundles, not a phase flag.
    current=bundle(APP)
    require(current in (old,new),'unexpected third-party update; preserving both versions')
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
    if was_running:
        procs=running()
        if procs:
            require(len(procs)==1,'unexpected process count')
            # A worker can die after requesting a normal quit but before it completes.
            try:
                check(procs[0])
                time.sleep(.5)
                check(procs[0])
            except (sp.SubprocessError,OSError,ValueError,KeyError,RuntimeError,http.client.HTTPException):
                require(not running(),'old panel still present but health uncertain')
        if not running():start()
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


def switch(out, cold=False, checkpoint=lambda phase:None):
    private(STATE);private(ROOT)
    exclusive=lock(STATE/'deploy.lock','another deployment is running')
    admission=None
    awake=None
    try:
        spec=json.loads((out/'seal.json').read_text())
        require(spec['inputs']==inputs(),'stale build or concurrent edit')
        old=spec['inputs'].split(':')[1]; new=spec['candidate']
        require(old!='absent','no installed Observer; this is an updater, not a first installer')
        require(old!=new and bundle(out/NAME)==new,'unchanged or modified candidate')
        require(verify(out/NAME),'candidate missing health protocol')
        supported=verify(APP)
        # A running legacy release must be stopped by this transaction, never by a separate command.
        require(APP.parent.stat().st_dev==STATE.stat().st_dev,'atomic swap unsupported across volumes')
        tx=Path(tempfile.mkdtemp(prefix='switch-',dir=STATE))
        try:
            run('/usr/bin/ditto',out/NAME,tx/NAME,timeout=30)
            require(bundle(tx/NAME)==new and verify(tx/NAME),'staging verification failed')
            (tx/'backup').mkdir(mode=0o700)
            run('/usr/bin/ditto',APP,tx/'backup'/NAME,timeout=30)
            require(bundle(tx/'backup'/NAME)==old and verify(tx/'backup'/NAME)==supported,
                    'old bundle backup is not restorable')
            checkpoint('staged')
            clients=sp.run([tx/NAME/EXE,'--check-pi-fallback'],env=ENV,stdin=sp.DEVNULL,timeout=8)
            require(clients.returncode==0,'unverified Pi approval fallback; installation unchanged')
            check_bindings(tx/NAME/EXE)
            admission=lock(ROOT/'switch.lock','active approval; no changes made')
            procs=running()
            require(len(procs)==(0 if cold else 1),'expected one live panel or explicit cold transition')
            if procs:check(procs[0])
            require(spec['inputs']==inputs() and bundle(tx/NAME)==new,'source or package changed before quit')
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
                if procs:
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
                checkpoint('stopped')
                require(not running() and spec['inputs']==inputs() and bundle(tx/NAME)==new,'state changed before swap')
                require(watchdog.poll() is None,'lost recovery process')
                exchange(tx/NAME)
                checkpoint('swapped')
                require(bundle(APP)==new and bundle(tx/NAME)==old and verify(APP),'wrong version after swap')
                require(watchdog.poll() is None,'lost recovery process after swap')
                pid=start()
                checkpoint('started')
                require(inputs()==spec['inputs'].split(':')[0]+':'+new,'source or app changed during startup')
                check(pid)
                check_bindings(APP/EXE)
                require(watchdog.poll() is None, 'lost guardian during binding check')
                parent.sendall(b'C')
            finally:
                parent.close()
                if watchdog.wait(timeout=55)!=0:
                    # If the watchdog itself died, the surviving deployer still owns both locks.
                    restore(tx,old,new,bool(procs))
                    raise RuntimeError('recovery process failed; previous release restored')
            print('Verified release',new,'PID',pid,'backup:',tx/'backup'/NAME)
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
    action.add_argument('--apply',metavar='BUILD')
    action.add_argument('--guard',nargs=5,help=argparse.SUPPRESS)
    parser.add_argument('--cold',action='store_true',help='only if the app was already stopped; preserve that state on rollback')
    a=parser.parse_args()
    if a.inputs:print(inputs());return
    if a.guard:
        fd,folder,old,new,started=a.guard
        tx=Path(folder).resolve(strict=True)
        require(tx.parent==STATE.resolve() and tx.name.startswith('switch-'),'invalid transaction')
        guard(int(fd),tx,old,new,started=='1');return
    if a.upgrade:
        baseline=inputs()
        built=sp.run(['/bin/bash',str(HERE/'build.sh')],cwd=HERE,stdout=sp.PIPE,text=True,check=True,timeout=300)
        lines=[s[len('Built only: '):] for s in built.stdout.splitlines() if s.startswith('Built only: ')]
        require(len(lines)==1 and Path(lines[0]).name==NAME,'build did not produce one sealed bundle')
        require(baseline==inputs(),'sources or installed bundle changed during upgrade')
        a.apply=str(Path(lines[0]).parent)
    out=Path(a.apply or a.seal[0]).resolve(strict=True)
    require(out.parent==HERE and out.name.startswith('.build.'),'not a local private build')
    if a.seal:seal(out,a.seal[1])
    else:switch(out,a.cold)

if __name__=='__main__':main()
