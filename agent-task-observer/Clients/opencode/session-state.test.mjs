import assert from "node:assert/strict"
import test from "node:test"
import { readFileSync } from "node:fs"
import { sessionState } from "./session-state.mjs"
import { approvalBridge } from "./observer-approvals.mjs"

test("session changes publish immediately, unchanged state renews after cache eviction", () => {
  const src = readFileSync(new URL("./tui.tsx", import.meta.url), "utf8")
  const block = src.slice(src.indexOf("let lastObserverState"), src.indexOf("function writeTitle"))
  const writes = []
  let now = 100
  const publish = new Function("isTty", "process", "Date", "mkdirSync", "writeFileSync", "renameSync",
    "observerFile", "observerDir", block + ";return publishObserverState")(
      true, {platform:"darwin",env:{ITERM_SESSION_ID:"w0:terminal"}}, {now:()=>now},
      () => {}, (_, data) => writes.push(JSON.parse(data)), () => {}, "file", "dir")
  publish("ses_a", "idle")
  publish("ses_a", "idle")
  publish("ses_b", "idle")
  now += 15000
  publish("ses_b", "idle")
  publish("", "done")
  assert.deepEqual(writes.map(e => e.sessionID), ["ses_a", "ses_b", "ses_b", ""])
  assert.ok(writes.every(e => e.terminalID === "terminal" && e.version === 2 && e.epoch))
  assert.notEqual(writes[0].epoch, writes[1].epoch)
  assert.equal(writes[1].epoch, writes[2].epoch)
  publish("ses_a", "idle")
  assert.notEqual(writes[0].epoch, writes.at(-1).epoch)
})

const parents = { child: "root", nested: "child", sibling: "root" }
const location = { directory: "/test" }

function state(current, { running = [], permission, form } = {}) {
  const session = {
    active: () => running,
    family: (id) => id === "other" ? [id] : ["root", ...Object.keys(parents)],
    get: (id) => ({ parentID: parents[id] }),
    status: (id) => running.includes(id) ? "running" : "idle",
    permission: { list: (id) => id === permission ? [{}] : [] },
    form: { list: (id, at) => id === form && at === location ? [{}] : [] },
  }
  return sessionState(session, current, location)
}

test("首页和空闲页不跟随其他任务，切换到运行页才启动灯带", () => {
  const jobs = { running: ["other"] }
  assert.equal(state("", jobs), "done")
  assert.equal(state("root", jobs), "done")
  assert.equal(state("other", jobs), "running")
  assert.equal(state("other"), "done")
})

test("当前任务或其后代运行时保持灯带", () => {
  assert.equal(state("root", { running: ["root"] }), "running")
  assert.equal(state("root", { running: ["nested"] }), "running")
  assert.equal(state("child", { running: ["nested"] }), "running")
})

test("子会话忽略父会话和兄弟会话的运行及审批", () => {
  assert.equal(state("child", { running: ["root", "sibling"], permission: "sibling" }), "done")
})

test("权限和表单等待优先于运行状态", () => {
  assert.equal(state("root", { running: ["child"], permission: "root" }), "waiting")
  assert.equal(state("root", { running: ["root"], form: "nested" }), "waiting")
})

test("缺失、循环的父子关系不会引入外部任务", () => {
  const session = {
    family: () => ["missing", "loop"],
    get: (id) => id === "loop" ? { parentID: id } : undefined,
    status: (id) => id === "root" ? "idle" : "running",
  }
  assert.equal(sessionState(session, "root", location), "done")
})

function fixture() {
  const calls = [], replies = [], requests = [], notices = []
  const route = { type: "session", sessionID: "ses_root" }
  const session = {
    family: () => ["ses_root", "ses_child", "ses_sibling"],
    get: () => ({ parentID: "ses_root" }), status: () => "running",
    permission: {
      list: id => requests.filter(r => r.sessionID === id),
      reply: async value => { replies.push(value) },
    },
    form: { list: () => [{ id: "form" }] },
  }
  const ui = { router: { current: () => route }, toast: { show: msg => notices.push(msg) } }
  function run(path, args, options, done) {
    assert.deepEqual(args, ["--permission-hook", "opencode"])
    const call = { done, killed: false }
    calls.push(call)
    return { stdin: { on() {}, end: text => { call.payload = JSON.parse(text) } }, kill: () => { call.killed = true } }
  }
  const sync = approvalBridge({ data: { session }, ui }, location, refresh, run)
  function refresh() {
    const list = []
    sessionState(session, route.sessionID, location, list)
    sync(route.sessionID, list)
  }
  function ask(id = "per_a", sessionID = "ses_child") {
    requests.push({ id, sessionID, action: "shell", resources: ["echo test"] })
    refresh()
  }
  return { calls, replies, requests, route, session, sync, refresh, ask, notices }
}

test("表单不触发审批，父会话按原请求回复两个并发子任务", () => {
  const f = fixture()
  f.refresh()
  assert.equal(f.calls.length, 0)
  f.ask()
  f.ask("per_b", "ses_root")
  f.refresh()
  assert.equal(f.calls.length, 2)
  assert.equal(f.calls[0].payload.session_id, "ses_root")
  assert.equal(f.calls[0].payload.tool_input.sessionID, "ses_child")
  f.calls[1].done(null, "reject")
  f.calls[0].done(null, "once")
  assert.deepEqual(f.replies, [
    { sessionID: "ses_root", requestID: "per_b", decision: "reject" },
    { sessionID: "ses_child", requestID: "per_a", decision: "once" },
  ])
})

test("超时、交回终端、未知回复都不授权也不重复弹出", () => {
  for (const [error, reply] of [[Error("timeout"), "once"], [null, ""], [null, "always"], [null, "once\nreject"]]) {
    const f = fixture()
    f.ask()
    f.calls[0].done(error, reply)
    f.refresh()
    assert.equal(f.calls.length, 1)
    assert.deepEqual(f.replies, [])
  }
})

test("终端已处理、页面切换、命令变化、插件退出时丢弃迟到回复", () => {
  for (const change of [f => f.requests.pop(), f => f.route.sessionID = "ses_sibling",
    f => f.requests[0].resources[0] = "changed", f => f.sync("", [])]) {
    const f = fixture()
    f.ask()
    change(f)
    f.calls[0].done(null, "once")
    assert.deepEqual(f.replies, [])
  }
  const f = fixture()
  f.ask()
  f.requests.pop()
  f.refresh()
  assert.equal(f.calls[0].killed, true)
})

test("超长申请进入 Observer，兄弟会话仍保留在终端", async () => {
  const f = fixture()
  f.route.sessionID = "ses_child"
  f.ask("per_other", "ses_sibling")
  f.requests.push({ id:"per_long", sessionID:"ses_child", action:"edit", resources:["中".repeat(6000)] })
  f.refresh()
  assert.equal(f.calls.length, 1)
  assert.equal(f.calls[0].payload.tool_input.requestID, "per_long")
  assert.equal(f.calls[0].payload.tool_input.resources[0].length, 6000)
  f.calls[0].done(null, "once")
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(f.replies, [{ sessionID: "ses_child", requestID: "per_long", decision: "once" }])
})

test("回复失败只提示一次，不自动重发", async () => {
  const f = fixture()
  f.session.permission.reply = async () => { throw Error("disconnected") }
  f.ask()
  f.calls[0].done(null, "once")
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(f.notices.length, 1)
  assert.equal(f.calls.length, 1)
})

test("工具参数完整后才发出申请，最终回复前再次核对命令", () => {
  const f = fixture()
  const state = { status: "streaming" }
  f.session.message = { get: () => ({ content: [{ type: "tool", id: "tool_1", state }] }) }
  f.requests.push({ id: "per_a", sessionID: "ses_child", action: "shell", resources: ["echo"],
    source: { type: "tool", id: "tool_1", messageID: "msg_1" } })
  f.refresh()
  assert.equal(f.calls.length, 0)
  Object.assign(state, { status: "running", input: { command: "echo test" } })
  f.refresh()
  assert.equal(f.calls[0].payload.tool_input.input.command, "echo test")
  state.input.command = "changed"
  f.calls[0].done(null, "once")
  assert.deepEqual(f.replies, [])
  assert.equal(f.notices.length, 1)
})
