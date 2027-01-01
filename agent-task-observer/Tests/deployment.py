"""Run with ATO_LAB set to a private /private/tmp/ato-safe.* tree and ATO_PORT to a free port."""
from pathlib import Path
import contextlib, hashlib, json, os, plistlib, shutil, signal, subprocess as sp, sys, tempfile, time, urllib.parse

src=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(src))
import deploy as d

assert __debug__ and d.LAB and d.APP.parent == d.base/'Applications'
assert d.HOME.resolve()==d.base/'home' and d.PORT!=17865
root=d.base
os.umask(0o077)

def fixture(label,mode='normal'):
    folder=Path(tempfile.mkdtemp(prefix='.build.',dir=src))
    app=folder/d.NAME
    shutil.copytree(root/'template',app)
    shutil.copy2(root/'Fixture',app/d.EXE)
    info=app/'Contents/Info.plist'
    obj=plistlib.loads(info.read_bytes())
    obj.update(FixtureMode=mode,FixtureLabel=label)
    (app/d.RECEIPT).write_text(json.dumps(d.receipt(),sort_keys=True))
    info.write_bytes(plistlib.dumps(obj))
    d.run('/usr/bin/codesign','--force','--deep','--sign','-',app)
    d.seal(folder,d.inputs())
    return folder


def current():return d.bundle(d.APP)

def health(expected):
    assert current()==expected
    procs=d.running();assert len(procs)==1,procs
    d.check(procs[0]);return procs[0]

def command(out, *flags):
    return [sys.executable,'-I',str(src/'deploy.py'),'--apply',str(out),*flags]

def expect_failure(fn, marker=None):
    try:fn()
    except (RuntimeError,sp.CalledProcessError) as e:
        if marker:assert marker in str(e),str(e)
        return
    raise AssertionError('expected rejection')

def api(path, body=None):
    import http.client
    assert d.PORT>20000 and d.LAB
    c=http.client.HTTPConnection('127.0.0.1',d.PORT,timeout=3)
    try:
        headers={'Authorization':'Bearer '+(d.ROOT/'web.token').read_text().strip(),'Content-Type':'application/json'}
        c.request('POST' if body else 'GET',path,body=json.dumps(body) if body else None,headers=headers)
        res=c.getresponse();assert res.status==200
        return json.loads(res.read())
    finally:c.close()

def snapshot():return api('/api/snapshot')['tasks']

def continuity():
    tasks=snapshot()
    assert [(t['sessionId'],t['pinned']) for t in tasks]==[('sample-session',True),('history',False)]
    assert not any(t['approvals'] for t in tasks)
    assert [m['text'] for m in api('/api/history?kind=pi&sid=history')['messages']]==['first','second']
    req=hook()
    try:
        wait(lambda:bool(snapshot()[0]['approvals']),5)
        assert not snapshot()[1]['approvals']
    finally:
        if req.poll() is None:req.terminate()
        req.wait(timeout=5)
    wait(lambda:not snapshot()[0]['approvals'])

def hook():
    p=sp.Popen([d.APP/d.EXE,'--permission-hook','codex'],env=d.ENV,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.DEVNULL)
    p.stdin.write(json.dumps(dict(session_id='sample-session',hook_event_name='PermissionRequest',tool_name='Bash',cwd='/synthetic',tool_input={'command':'echo synthetic'})).encode());p.stdin.close()
    return p

def wait(predicate,limit=24):
    end=time.monotonic()+limit
    while time.monotonic()<end:
        if predicate():return
        time.sleep(.12)
    raise AssertionError('deadline expired')

def worker(out,phase):
    def step(value):
        if value!=phase:return
        if value=='staged':
            (root/'ready').touch()
            wait(lambda:(root/'release').exists())
        else:
            # Only this disposable test deployer is killed. The watchdog runs in another session.
            os.kill(os.getpid(),signal.SIGKILL)
    try:d.switch(out,checkpoint=step)
    except RuntimeError as e:
        if phase!='staged' or 'active approval' not in str(e):raise
        raise SystemExit(31)

def subprocess_worker(out,phase):
    return sp.Popen([sys.executable,'-I',str(Path(__file__).resolve()),'worker',str(out),phase],start_new_session=True)

def raw_request(method, path, body=None, headers=None):
    import http.client
    c=http.client.HTTPConnection('127.0.0.1',d.PORT,timeout=3)
    try:
        c.request(method,path,body=body,headers=headers or {})
        res=c.getresponse();return res.status,res.read()
    finally:c.close()

def web_security(pid):
    tok=(d.ROOT/'web.token').read_text().strip()
    code,_=raw_request('GET','/?a=1&a=2')
    assert code==200,code
    code,_=raw_request('GET','/api/snapshot?token='+tok)
    assert code==401,code
    code,_=raw_request('GET','/api/sessions?token='+tok)
    assert code==401,code
    assert isinstance(api('/api/sessions')['sessions'], list)
    print('PASS history catalog requires Authorization, accepts current token', flush=True)
    pair_url=(d.HOME/'pair-url').read_text().strip()
    pair_code=urllib.parse.parse_qs(urllib.parse.urlparse(pair_url).query)['pair'][0]
    body=json.dumps({'code':pair_code})
    code,reply=raw_request('POST','/api/pair',body=body,headers={'Content-Type':'application/json'})
    assert code==200 and json.loads(reply)['token']==tok,(code,reply)
    code,_=raw_request('POST','/api/pair',body=body,headers={'Content-Type':'application/json'})
    assert code==401,code
    # Remote token rotation: requires Bearer, persists atomically, grants grace until first new-token use.
    code,_=raw_request('POST','/api/token/rotate',body='{}',headers={'Content-Type':'application/json'})
    assert code==401,code
    code,_=raw_request('POST','/api/token/rotate',body='{}',headers={'Authorization':'Bearer wrong','Content-Type':'application/json'})
    assert code==401,code
    code,reply=raw_request('POST','/api/token/rotate',body='{}',headers={'Authorization':'Bearer '+tok,'Content-Type':'application/json'})
    assert code==200,(code,reply)
    rotated=json.loads(reply)
    new_tok=rotated.get('token','')
    assert rotated.get('ok') is True and len(new_tok)==32 and new_tok!=tok,rotated
    assert (d.ROOT/'web.token').read_text().strip()==new_tok
    # Before new token is used, old token still works during grace window (prevents lockout on dropped response).
    code,_=raw_request('GET','/api/snapshot',headers={'Authorization':'Bearer '+tok})
    assert code==200,code
    # First authorized request with new token succeeds and immediately revokes the grace old token.
    code,_=raw_request('GET','/api/snapshot',headers={'Authorization':'Bearer '+new_tok})
    assert code==200,code
    code,_=raw_request('GET','/api/snapshot',headers={'Authorization':'Bearer '+tok})
    assert code==401,code
    assert d.same_process(pid) and snapshot()[0]['approvals']==[]
    print('PASS duplicate query safe, token-in-URL rejected, pair code single-use, remote token rotate + grace confirm',flush=True)

def smoke():
    assert not d.APP.exists()
    shutil.copytree(root/'template',d.APP)
    shutil.copy2(root/'Fixture',d.APP/d.EXE)
    info=d.APP/'Contents/Info.plist'
    obj=plistlib.loads(info.read_bytes());del obj['ObserverDeploymentProtocol']
    info.write_bytes(plistlib.dumps(obj));d.run('/usr/bin/codesign','--force','--deep','--sign','-',d.APP)
    old=current();a=fixture('A')
    # This signed fixture simulates an old panel with no deployment-protocol marker.
    assert not d.ROOT.parent.exists(), 'expected a fresh HOME before first panel launch'
    pid=d.start()
    sockets=sp.check_output(['/usr/sbin/lsof','-nP','-a','-p',str(pid),f'-iTCP:{d.PORT}',
                             '-sTCP:LISTEN','-Fn'],text=True,timeout=5)
    listeners=[line[1:] for line in sockets.splitlines() if line.startswith('n')]
    assert listeners==[f'127.0.0.1:{d.PORT}'],listeners
    print('PASS fixture listens only on loopback',flush=True)
    assert (d.ROOT/'panel.sock').is_socket() and d.ROOT.stat().st_mode & 0o777 == 0o700
    print('PASS cold start without Library/Caches, legacy listener and Web ready',flush=True)
    web_security(pid)
    marker=d.HOME/'unbound';marker.touch()
    expect_failure(lambda:d.switch(a),'unverified foreground bindings')
    marker.unlink()
    client=d.HOME/d.CLIENTS['pi/lib/observer.ts']
    original=client.read_bytes()
    try:
        client.write_bytes(original+b'// simulated parallel change')
        expect_failure(lambda:d.switch(a),'client not ready')
    finally:client.write_bytes(original)
    assert health(old)==pid
    print('PASS unverified foreground and client drift stop before quit',flush=True)
    active=d.HOME/'active-pi';active.touch()
    capability=d.ROOT.parent/'com.local.AgentTaskObserver'/('fallback-'+str(os.getpid()))
    capability.parent.mkdir(exist_ok=True)
    expect_failure(lambda:d.switch(a),'unverified Pi approval fallback')
    capability.write_text('terminal-v1');os.utime(capability,(1,1))
    expect_failure(lambda:d.switch(a),'unverified Pi approval fallback')
    assert health(old)==pid
    capability.write_text('terminal-v1')
    expect_failure(lambda:d.switch(a,cold=True),'expected one live panel')
    active.unlink();capability.unlink()
    print('PASS unknown or recycled Pi rejected before quit; active capability accepted',flush=True)
    assert health(old)==pid
    for phase in ('parked','stopped','swapped','started'):
        prior=set(d.STATE.iterdir());worker_process=subprocess_worker(a,phase)
        assert worker_process.wait(timeout=45)==-signal.SIGKILL
        tx,=set(d.STATE.iterdir())-prior
        wait(lambda:'RESTORED' in (tx/'recovery.log').read_text(),44)
        restored=health(old)
        assert (restored==pid)==(phase=='parked')
        assert not list(d.ROOT.glob('*.parked'))
        pid=restored
        print('PASS first upgrade interrupted at',phase,'legacy running and checked',flush=True)
    for mode in ('crash','webOnly'):
        broken=fixture('bad-first-'+mode,mode)
        expect_failure(lambda:d.switch(broken),'exited' if mode=='crash' else 'health failed')
        pid=health(old)
        print('PASS first upgrade',mode,'restored old app and restarted it',flush=True)
    # Exercise the actual build.sh -> seal -> switch CLI in a single process tree. Only
    # the test tree uses a delegate with synthetic tasks and a loopback-only test port.
    assert src == root/'src'
    entry=src/'AppMain.swift'
    original=entry.read_bytes()
    try:
        entry.write_text((root/'Entry.swift').read_text()+'\n'+(src/'Tests/DeployFixture.swift').read_text())
        result=sp.run([sys.executable,'-I',str(src/'deploy.py'),'--upgrade'],stdin=sp.DEVNULL,check=True,timeout=330)
    finally:entry.write_bytes(original)
    assert current()!=old and d.verify(d.APP)
    assert health(current())!=pid
    pid=health(current());print('PASS one invocation from running legacy panel through build, launch and Web + signed health',flush=True)
    assert snapshot()[0]['approvals']==[]
    d.stop(pid)
    assert not d.running()
    print('PASS normal termination',flush=True)


def heartbeat(pid):
    assert d.LAB and d.running()==[pid] and d.same_process(pid)
    helper=sp.Popen([d.APP/d.EXE,'--permission-hook','pi'],env=d.ENV,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.DEVNULL)
    helper.stdin.write(json.dumps(dict(session_id='history',hook_event_name='PermissionRequest',tool_name='example',cwd='/synthetic',tool_input={'risk':'mock','operation':'synthetic'})).encode())
    helper.stdin.close()
    def requests():
        tasks=snapshot()
        pi,=[t for t in tasks if (t['agentKind'],t['sessionId'])==('pi','history')]
        assert all(not t['approvals'] for t in tasks if t is not pi)
        return pi['approvals']
    try:
        wait(lambda:bool(requests()),5)
        original=requests()
        assert len(original)==1
        time.sleep(11.5)
        assert helper.poll() is None and requests()==original
        print('PASS pending decision over 10 seconds kept alive without duplicate',flush=True)
        assert d.same_process(pid) and set(d.running())=={pid,helper.pid}
        # Freeze only the private test panel, leaving its socket connected.
        os.kill(pid,signal.SIGSTOP)
        try:
            assert helper.wait(timeout=15)==0 and helper.stdout.read()==b'terminal'
        finally:os.kill(pid,signal.SIGCONT)
        wait(lambda:not requests(),6)
        print('PASS stalled connected panel handed off to terminal without an allow',flush=True)
    finally:
        if helper.poll() is None:helper.terminate()
        helper.wait(timeout=5)


def run_all():
    assert not d.running() and d.verify(d.APP)
    pid=d.start();old=current();out=fixture('B');new=d.bundle(out/d.NAME)
    assert new!=old
    heartbeat(pid)
    assert health(old)==pid
    history=d.HOME/'.pi/agent/sessions/project/mock_history.jsonl'
    history.parent.mkdir(parents=True)
    history.write_text(''.join(json.dumps(dict(type='message',message=dict(role='assistant',content=msg)))+'\n' for msg in ('first','second')))
    assert api('/api/pin',dict(agentKind='codex',sessionId='sample-session',pinned=True))['ok']
    files=[history,d.HOME/'Library/Application Support/AgentTaskObserver/pinned-sessions.json',d.ROOT/'web.token']
    initial=[f.read_bytes() for f in files]
    # Same bundle ID but a different code signature must be rejected by the real bridge.
    expect_failure(lambda:d.run(out/d.NAME/d.EXE,'--approval-health',str(pid)))
    expect_failure(lambda:d.run(d.APP/d.EXE,'--approval-health',str(pid+1)))
    assert health(old)==pid
    print('PASS wrong signed peer and wrong process rejected',flush=True)
    # Reproduce the old failure (running image A, disk image B) in the sandbox only.
    d.exchange(out/d.NAME)
    try:
        assert not d.same_process(pid)
        expect_failure(lambda:d.run(d.APP/d.EXE,'--approval-health',str(pid)))
        assert snapshot()[0]['sessionId']=='sample-session'
    finally:d.exchange(out/d.NAME)
    assert health(old)==pid
    print('PASS live/disk split detected despite working Web and visible task',flush=True)
    from unittest.mock import patch
    real_popen=sp.Popen
    def no_guard(*args,**kwargs):
        if '--guard' in args[0]:raise OSError('test: unavailable guardian')
        return real_popen(*args,**kwargs)
    with patch.object(sp,'Popen',no_guard):
        try:d.switch(out)
        except OSError as e:assert 'unavailable guardian' in str(e)
        else:raise AssertionError('switched without guard')
    assert health(old)==pid
    print('PASS missing guardian prevents shutdown',flush=True)
    req=hook()
    try:
        wait(lambda:bool(snapshot()[0]['approvals']),6)
        original=snapshot()[0]['approvals']
        expect_failure(lambda:d.switch(out),'active approval')
        assert set(d.running())=={pid,req.pid} and current()==old and req.poll() is None
        assert snapshot()[0]['approvals']==original and d.same_process(pid)
    finally:
        if req.poll() is None:req.terminate()
        req.wait(timeout=5)
    wait(lambda:not snapshot()[0]['approvals'])
    assert health(old)==pid
    print('PASS pending synthetic approval prevents update without interruption',flush=True)
    for n in ['ready','release']:(root/n).unlink(missing_ok=True)
    proc=subprocess_worker(out,'staged')
    try:
        wait(lambda:(root/'ready').exists(),9)
        result=sp.run(command(out),capture_output=True,timeout=7)
        assert result.returncode and b'another deployment' in result.stderr
        req=hook();wait(lambda:bool(snapshot()[0]['approvals']),6)
        original=snapshot()[0]['approvals']
        (root/'release').touch();assert proc.wait(timeout=8)==31
        assert req.poll() is None and set(d.running())=={pid,req.pid}
        assert snapshot()[0]['approvals']==original and d.same_process(pid) and current()==old
    finally:
        (root/'release').touch()
        if req.poll() is None:req.terminate()
        req.wait(timeout=4);proc.wait(timeout=15)
    wait(lambda:not snapshot()[0]['approvals'])
    assert health(old)==pid
    print('PASS concurrent deployment + approval arriving during staging',flush=True)
    def conflict(phase):
        if phase=='staged':(src/'ConcurrentFixture.swift').write_text('// synthetic concurrent change\n')
    assert not (src/'ConcurrentFixture.swift').exists()
    try:expect_failure(lambda:d.switch(out,checkpoint=conflict),'source or package changed')
    finally:(src/'ConcurrentFixture.swift').unlink(missing_ok=True)
    assert health(old)==pid
    print('PASS concurrent source change aborts before quit',flush=True)
    guard=[]
    def record(*args,**kwargs):
        p=real_popen(*args,**kwargs)
        if '--guard' in args[0]:guard.append(p)
        return p
    def lose_watchdog(phase):
        if phase=='swapped':
            assert len(guard)==1
            guard[0].kill();guard[0].wait(timeout=5)
    with patch.object(sp,'Popen',record):
        expect_failure(lambda:d.switch(out,checkpoint=lose_watchdog),'previous release restored')
    pid=health(old)
    print('PASS watchdog killed; deployer independently rolled back',flush=True)
    for phase in ['stopped','swapped','started']:
        prior=set(d.STATE.iterdir());proc=subprocess_worker(out,phase)
        assert proc.wait(timeout=40)==-signal.SIGKILL
        paths=list(set(d.STATE.iterdir())-prior);assert len(paths)==1
        log=paths[0]/'recovery.log'
        wait(lambda:'RESTORED' in log.read_text(),44)
        pid=health(old)
        continuity()
        print('PASS SIGKILL at',phase,'restored',pid,'history/pins/approval intact',flush=True)
    for mode in ['crash','webOnly']:
        broken=fixture(mode,mode)
        expect_failure(lambda:d.switch(broken),'exited' if mode=='crash' else 'health failed')
        pid=health(old)
        continuity()
        print('PASS',mode,'automatic rollback with healthy old version',pid,flush=True)
    marker=d.HOME/'unbound'
    def lose_binding(phase):
        if phase=='started': marker.touch()
    try:
        expect_failure(lambda:d.switch(out,checkpoint=lose_binding),'unverified foreground bindings')
    finally:marker.unlink(missing_ok=True)
    pid=health(old);continuity()
    print('PASS foreground lost during startup rolls back with history and approval',flush=True)
    def during(phase):
        if phase!='swapped':return
        p=hook();assert p.wait(timeout=5)==0
        denied=json.loads(p.stdout.read())['hookSpecificOutput']['decision']['behavior']
        assert denied=='deny'
    d.switch(out,checkpoint=during)
    pid=health(new);assert not snapshot()[0]['approvals']
    continuity()
    assert [f.read_bytes() for f in files]==initial
    print('PASS late approval safely rejected, successful switch',pid,flush=True)
    print('PASS previous pins, separate Pi history and Web credential byte-identical',flush=True)
    expect_failure(lambda:d.switch(out),'stale build')
    assert health(new)==pid
    d.stop(pid)
    time.sleep(.6)
    assert not d.running()
    expect_failure(lambda:d.switch(fixture('C')),'expected one live panel')
    assert not d.running() and current()==new
    print('PASS stale release rejected and deliberate quit preserved',flush=True)


def client_worker(out, phase):
    # Never terminate a real user process. Only this disposable worker can reach this branch.
    assert src==root/'src' and d.APP.parent==root/'Applications'
    def interrupt(at):
        if at==phase:os.kill(os.getpid(),signal.SIGKILL)
    d.switch(out,plan=d.plan_clients('install',shell=True),checkpoint=interrupt)


def client_tests():
    assert src==root/'src' and not d.APP.exists() and not d.running()
    # A timeout may only repeat read-only checks on the same process.
    from unittest.mock import patch
    import socket
    with patch.object(d,'check',side_effect=[socket.timeout(),None,None]) as checks, \
         patch.object(d,'running',return_value=[9123]),patch.object(d,'same_process',return_value=True):
        d.confirm_restored(9123)
        assert checks.call_count==3
    with patch.object(d,'check',side_effect=socket.timeout()) as checks, \
         patch.object(d,'running',return_value=[9124]):
        try:d.confirm_restored(9123)
        except socket.timeout:pass
        else:raise AssertionError('unexpected retry after PID changed')
        assert checks.call_count==1
    print('PASS rollback retries only transient timeouts on a verified unchanged PID',flush=True)

    cli=[sys.executable,'-I','-B',str(src/'deploy.py')]
    def invoke(*args, fails=False):
        result=sp.run(cli+list(args),text=True,capture_output=True,timeout=320)
        assert bool(result.returncode)==fails,(result.returncode,result.stderr[-600:])
        return result.stdout+result.stderr
    def preview(*args):
        status=invoke(*args,'--dry-run')
        assert 'Plan: ' in status
        return status.split('Plan: ')[-1].strip()

    # Replace only the private copy's GUI entry; all builds use the synthetic panel.
    (src/'AppMain.swift').write_text((root/'Entry.swift').read_text()+'\n'+(src/'Tests/DeployFixture.swift').read_text())
    shell=d.HOME/'.zshrc'
    shell.write_text('# unrelated local settings')
    original=shell.read_bytes()
    plan=preview('--install','--with-shell')
    assert not d.APP.exists() and not d.STATE.exists() and shell.read_bytes()==original
    shell.write_bytes(original+b'\n# concurrent')
    assert 'stale' in invoke('--install','--with-shell','--confirm',plan,fails=True)
    shell.write_bytes(b'alias codex=custom\n')
    assert 'conflict' in invoke('--install','--with-shell','--dry-run',fails=True)
    shell.write_bytes(original)
    client=d.HOME/d.CLIENTS['pi/lib/observer.ts']
    client.parent.mkdir(parents=True)
    client.symlink_to(shell)
    assert 'refusing link' in invoke('--install','--dry-run',fails=True)
    client.unlink()
    os.link(shell,client)
    assert 'refusing link' in invoke('--install','--dry-run',fails=True)
    client.unlink()
    print('PASS preview, stale plan, shell conflict and hostile client paths',flush=True)
    # Simulate a crash before and after publication. No initial app or client must remain.
    out=fixture('fresh')
    for phase in ('client:codex/statusline.py','swapped','started'):
        prior=set(d.STATE.glob('switch-*'))
        proc=sp.Popen([sys.executable,'-I',str(Path(__file__).resolve()),'client-worker',str(out),phase],
                      start_new_session=True)
        assert proc.wait(timeout=55)==-signal.SIGKILL
        tx,=set(d.STATE.glob('switch-*'))-prior
        wait(lambda:'RESTORED' in (tx/'recovery.log').read_text(),50)
        assert not d.APP.exists() and not d.running() and shell.read_bytes()==original
        assert not any((d.HOME/p).exists() for p in d.CLIENTS.values())
        print('PASS interrupted first install rollback:',phase,flush=True)
    bad=fixture('bad','crash')
    expect_failure(lambda:d.switch(bad,plan=d.plan_clients('install',shell=True)),'exited')
    assert not d.APP.exists() and shell.read_bytes()==original
    args=['--install','--with-shell']
    invoke(*args,'--confirm',preview(*args))
    release=current();pid=health(release)
    assert shell.read_bytes()==d.append_shell(original)
    assert 'no files changed' in invoke(*args,'--confirm',preview(*args))
    assert health(release)==pid and shell.read_bytes().count(b'observer.zsh')==2
    assert 'Config: check' in invoke('--doctor',fails=True)
    print('PASS CLI install, duplicate install is a no-op, missing config reported',flush=True)

    repair=['--repair-clients']
    original_client=client.read_bytes()
    client.unlink()
    invoke(*repair,'--confirm',preview(*repair))
    assert client.read_bytes()==original_client and health(release)==pid
    client.write_bytes(b'customized\n')
    assert 'conflict' in invoke(*repair,'--dry-run',fails=True)
    replace=repair+['--replace-client','pi/lib/observer.ts']
    stale=preview(*replace)
    client.write_bytes(b'new user edit\n')
    assert 'stale' in invoke(*replace,'--confirm',stale,fails=True)
    def fail(phase):
        if phase=='client:pi/lib/observer.ts':raise RuntimeError('repair interruption')
    expect_failure(lambda:d.switch(None,plan=d.plan_clients('repair',['pi/lib/observer.ts']),checkpoint=fail),
                   'repair interruption')
    assert client.read_bytes()==b'new user edit\n' and health(release)==pid
    invoke(*replace,'--confirm',preview(*replace))
    assert client.read_bytes()==original_client and health(release)==pid
    print('PASS explicit repair, stale overwrite rejected, client-only rollback keeps PID',flush=True)

    source=src/'Clients/pi/lib/observer.ts'
    source.write_bytes(original_client+b'\n// isolated candidate\n')
    assert 'cannot prove' in invoke(*repair,'--dry-run',fails=True)
    plan=d.plan_clients('upgrade')
    assert next(row for row in plan['rows'] if row['name']=='pi/lib/observer.ts')['status']=='previous release'
    bad=fixture('upgrade-crash','crash')
    expect_failure(lambda:d.switch(bad,plan=plan),'exited')
    assert client.read_bytes()==original_client and health(release)!=pid
    good=fixture('coordinated')
    d.switch(good,plan=d.plan_clients('upgrade'))
    assert client.read_bytes()==source.read_bytes()
    pid=health(current())
    assert 'No foreground sessions verified' in invoke('--doctor',fails=True)
    def write(rel,value):
        path=d.HOME/rel
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text(value)
        return path
    for kind,rel in [('codex','.codex/hooks.json'),('claude','.claude/settings.json')]:
        command='/Applications/AgentTaskObserver.app/Contents/MacOS/AgentTaskObserver --permission-hook '+kind
        write(rel,json.dumps(dict(hooks=dict(PermissionRequest=[dict(hooks=[dict(command=command)])]))))
    write('.config/iterm2/it2','').chmod(0o700)
    write('.pi/agent/extensions/prompt.ts','import "./lib/observer.ts";')
    write('.pi/agent/extensions/approval-gate.ts','AgentTaskObserver')
    for leaf in ('reporting.ts','outcomes.ts','catpaw-response.ts'):
        write('.pi/agent/extensions/lib/'+leaf,'// test')
    plugin='.config/opencode/plugins/claude-statusline/'
    write('.config/opencode/cli.json',json.dumps(dict(plugins=[dict(package='./plugins/claude-statusline')])))
    write(plugin+'package.json',json.dumps(dict(exports={'./tui':'./tui.tsx'})))
    for rel in (plugin+'observer-approvals.mjs',plugin+'session-state.mjs','.config/opencode/scripts/statusline.mjs'):
        write(rel,'// test')
    config='[mcp_servers.claude_statusline]\nargs = ["-I","-u","%s/.codex/statusline.py"]\n'
    write('.codex/config.toml',config % '/wrong-home')
    assert 'Codex statusline path' in invoke('--doctor',fails=True)
    write('.codex/config.toml',config % d.HOME)
    assert 'No foreground sessions verified' in invoke('--doctor')
    print('PASS HOME-sensitive entry checks, no fabricated foreground coverage',flush=True)
    d.stop(pid)
    print('PASS client/version mismatch, coordinated upgrade failure rollback and success',flush=True)


def isolated_clients():
    # This second lab has no app, previous client files, preferences or live session.
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='ato-safe.') as tmp:
        blank=Path(tmp).resolve()
        for folder in ('home','tmp','Applications','src'):
            (blank/folder).mkdir(mode=0o700)
        for item in ('template','Fixture','Entry.swift'):
            (shutil.copytree if (root/item).is_dir() else shutil.copy2)(root/item,blank/item)
        for item in src.iterdir():
            if item.name in ('Clients','Tests'):
                shutil.copytree(item,blank/'src'/item.name)
            elif item.is_file() and not item.name.startswith('.'):
                shutil.copy2(item,blank/'src'/item.name)
        env=dict(os.environ,ATO_LAB=str(blank),HOME=str(blank/'home'),
                 CFFIXED_USER_HOME=str(blank/'home'),TMPDIR=str(blank/'tmp')+'/')
        sp.run([sys.executable,'-I','-B','-u','Tests/deployment.py','clients'],
               env=env,cwd=blank/'src',timeout=540,check=True)

if __name__=='__main__':
    if sys.argv[1]=='client-worker':client_worker(Path(sys.argv[2]),sys.argv[3])
    elif sys.argv[1]=='clients':client_tests()
    elif sys.argv[1]=='isolated-clients':isolated_clients()
    elif sys.argv[1]=='worker':worker(Path(sys.argv[2]),sys.argv[3])
    elif sys.argv[1]=='smoke':smoke()
    elif sys.argv[1]=='all':run_all()
    else:raise SystemExit(64)
