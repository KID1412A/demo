"""Isolated macOS Codex rehearsal. Requires disposable HOME, no credentials, and a local GuardProbe binary."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import fcntl, json, os, pty, secrets, select, shutil, signal, struct, subprocess as sp, termios, threading, time, uuid

root=Path.cwd().resolve()
assert __debug__ and root.parent.name.startswith('ato-p8.') and root.parent.parent==Path('/tmp').resolve()
assert root==Path.home().resolve() and Path(os.environ['CODEX_HOME']).resolve()==root/'.codex'
assert not (root/'.codex').exists() and not any(k in os.environ for k in ('OPENAI_API_KEY','CODEX_API_KEY','OPENAI_BASE_URL'))
assert os.environ['HTTP_PROXY']==os.environ['HTTPS_PROXY']=='http://127.0.0.1:1'
os.umask(0o077)
v=Path(__file__).resolve().parents[1];provider=v/'Clients/codex'
for folder in ['project','.codex','bin','tmp']:(root/folder).mkdir(exist_ok=True)
for name in ('observer_entry.py','observer.zsh'):
    shutil.copy2(provider/name,root/'.codex'/name)
script=(provider/'statusline.py').read_text()
if os.environ.get('STALL')=='1':
    needle='        publish(slot, state)'
    assert script.count(needle)==1
    script=script.replace(needle, """        marker=Path.home()/('delay-'+str(slot))
        if marker.exists():
            marker.unlink()
            time.sleep(8)
""" +needle)
(root/'.codex/statusline.py').write_text(script)
requests=[]
class Local(BaseHTTPRequestHandler):
    def log_message(self,*args):pass
    def do_POST(self):
        if self.path!='/v1/responses':return self.send_error(404)
        data=self.rfile.read(int(self.headers.get('Content-Length','0')))
        requests.append((b'statusline_' in data, b'pilot-continue' in data, b'probe-old-B' in data))
        self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
        for phase in ('created','completed'):
            event='response.'+phase
            msg=dict(type=event,response=dict(id='resp_local',status=phase,output=[]))
            self.wfile.write(('event: '+event+'\ndata: '+json.dumps(msg)+'\n\n').encode())
    def do_GET(self):
        body=json.dumps({'object':'list','data':[{'id':'test-local','object':'model','owned_by':'local','created':1}]}).encode()
        self.send_response(200);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
server=ThreadingHTTPServer(('127.0.0.1',0),Local)
threading.Thread(target=server.serve_forever,daemon=True).start()
config=root/'.codex/config.toml'
conf=f'''model = "test-local"
model_provider = "localonly"
check_for_update_on_startup = false
[model_providers.localonly]
name = "Test local"
base_url = "http://127.0.0.1:{server.server_port}/v1"
wire_api = "responses"
requires_openai_auth = false
[projects."{root}/project"]
trust_level = "trusted"
[features]
daemon_updates = false
tui_extensions_statusline = true
[mcp_servers.claude_statusline]
omit_tools_from = ["code_mode", "direct", "deferred"]
command = "/usr/bin/python3"
args = ["-I","-u","{root}/.codex/statusline.py"]
[tui]
screen_reader_detection_done = true
terminal_title = []
status_line_provider = {{server = "claude_statusline", tool = "statusline"}}
'''
config.write_text(conf)
clients={};targets={k:str(uuid.uuid4()) for k in ('A','B')}
control=root/'.codex/app-server-control/app-server-control.sock'
registry=root/'Library/Caches/com.local.AgentTaskObserver'

def stop_updater():
    package=root/'.codex/packages/app-server-daemon/current/bin/codex'
    if not package.exists():return
    binary=package.resolve(strict=True)
    assert root/'.codex/packages/app-server-daemon/releases' in binary.parents
    for line in sp.check_output(['ps','-ww','-axo','pid=,comm='],text=True).splitlines():
        parts=line.strip().split(None,1)
        if len(parts)!=2 or parts[1]!=str(binary):continue
        pid=int(parts[0])
        argv=sp.run(['ps','-ww','-p',str(pid),'-o','args='],text=True,capture_output=True).stdout.strip()
        if argv==str(binary)+' app-server daemon pid-update-loop':
            os.kill(pid,signal.SIGTERM)
            print('Stopped private package updater')

def daemon(action):
    executable=os.environ.get('TEST_DAEMON_BINARY','codex') if action=='start' else 'codex'
    r=sp.run([executable,'app-server','daemon',action],capture_output=True,text=True,timeout=18)
    assert r.returncode==0,(action,r.returncode)
    if action=='version':
        info=json.loads(r.stdout)
        assert info['status']=='running' and info['socketPath']==str(control)
        return info

def setup():
    os.setsid();fcntl.ioctl(0,termios.TIOCSCTTY,0)

def spawn(k,thread=None):
    m,s=pty.openpty();fcntl.ioctl(s,termios.TIOCSWINSZ,struct.pack('HHHH',40,120,0,0))
    cmd=['/bin/zsh','-f','-i','-c','source "$HOME/.codex/observer.zsh"; codex "$@"','zsh']+(['resume',thread] if thread else ['probe-old-'+k])
    env=dict(os.environ,ITERM_SESSION_ID='w0:'+targets[k],TERM_SESSION_ID='w0:'+targets[k])
    child=sp.Popen(cmd,cwd=root/'project',env=env,stdin=s,stdout=s,stderr=s,preexec_fn=setup)
    clients[k]=[m,child,os.ttyname(s),b''];os.close(s)

def pump(seconds):
    until=time.monotonic()+seconds
    while time.monotonic()<until:
        fds={x[0]:x for x in clients.values() if x[1].poll() is None}
        if not fds:return
        for fd in select.select(list(fds),[],[],.06)[0]:
            try:data=os.read(fd,65536)
            except OSError:continue
            if not data:continue
            fds[fd][3]=(fds[fd][3]+data)[-64000:]
            if b'\x1b[6n' in data:os.write(fd,b'\x1b[1;1R')
            if b'\x1b]10;?' in data:os.write(fd,b'\x1b]10;rgb:ffff/ffff/ffff\x1b\\\x1b]11;rgb:0000/0000/0000\x1b\\')
            if b'id=startup/hooks' in data:raise RuntimeError('unexpected trust prompt')

def send(k,text):
    fd,p,_,_=clients[k];assert p.poll() is None
    os.write(fd,text.encode());pump(.46);os.write(fd,b'\r')

def wait(pred,why,seconds=14):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        pump(.16)
        if pred():return
    raise AssertionError(why)

def thread_for(label):
    paths=[x for x in (root/'.codex/sessions').rglob('rollout*.jsonl') if label in x.read_text()]
    assert len(paths)<=1,'more than one matching transcript'
    return paths[0].stem[-36:] if paths else None

def close(k):
    fd,p,_,_=clients[k]
    if p.poll() is None:send(k,'/exit')
    wait(lambda:p.poll() is not None,'timeout on native exit',12)
    os.close(fd);clients.pop(k)

def view(k):
    matches=[]
    for f in registry.glob('codex-[0-9]*.json'):
        x=json.loads(f.read_bytes())
        if x.get('terminalID')!=targets[k] or x.get('tty')!=clients[k][2]:continue
        try:
            if os.getpgid(x['pid'])==os.tcgetpgrp(clients[k][0]):matches.append(x)
        except ProcessLookupError:pass
    assert len(matches)<=1
    return matches[0] if matches else {}

def current(k, sid):
    x=view(k)
    if not x or x.get('sessionID')!=sid:return False
    f=registry/('codex-'+str(x['pid'])+'.json')
    lease=json.loads((registry/('codex-slot-'+str(x['slot'])+'.json')).read_bytes())
    return (x['tty']==clients[k][2] and x['terminalID']==targets[k] and
            all(x.get(z)==v for z,v in lease.items()) and x['epoch'] and
            clients[k][1].poll() is None and -1 <= time.time()-f.stat().st_mtime <= 4)

def native_recovery(k, expected, peer):
    """Exercise the real Codex dialogs only on this disposable test's own PTY."""
    import re
    fd,proc,tty,_=clients[k]
    ident=expected['sessionID']
    slot=expected['slot']
    config_before=config.read_bytes(),config.stat().st_mtime_ns,config.stat().st_ino
    profiles={f:f.read_bytes() for f in config.parent.glob('ato-frontend-*.config.toml')}
    selected=config.parent/f'ato-frontend-{slot}.config.toml'
    assert len(profiles)==2 and selected in profiles
    def screen():
        height,width,*_=struct.unpack('HHHH',fcntl.ioctl(fd,termios.TIOCGWINSZ,bytes(8)))
        fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',height,115,0,0))
        pump(.18)
        clients[k][3]=b''
        fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',height,120,0,0))
        pump(.65)
        raw=clients[k][3]
        data=re.sub(rb'\x1b\[[\d;:?]*[a-zA-Z]|\x1b\][^\x07\x1b]+(?:\x07|\x1b\\)',b'',raw)
        return ' '.join(data.decode('utf8','replace').split()).removesuffix('⚠ 1 warning · f2 to view').rstrip()
    disabled=r'› Ask Codex to do anything Status line timed out · /statusline *← for agents · \? for shortcuts$'
    draft=b'UNSENT_TEST_DRAFT'
    os.write(fd,draft);pump(.6)
    state=screen()
    assert draft.decode() in state and not re.search(disabled,state)
    assert not re.search(disabled,state.replace(draft.decode(),'other'))
    # Remove only the synthetic characters this disposable PTY just echoed.
    os.write(fd,b'\x7f'*len(draft));pump(.6)
    print('PASS editor with unsent draft does not qualify for recovery')
    # Run the actual Swift page matcher, foreground lookup and transition logic.
    # An independent terminal emulator decodes full Codex redraws (synthetic data).
    import base64
    probe=root.parent/'GuardProbe'
    assert probe.is_file()
    expected_keys=[b'/status',b'\r',b'\x1b[C',b'\x1b[C',b'\x1b',b'/statusline',b'\r',b'\r',b'\r',b'\x1b']
    with sp.Popen(['node','--disable-warning=MODULE_TYPELESS_PACKAGE_JSON',str(v/'Tests/Screen.mjs'),os.environ['XTERM_MODULE']],stdin=sp.PIPE,stdout=sp.PIPE,text=True) as emulator, \
         sp.Popen([probe],stdin=sp.PIPE,stdout=sp.PIPE,text=True) as runner:
        print(json.dumps(expected),file=runner.stdin,flush=True)
        written=0
        try:
            for i in range(32):
                msg=runner.stdout.readline().strip()
                if msg=='DONE':break
                assert proc.poll() is None and unchanged('A',peer)
                if msg=='READ':
                    assert view(k)['instance']==expected['instance']
                    screen()
                    height,width,*_=struct.unpack('HHHH',fcntl.ioctl(fd,termios.TIOCGWINSZ,bytes(8)))
                    print(json.dumps(dict(height=height,width=width,bytes=base64.b64encode(clients[k][3]).decode())),file=emulator.stdin,flush=True)
                    rendered=json.loads(emulator.stdout.readline())
                    (root/f'frame-{i:02}').write_text(rendered)
                    print(base64.b64encode(rendered.encode()).decode(),file=runner.stdin,flush=True)
                elif msg.startswith('KEY '):
                    key=base64.b64decode(msg[4:])
                    assert key==expected_keys[written]
                    if written==5:print('PASS independent /status verified the exact native foreground ID')
                    os.write(fd,key)
                    written+=1
                    print('OK',file=runner.stdin,flush=True)
                else:raise AssertionError(('unexpected recovery output',msg,written,runner.poll()))
            assert msg=='DONE' and written==len(expected_keys) and runner.wait(4)==0
        finally:
            runner.stdin.close()
            emulator.stdin.close()
    wait(lambda:current(k,ident),'no confirmed registration after provider recovery')
    assert view(k)['epoch']!=expected['epoch']
    assert config_before==(config.read_bytes(),config.stat().st_mtime_ns,config.stat().st_ino)
    assert all(f.read_bytes()==before for f,before in profiles.items() if f!=selected)
    assert unchanged('A',peer) and proc.poll() is None
    print('PASS same front recovered, no global config write, peer unchanged, old epoch invalid')

def unchanged(k, original):
    x=view(k)
    return current(k,original['sessionID']) and x['instance']==original['instance'] and x['epoch']==original['epoch']

try:
    assert not control.exists();daemon('start');before=daemon('version');inode=control.stat().st_ino
    print('Private daemon',before.get('appServerVersion'))
    spawn('A');spawn('B')
    for k in clients:
        wait(lambda:thread_for('probe-old-'+k) and current(k,thread_for('probe-old-'+k)), 'missing initial registration '+k,23)
    a,b=view('A'),view('B');sid=b['sessionID']
    assert a['sessionID']!=sid and a['slot']!=b['slot'] and a['instance']!=b['instance']
    assert not any(x[0] for x in requests)
    print('PASS distinct sessions and slots on concurrent native startup')
    pump(1)
    send('B','/new');wait(lambda:view('B').get('sessionID','') not in ('',sid),'blank transition')
    assert unchanged('A',a)
    send('B','/resume '+sid);wait(lambda:current('B',sid) and view('B')['epoch']!=b['epoch'],'back to original')
    send('B','pilot-continue');wait(lambda:thread_for('pilot-continue')==sid,'continued in wrong session');pump(1)
    assert unchanged('A',a) and any(new and prev for exposed,new,prev in requests)
    print('PASS blank /new, exact /resume and original context')
    b=view('B')
    if os.environ.get('STALL')=='1':
        marker=root/('delay-'+str(b['slot']));marker.touch()
        wait(lambda:not marker.exists(),'missing fault injection')
        stamp=registry/('codex-'+str(b['pid'])+'.json')
        t0=time.monotonic()
        for until in (5,9,11,18,28):
            pump(max(0,until-(time.monotonic()-t0)))
            assert unchanged('A',a)
            assert not current('B',sid), 'stalled RPC revived the old route'
            if until >= 9:assert view('B')['epoch']=='' and view('B')['sessionID']==''
            print('PASS stale route blocked after',until,'s; peer remains live')
        send('B','native-before-new');wait(lambda:thread_for('native-before-new')==sid,'lost native message');pump(6)
        print('After native message registered:',current('B',sid),'age:',round(time.time()-stamp.stat().st_mtime,2))
        assert not current('B',sid)
        request_count=len(requests)
        original_files=set((root/'.codex/sessions').rglob('rollout*.jsonl'))
        native_recovery('B',b,a)
        pump(7)
        assert current('B',sid) and unchanged('A',a)
        assert request_count==len(requests) and original_files==set((root/'.codex/sessions').rglob('rollout*.jsonl'))
        print('PASS no model request, no /new, no /resume and no new history during recovery')
        send('B','native-after-fault');wait(lambda:thread_for('native-after-fault')==sid,'lost native continuation');pump(2)
        print('PASS native dialogue after injected timeout; observer refreshed:',current('B',sid))
    else:
        pump(18)
        assert unchanged('B',b) and unchanged('A',a)
        print('PASS two idle leases renewed')
    close('B');assert unchanged('A',a)
    spawn('B',sid)
    wait(lambda:current('B',sid),'registration after close and reopen',23)
    assert view('B')['instance']!=b['instance'] and view('B')['epoch']!=b['epoch'] and unchanged('A',a)
    print('PASS normal exit and original SID restore with new instance; slot reused:',view('B')['slot']==b['slot'])
    assert control.stat().st_ino==inode and daemon('version')==before
    assert not any(x[0] for x in requests)
    print('PASS unchanged shared daemon, no tools in model traffic')

finally:
    failed_close=False
    import sys
    original_error = sys.exc_info()[0] is not None
    for key in list(clients):
        if original_error and key=='B':
            # Do not type /exit into a modal or append it to a draft.
            os.close(clients.pop(key)[0])
            continue
        try:
            close(key)
        except Exception:
            os.close(clients.pop(key)[0])
            print('Disposable test PTY detached after unexpected screen')
            failed_close=True
    if control.is_socket():
        daemon('version');daemon('stop');print('Stopped verified private daemon only')
    assert not control.is_socket()
    stop_updater()
    server.shutdown();server.server_close()
    assert not failed_close, 'test frontend did not close normally'
