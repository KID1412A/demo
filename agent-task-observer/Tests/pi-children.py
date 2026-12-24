"""macOS: real terminal/process-group and signed hook transport, no live model or user approvals."""
import os, pathlib, pty, subprocess, tempfile, shutil, sys, signal, time, select

src = pathlib.Path(__file__).resolve().parents[1]
gate = pathlib.Path.home()/'.pi/agent/extensions/approval-gate.ts'
assert gate.is_file()
swift = r'''
// Same-file extension lets the probe exercise the private production process scanner.
extension DataCollector {
    static func probe(_ tty: String, _ owner: pid_t) -> Bool {
        guard let table = ProcessTable.capture(), let front = table.agent(on: tty) else { return false }
        return front.0 == "pi" && front.1 == owner
    }
}
@main struct Probe {
    static func main() throws {
        let args = CommandLine.arguments
        let bridge = PermissionBridge(root: URL(fileURLWithPath: args[2]))
        if args[1] == "hook" { bridge.runHook(client: .pi); return }
        let pid = getppid(), tty = args[3]
        let session = ApprovalSession.pi("isolated",pid:pid)
        bridge.publishSessions([session])
        bridge.start { [weak bridge] in
            guard let b = bridge, let request = b.pendingRequests().first else { return }
            precondition(request.session == session && DataCollector.probe(tty,pid))
            let decision: ApprovalChoice = request.tool == "probe-deny" ? .deny :
                request.canAllowSimilar ? .allowSimilar : .allow
            precondition(b.submit(decision,for:request))
        } onMissingSession: { done in done() }
        precondition(bridge.checkPanel(pid:getpid()))
        print("ready"); fflush(stdout)
        while let line = readLine() {
            if line == "stop" { return }
            print(DataCollector.probe(tty,pid) ? "owned" : "ambiguous"); fflush(stdout)
        }
    }
}
'''
node = r'''
import {spawn,execFile} from 'node:child_process';
import {once} from 'node:events';
import {createInterface} from 'node:readline';
import {mkdirSync,writeFileSync} from 'node:fs';
import assert from 'node:assert/strict';
import {registerApprovalGate} from 'GATE_URL';
const child = process.argv[2]==='worker';
const probe=process.env.HOME+'/probe',root=process.env.HOME+'/socket',skill=process.env.HOME+'/.agents/skills/sample';
const hooks={},ctx={mode:child?'json':'tui',hasUI:!child,cwd:process.cwd(),sessionManager:{getSessionId:()=>child?'worker':'isolated'},
  ui:{notify(){},select(){throw Error('unexpected terminal fallback')}}};
let approvals=0;
registerApprovalGate({on:(key,h)=>hooks[key]=h}, async payload=>{
  assert.equal(child,false);
  assert.equal(payload.session_id,'isolated');
  approvals++;
  return await new Promise((resolve,reject)=>{
    const p=execFile(probe,['hook',root],{timeout:6000},(err,out)=>{
      if(err || !['allow','allowSimilar','deny'].includes(out))reject(err||Error('bad hook response'));
      else resolve({kind:'choice',choice:out});
    });
    p.stdin.end(JSON.stringify(payload));
  });
});
process.title='pi';
hooks.session_start({},ctx);
hooks.agent_start();
const call=(toolName,input={})=>hooks.tool_call({toolName,input,toolCallId:'test'},ctx);
if(child){
  // Block on a dedicated extra pipe; fds 0-2 match Pi's own spawn settings.
  const {createReadStream}=await import('node:fs');
  const control=createInterface({input:createReadStream(null,{fd:3})});
  console.log('ready');
  for await(const op of control){
    if(op==='exit')break;
    assert.equal(await call('probe-allow'),undefined);
    assert.equal((await call('probe-deny')).block,true);
    assert.equal(await call('grep',{path:skill,pattern:'sample',limit:25}),undefined);
    console.log('done');
  }
  process.exit(0);
}
mkdirSync(skill,{recursive:true});writeFileSync(skill+'/SKILL.md','test');
mkdirSync('.git');
const server=spawn(probe,['panel',root,process.env.TTY],{stdio:['pipe','pipe','inherit']});
const reply=createInterface({input:server.stdout})[Symbol.asyncIterator]();
assert.equal((await reply.next()).value,'ready');
const workers=[];
async function add(){
 const p=spawn(process.execPath,[process.argv[1],'worker'],{stdio:['ignore','pipe','pipe','pipe']});
 p.stderr.pipe(process.stderr);
 const result=createInterface({input:p.stdout})[Symbol.asyncIterator]();
 assert.equal((await result.next()).value,'ready');workers.push({p,result});
}
for(const count of [1,4]){
 while(workers.length<count)await add();
 server.stdin.write('check\n');assert.equal((await reply.next()).value,'owned');
 await Promise.all(workers.map(async({p,result})=>{p.stdio[3].write('run\n');assert.equal((await result.next()).value,'done')}));
 console.log('PASS '+count+' concurrent child processes: real parent hook, allow/deny, shared search');
}
assert.equal(approvals,11); // 5 pairs + one approved Skill search
assert.equal(await call('bash',{command:'mvn test'}),undefined);
assert.equal(await call('bash',{command:'mvn test'}),undefined);
assert.equal(approvals,12);
await Promise.all(workers.map(async({p})=>{const exit=once(p,'exit');p.stdio[3].end('exit\n');assert.equal((await exit)[0],0)}));
const exit=once(server,'exit');server.stdin.end('stop\n');assert.equal((await exit)[0],0);
hooks.session_shutdown();
console.log('PASS scoped build confirmation; no command executed, no terminal fallback');
'''
with tempfile.TemporaryDirectory(prefix='ato-pi-',dir='/private/tmp') as lab:
    d=pathlib.Path(lab)
    (d/'Probe.swift').write_text((src/'DataCollector.swift').read_text()+swift)
    (d/'worker.mjs').write_text(node.replace('GATE_URL',gate.as_uri()))
    subprocess.run(['swiftc','-parse-as-library',str(d/'Probe.swift'),'CodexRecovery.swift','PermissionBridge.swift',
                    'PinnedSessionsStore.swift','-lsqlite3','-o',str(d/'probe')],cwd=src,check=True,timeout=120)
    (d/'repo').mkdir()
    pid,fd=pty.fork()
    if pid==0:
        os.chdir(d/'repo')
        os.execve(shutil.which('node'),['node',str(d/'worker.mjs')],dict(HOME=lab,PATH=os.environ['PATH'],TTY=os.ttyname(0)))
    deadline=time.monotonic()+50
    try:
        while time.monotonic()<deadline:
            if select.select([fd],[],[],0.25)[0]:
                try: buf=os.read(fd,4096)
                except OSError: break
                if not buf: break
                sys.stdout.buffer.write(buf);sys.stdout.flush()
            else:
                child,status=os.waitpid(pid,os.WNOHANG)
                if child:
                    pid=None
                    assert status==0
                    break
        else:
            try: os.kill(pid,signal.SIGTERM)
            except ProcessLookupError: pass
            os.waitpid(pid,0)
            raise TimeoutError('isolated Pi test')
        if pid:
            _,status=os.waitpid(pid,0)
            assert status==0
    finally:
        os.close(fd)
