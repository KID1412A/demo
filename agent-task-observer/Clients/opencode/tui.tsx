import { Plugin } from "@opencode/plugin/tui"
import { mkdirSync, renameSync, unlinkSync, writeFileSync, writeSync } from "node:fs"
import { homedir } from "node:os"
import path from "node:path"
import { createEffect, createMemo, createSignal, onCleanup } from "solid-js"
import { readLocalStatus } from "../../scripts/statusline.mjs"
import { sessionState } from "./session-state.mjs"
import { approvalBridge } from "./observer-approvals.mjs"

const SPINNER_FRAMES = ["⮤", "⮥", "⮦", "⮧", "⮨", "⮩", "⮪", "⮫", "⮬", "⮭", "⮮", "⮯"]

function baseTitleFor(directory) {
  if (!directory) return "opencode"
  if (directory === "/") return "根目录"
  if (directory === homedir()) return "~"
  return path.basename(directory).replace(/["\\\r\n\x00-\x1f\x7f]/g, "") || "opencode"
}

function compactTokens(value) {
  if (value >= 1_000_000) return `${(value / 1_000_000).toFixed(1)}M`
  if (value >= 1_000) return `${Math.floor(value / 1_000)}K`
  return `${value}T`
}

function totalTokens(value) {
  if (value >= 1_000_000) return `${Math.round(value / 1_000_000)}M`
  if (value >= 1_000) return `${Math.round(value / 1_000)}k`
  return `${Math.round(value)}`
}

export default Plugin.define({
  id: "local.claude-statusline",
  setup(context) {
    const refreshInterval = Math.max(1000, Number(context.options.refreshInterval) || 5000)
    const location = context.location ?? context.data.location.default()
    const directory = location.directory
    const iterm = process.env.TERM_PROGRAM === "iTerm.app" && process.stdout.isTTY
    const isTty = Boolean(process.stdout.isTTY)
    const baseTitle = baseTitleFor(directory)
    let running = null // 首次同步也要清掉上个进程可能遗留的灯带。
    let lastProgress = 0
    let titleState = ""
    let spinnerTimer = null
    let spinnerIdx = 0

    const observerDir = path.join(homedir(), "Library/Caches/com.local.AgentTaskObserver")
    const observerFile = path.join(observerDir, "opencode-" + process.pid + ".json")
    let lastObserverState = ""
    let lastPublished = 0
    let lastSession
    let epoch

    function publishObserverState(sessionID, state) {
      if (!isTty || process.platform !== "darwin") return
      if (lastSession !== sessionID) {
        lastSession = sessionID
        epoch = globalThis.crypto.randomUUID()
      }
      const terminalID = process.env.ITERM_SESSION_ID?.split(":").pop() || undefined
      const data = JSON.stringify({ version: 2, sessionID, state, terminalID, epoch })
      if (data === lastObserverState && Date.now() - lastPublished < 15000) return
      const temp = observerFile + "." + Date.now() + ".tmp"
      try {
        mkdirSync(observerDir, { recursive: true, mode: 0o700 })
        writeFileSync(temp, data, { mode: 0o600, flag: "wx" })
        renameSync(temp, observerFile)
        lastObserverState = data
        lastPublished = Date.now()
      } catch {
        // Observer is optional. Retry on the next progress tick.
        try { unlinkSync(temp) } catch {}
      }
    }

    function writeTitle(text) {
      if (!isTty) return
      try {
        writeSync(1, `\x1b]0;${text}\x07`)
      } catch {
        // Terminal title is optional; never interrupt the TUI.
      }
    }

    function stopSpinner() {
      if (spinnerTimer) {
        clearInterval(spinnerTimer)
        spinnerTimer = null
      }
    }

    function setTitleState(nextState) {
      if (iterm) {
        if (titleState === "native") return
        titleState = "native"
        stopSpinner()
        writeTitle(baseTitle)
        return
      }
      if (nextState === titleState) return
      titleState = nextState
      stopSpinner()
      if (nextState === "doing") {
        spinnerIdx = 0
        writeTitle(`${SPINNER_FRAMES[spinnerIdx]} ${baseTitle}`)
        spinnerTimer = setInterval(() => {
          spinnerIdx = (spinnerIdx + 1) % SPINNER_FRAMES.length
          writeTitle(`${SPINNER_FRAMES[spinnerIdx]} ${baseTitle}`)
        }, 100)
      } else if (nextState === "waiting") {
        writeTitle(`⮱ ${baseTitle}`)
      } else if (nextState === "done") {
        writeTitle(`⮰ ${baseTitle}`)
      } else {
        writeTitle(baseTitle)
      }
    }

    function setProgress(active) {
      if (!iterm) return
      const now = Date.now()
      // iTerm2 对 OSC 9;4 进度有 15 秒过期，保活间隔必须明显小于它，且丢一次仍能续上
      if (active === running && (!active || now - lastProgress < 4000)) return
      try {
        writeSync(1, active ? "\x1b]9;4;3\x07" : "\x1b]9;4;0\x07")
        running = active
        lastProgress = now
      } catch {
        // Terminal progress is optional; never interrupt the TUI.
      }
    }

    const syncApprovals = isTty && process.platform === "darwin"
      ? approvalBridge(context, location, refreshProgress) : undefined
    let disposed = false
    function refreshProgress() {
      if (disposed) return
      const route = context.ui.router.current()
      const id = route?.type === "session" ? route.sessionID : ""
      const permissions = []
      const state = sessionState(context.data.session, id, location, permissions)
      publishObserverState(id, state)
      setProgress(state === "running")
      setTitleState(state === "running" ? "doing" : state)
      syncApprovals?.(id, permissions)
    }

    const stopEvents = [
      "session.execution.started",
      "session.execution.succeeded",
      "session.execution.failed",
      "session.execution.interrupted",
      "permission.asked",
      "permission.replied",
    ].map((type) =>
      context.data.on(type, () => {
        refreshProgress()
        queueMicrotask(refreshProgress)
      }),
    )
    const progressTimer = setInterval(refreshProgress, 1000)
    refreshProgress()

    function StatusLine(props) {
      const [usage, setUsage] = createSignal(null)
      const [local, setLocal] = createSignal({ branch: "-", quota: "余N/A" })
      let generation = 0

      const displayDirectory = createMemo(() => context.ui.format.path(directory))

      const contextText = createMemo(() => {
        const current = usage()
        const measured = current?.window?.measured
        const limit = current?.window?.limit
        if (!Number.isFinite(measured) || !Number.isFinite(limit) || limit <= 0) return "上下文 -"
        const percent = Math.round((measured / limit) * 100)
        const filled = Math.max(0, Math.min(10, Math.floor((percent / 100) * 10)))
        const bar = "█".repeat(filled) + "░".repeat(10 - filled)
        return `上下文 ${bar} ${percent}% (${compactTokens(measured)}/${totalTokens(limit)})`
      })

      async function refresh(sessionID, providerID) {
        const currentGeneration = ++generation
        const localPromise = readLocalStatus(directory, providerID)
        const usagePromise = sessionID
          ? context.client.experimental.session.contextUsage({
              sessionID,
              includeText: false,
              topItems: 1,
            })
          : Promise.resolve(null)
        const [localResult, usageResult] = await Promise.allSettled([localPromise, usagePromise])
        if (currentGeneration !== generation) return
        if (localResult.status === "fulfilled") setLocal(localResult.value)
        if (usageResult.status === "fulfilled") setUsage(usageResult.value)
      }

      createEffect(() => {
        const sessionID = props.sessionID
        const providerID = context.ui.model.current()?.providerID
        setUsage(null)
        void refresh(sessionID, providerID)
      })

      const timer = setInterval(() => {
        void refresh(props.sessionID, context.ui.model.current()?.providerID)
      }, refreshInterval)

      onCleanup(() => {
        generation += 1
        clearInterval(timer)
      })

      return (
        <box flexDirection="row" flexWrap="wrap">
          <text fg="#3399ff">{`\uF4FE ${displayDirectory()}`}</text>
          {local().branch !== "-" ? <text fg="#5faf5f">{` \uF418(${local().branch})`}</text> : null}
          <text fg={context.theme.text.base}>{` | ${contextText()} | `}</text>
          <text fg={local().quota.startsWith("⚠") ? "#d7af00" : context.theme.text.base}>
            {local().quota}
          </text>
        </box>
      )
    }

    const unregisterPrompt = context.ui.slot({
      replace: "prompt.footer",
      render: (props) => <StatusLine {...props} />,
    })
    const unregisterHome = context.ui.slot({
      replace: "home.footer",
      render: () => <StatusLine />,
    })

    return () => {
      disposed = true
      syncApprovals?.("", [])
      stopEvents.forEach((stop) => stop())
      clearInterval(progressTimer)
      if (lastObserverState) {
        try { unlinkSync(observerFile) } catch {}
      }
      stopSpinner()
      setProgress(false)
      setTitleState("stop")
      unregisterPrompt()
      unregisterHome()
    }
  },
})
