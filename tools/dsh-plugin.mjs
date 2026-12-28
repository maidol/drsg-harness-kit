// The kit's plugin for dsh (deepseek-harness). It only carries events to dsh-hook.py and the
// answers back; what they mean is decided in Python, by the scripts Claude Code and Codex use.
// Only what a question becomes is decided here, because only dsh knows the permission mode.
// One dsh process holds many sessions, and an exception nobody catches ends all of them, so
// every listener catches its own.
import { spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { appendFileSync, mkdirSync, readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const TOOLS = dirname(fileURLToPath(import.meta.url))
const MEMORY = process.env.DRSG_MEM_DIR || join(homedir(), '.drsg-memory')
const TIMEOUT = { SessionStart: 16000, Rules: 11000, UserPromptSubmit: 11000, PreToolUse: 10000, Wake: 7000, SessionEnd: 7000 }
const RETRY = 60000   // after a poller that failed
const GUARDED = new Set(['bash', 'read', 'read_image', 'grep', 'write', 'edit', 'apply_patch', 'mcp__codegraph__graph_cypher'])
const UNCHECKED = { en: 'The kit could not check this command (see ~/.drsg-memory/logs/dsh.log). Run it?',
  zh: 'kit 没能检查这条命令（见 ~/.drsg-memory/logs/dsh.log），要运行吗？' }
const SUBAGENT = 'This call needs the user\'s consent, and dsh cannot ask from a sub-agent. '
  + 'Leave things as they are and report it to the main session, which can make this call.'
const HEADLESS = 'This call needs the user\'s consent, and nobody can be asked in dsh headless. '
  + 'Leave things as they are and say so; the user can continue this session in dsh web.'

export const name = 'drsg-kit'
export const inject = ['agents', 'tools']

/** One line about a failure: the event and the kind of error, never what the session said. */
function log(event, what) {
  try {
    mkdirSync(join(MEMORY, 'logs'), { recursive: true })
    appendFileSync(join(MEMORY, 'logs', 'dsh.log'), `${new Date().toISOString()} ${event}: ${what}\n`)
  } catch {}
}

/** dsh-hook.py, running for an event of a session. */
function start(event, agent, fields, options) {
  const { id, cwd } = agent.session.header
  const child = spawn('python3', [join(TOOLS, 'dsh-hook.py'), event], { cwd, stdio: ['pipe', 'pipe', 'ignore'], ...options })
  child.stdin.on('error', () => {})
  child.stdin.end(JSON.stringify({ session_id: id, cwd, hook_event_name: event, ...fields }))
  return child
}

/** The answer of dsh-hook.py: undefined when it has none, { failed: true } when it fails. */
function hook(event, agent, fields) {
  return new Promise(resolve => {
    const child = start(event, agent, fields, { signal: AbortSignal.timeout(TIMEOUT[event]) })
    const parts = []
    child.stdout.on('data', part => parts.push(part))
    let failed
    child.on('error', error => { failed = error.name === 'AbortError' ? 'timeout' : error.code ?? error.name })
    child.on('close', (code, signal) => {
      if (failed || code !== 0) { log(event, failed ?? `exit ${code ?? signal}`); return resolve({ failed: true }) }
      const text = Buffer.concat(parts).toString()
      try { resolve(text.trim() ? JSON.parse(text) : undefined) } catch { log(event, 'unreadable answer'); resolve({ failed: true }) }
    })
  })
}

/** A listener that logs its error: nobody else catches it. */
const guarded = (event, listener) => (...args) => {
  try { return listener(...args) } catch (error) { log(event, error.code ?? error.name) }
}

/** Context from the kit. With `user` as its source it would become the session's title. */
const message = (text, kind = 'drsg-harness-kit') => ({ id: randomUUID(), role: 'user', content: [{ type: 'text', text }], source: { kind } })

/** Whether the model still sees the project's rules: compaction hides them, a fork or a resumed session brings them. */
const RULES = 'drsg-harness-kit-rules'
const hasRules = session => session.surface.nodes.some(seq => session.eventAt(seq)?.data?.source?.kind === RULES)

/** dsh reads AGENTS.md and AGENTS.local.md; the CLAUDE files are Claude Code's. */
const withoutClaude = (names, usual) => (names ?? [usual]).filter(name => !name.startsWith('CLAUDE'))

/** What the user typed for this step. */
const typed = messages => messages.filter(m => m.source?.kind === 'user')
  .flatMap(m => m.content).filter(part => part.type === 'text').map(part => part.text).join('\n')

const isSubagent = agent => agent.session.header.origin === 'subagent'

/** The wake-up. It holds nothing of an Event: the text is added when it arrives, if something is
 * still to be done. The relay knows it by its words, those of event-poller.py (CODEX_WAKE). */
const WAKE = 'drsg-harness-kit-wake'
const WAKE_TEXT = '【待办轮询】本项目有新的待办 Event，正文见随附内容。这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。'
const UNREAD = 'Event 正文暂时取不到；请使用 drsg-events 的 event_list 获取本项目 open Event，再按 Event 流程处理。'

/** A session's Event lanes: those `dsh web` was started with, else those chosen for the session. */
function lanes({ id }) {
  const { DRSG_EVENT_LANES: all, CLAUDECODE } = process.env
  if (all !== undefined && !CLAUDECODE) return all   // with CLAUDECODE it is an outer Claude Code session's
  try { return readFileSync(join(MEMORY, 'dsh-lanes', id), 'utf8').trim() } catch { return '' }
}

/** For the hooks of a session that may own Events: this process's id, and the session's lanes. */
const owner = (ctx, agent) => isSubagent(agent) || ctx.get('headlessStartup') ? {}
  : { owner: process.pid, lanes: lanes(agent.session.header) }

/** Polls for Events: of the sessions with the same directory and lanes for the one opened first, then
 * for the next. Otherwise the lease decides. Returns what adds a session. */
function watch(ctx) {
  const places = new Map()   // directory and lanes -> { open: the sessions, child: the poller, woken, closing }
  const key = ({ session: { header } }) => `${header.cwd}\0${lanes(header)}`
  const place = agent => agent && places.get(key(agent))

  function wake(at) {
    const agent = at.open[0]
    if (!at.woken || agent?.status !== 'idle') return   // the stop button empties a busy session's queue
    at.woken = false
    agent.followup({ ...message(WAKE_TEXT), source: { kind: WAKE, form: 'notice', summary: 'drsg-harness-kit: Event' } })
  }

  function poll(at) {
    const agent = at.open[0]
    if (!agent || at.child || at.woken || at.closing) return
    const child = at.child = start('Poll', agent, owner(ctx, agent))
    let failed
    child.on('error', error => { failed = error.code ?? error.name })
    child.on('close', guarded('Poll', (code, signal) => {
      if (at.child !== child) return
      at.child = undefined
      if (code === 2) { at.woken = true; return wake(at) }
      if (code === 0) return
      log('Poll', failed ?? `exit ${code ?? signal}`)
      setTimeout(guarded('Poll', () => poll(at)), RETRY).unref()
    }))
  }

  function add(agent) {
    const { id, cwd } = agent.session.header
    if (!cwd || !owner(ctx, agent).owner || ctx.get('workspaceRegistry')?.archivedSessionIds.includes(id)) return
    if (!place(agent)) places.set(key(agent), { open: [], closing: 0 })
    const at = place(agent)
    if (!at.open.includes(agent)) at.open.push(agent)
    poll(at)
  }

  async function remove(agent) {
    const at = place(agent), index = at ? at.open.indexOf(agent) : -1
    if (index < 0) return
    at.open.splice(index, 1)
    if (index > 0) return
    const { child } = at
    at.child = undefined
    at.woken = false
    at.closing++
    child?.kill()
    try {
      await hook('SessionEnd', agent, owner(ctx, agent))   // gives the lease back
    } catch (error) { log('SessionEnd', error.name) }
    at.closing--
    guarded('Poll', poll)(at)
  }

  // An archived session stays alive, so it is not created again when it comes back.
  ctx.on('workspace/session-archived', guarded('SessionEnd', ({ sessionId }) => { void remove(ctx.agents.get(sessionId)) }), { global: true })
  ctx.on('workspace/session-unarchiving', guarded('Poll', ({ sessionId }) => {
    const agent = ctx.agents.get(sessionId)
    if (agent) setTimeout(guarded('Poll', () => add(agent)), 1000).unref()   // until then it counts as archived
  }), { global: true })
  ctx.on('agent/disposed', guarded('SessionEnd', ({ agent }) => { void remove(agent) }))
  ctx.on('agent/status', guarded('Poll', ({ agent, status }) => {
    const at = place(agent)
    if (status !== 'idle' || at?.open[0] !== agent) return
    wake(at)
    poll(at)
  }))
  ctx.effect(() => () => {
    for (const at of places.values()) {
      const { child } = at
      at.closing = Infinity
      at.child = undefined
      child?.kill()
    }
  })
  for (const agent of ctx.agents.list()) guarded('Poll', add)(agent)   // open before this plugin was loaded
  return guarded('Poll', add)
}

/** What the kit's question becomes in this session: a dialog, a refusal, or nothing. */
function asked(ctx, agent, question) {
  // dsh hands these two on to sub-agents. Auto review has judged the call already.
  const mode = ctx.get('permissionPresets')?.current(agent.session)
  if (mode === 'danger-full-access' || mode === 'auto') return undefined
  if (isSubagent(agent)) return { kind: 'deny', reason: SUBAGENT }
  if (ctx.get('headlessStartup')) return { kind: 'deny', reason: HEADLESS }
  return { kind: 'ask', reason: question.en, displayReason: question }
}

function token() {
  const line = readFileSync(join(MEMORY, 'env'), 'utf8').split('\n').find(row => row.startsWith('DRSG_TOKEN='))
  return line?.slice('DRSG_TOKEN='.length).trim().replace(/^["']|["']$/g, '') ?? ''
}

export function apply(ctx) {
  // Without it there are no Events; the guards below must still work.
  const opened = guarded('Poll', watch)(ctx) ?? (() => {})
  let agentsOnly = false
  const noRules = new WeakSet()   // sessions whose project needs none added

  // The memory server's token goes from the kit's own file into this process, not into a dsh file.
  ctx.on('internal/config', (fiber, next) => {
    const config = next()
    // dsh asks once without a configuration, too.
    if (config && (fiber.runtime?.name ?? fiber.name) === 'agent-instructions') {
      agentsOnly = true
      return { ...config, instructionFileCandidates: withoutClaude(config.instructionFileCandidates, 'AGENTS.md'),
        localInstructionFileCandidates: withoutClaude(config.localInstructionFileCandidates, 'AGENTS.local.md') }
    }
    if (!config || !String(fiber.entry?.id).endsWith('drsg-kit-memory')) return config
    try {
      return { ...config, headers: { ...config.headers, Authorization: `Bearer ${token()}` } }
    } catch (error) { log('token', error.code ?? error.name); return config }
  }, { global: true, prepend: true })

  ctx.on('agent/created', async ({ agent, source }) => {
    try {
      if (isSubagent(agent)) return
      opened(agent)
      const answer = await hook('SessionStart', agent, { source, ...owner(ctx, agent) })
      if (answer?.context) agent.inject(message(answer.context))
    } catch (error) { log('SessionStart', error.name) }
  })

  ctx.on('agent/pre-step', async (step, next) => {
    const decision = await next()
    if (decision.kind !== 'enter') return decision
    const added = [], { session } = step.agent
    try {
      const others = step.messages.filter(m => m.source?.kind !== WAKE)
      if (others.length < step.messages.length) {
        const answer = await hook('Wake', step.agent, { ...owner(ctx, step.agent), hook_event_name: 'UserPromptSubmit', prompt: WAKE_TEXT })
        if (answer?.stop && !others.length) return { kind: 'reject' }
        if (!answer?.stop) added.push(message(answer?.context ?? UNREAD))
      }
    } catch (error) { log('Wake', error.name) }
    try {
      if (!agentsOnly) { agentsOnly = true; log('Rules', 'CLAUDE.md is still read') }
      if (!noRules.has(session) && !hasRules(session)) {
        const answer = await hook('Rules', step.agent, {})
        if (answer?.context) added.push(message(answer.context, RULES))
        else noRules.add(session)
      }
    } catch (error) { noRules.add(session); log('Rules', error.name) }
    try {
      const prompt = isSubagent(step.agent) ? '' : typed(step.messages)
      const answer = prompt && await hook('UserPromptSubmit', step.agent, { prompt, ...owner(ctx, step.agent) })
      if (answer?.context) added.push(message(answer.context))
    } catch (error) { log('UserPromptSubmit', error.name) }
    return added.length ? { ...decision, messages: [...decision.messages, ...added] } : decision
  })

  ctx.on('tools/pre-execute', async (exec, next) => {
    if (!exec.agent || !GUARDED.has(exec.name)) return next()
    let question
    try {
      const verdict = await hook('PreToolUse', exec.agent, { tool_name: exec.name, tool_input: exec.arguments })
      if (verdict?.deny) return { kind: 'deny', reason: verdict.deny }
      question = verdict?.ask ?? (verdict?.failed && /\b(git|gh)\b/.test(exec.arguments?.command) ? UNCHECKED : undefined)
    } catch (error) { log('PreToolUse', error.name) }
    // Another plugin may still refuse; its answer comes first.
    const rest = await next()
    return (question && rest.kind === 'allow' && asked(ctx, exec.agent, question)) || rest
  })
}
