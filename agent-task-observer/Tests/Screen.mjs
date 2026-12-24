// Terminal emulator for synthetic PTY output only. No connection to iTerm.
import {pathToFileURL} from 'node:url'
import {createInterface} from 'node:readline'
globalThis.self=globalThis
const {Terminal}=(await import(pathToFileURL(process.argv[2]))).default
for await(const line of createInterface({input:process.stdin})){
  const {width,height,bytes}=JSON.parse(line)
  const term=new Terminal({cols:width,rows:height,allowProposedApi:true,scrollback:0})
  await new Promise(done=>term.write(Buffer.from(bytes,'base64'),done))
  const buf=term.buffer.active
  const rows=Array.from({length:height},(_,i)=>buf.getLine(buf.viewportY+i)?.translateToString(true)??'')
  console.log(JSON.stringify(rows.join('\n')))
  term.dispose()
}
