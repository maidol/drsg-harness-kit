// The kit's plugin for dsh (deepseek-harness). It only carries events to dsh-hook.py and the
// answers back; what they mean is decided in Python, by the scripts Claude Code and Codex use.
// Only what a question becomes is decided here, because only dsh knows the permission mode.
// One dsh process holds many sessions, and an exception nobody catches ends all of them, so
// every listener catches its own.
import { spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { appendFileSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, unlinkSync, utimesSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const TOOLS = dirname(fileURLToPath(import.meta.url))
const MEMORY = process.env.DRSG_MEM_DIR || join(homedir(), '.drsg-memory')
const TIMEOUT = { SessionStart: 16000, Rules: 11000, UserPromptSubmit: 11000, PreToolUse: 10000, Wake: 7000, SessionEnd: 7000, Events: 10000, Lanes: 10000,
  Stop: 10000, PreCompact: 10000, PostCompact: 10000, Closed: 10000 }
const CALL = 120000   // one call of an Event tool
const RETRY = 60000   // after a poller that failed
const GUARDED = new Set(['bash', 'read', 'read_image', 'grep', 'write', 'edit', 'apply_patch', 'mcp__codegraph__graph_cypher'])
const SCRIPT = /ego_script_start$/   // runs a script that the reviewer must have read
const UNCHECKED = { en: 'The kit could not check this command (see ~/.drsg-memory/logs/dsh.log). Run it?',
  zh: 'kit 没能检查这条命令（见 ~/.drsg-memory/logs/dsh.log），要运行吗？' }
const UNCHECKED_SCRIPT = '没能核对这份脚本是否审过，所以不运行。告诉用户，不要改用别的方式运行它。 The script could not be checked.'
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
function hook(event, agent, fields, options = { signal: AbortSignal.timeout(TIMEOUT[event]) }) {
  return new Promise(resolve => {
    const child = start(event, agent, fields, options)
    const parts = []
    child.stdout.on('data', part => parts.push(part))
    let failed
    child.on('error', error => { failed = error.name !== 'AbortError' ? error.code ?? error.name : options.signal.reason?.name === 'TimeoutError' ? 'timeout' : 'stopped' })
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

/** The Event lanes of a session, '' for the default one. It has none while the user has not chosen. */
const laneOf = new WeakMap()

/** Sessions whose model has yet to be told: their briefing (again, after a compaction), or lanes that changed. */
const opening = new WeakMap(), changed = new WeakSet()

/** The lanes `dsh web` was started with; next to CLAUDECODE they are an outer Claude Code session's. */
const declared = () => process.env.CLAUDECODE ? undefined : process.env.DRSG_EVENT_LANES

/** Whether a project around `dir` has a lane menu. */
const hasMenu = dir => existsSync(join(dir, '.drsg/lanes')) || dirname(dir) !== dir && hasMenu(dirname(dir))

/** For the hooks of a session that may own Events: this process's id, and the session's lanes. */
const owner = (ctx, agent) => isSubagent(agent) || ctx.get('headlessStartup') || !laneOf.has(agent) ? {}
  : { owner: process.pid, lanes: laneOf.get(agent) }

const isArchived = (ctx, agent) => ctx.get('workspaceRegistry')?.archivedSessionIds.includes(agent.session.header.id)

/** Polls for Events: of the sessions with the same directory and lanes for the one opened first, then
 * for the next. Otherwise the lease decides. Returns what adds or removes a session, and what puts it first. */
function watch(ctx) {
  const places = new Map()   // directory and lanes -> { open: the sessions, child: the poller, woken, closing }
  const key = agent => `${agent.session.header.cwd}\0${laneOf.get(agent)}`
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
    if (!agent.session.header.cwd || !owner(ctx, agent).owner || isArchived(ctx, agent)) return
    if (!place(agent)) places.set(key(agent), { open: [], closing: 0 })
    const at = place(agent)
    if (!at.open.includes(agent)) at.open.push(agent)
    poll(at)
  }

  async function remove(agent) {
    const at = place(agent), index = at ? at.open.indexOf(agent) : -1
    if (index < 0) return
    at.open.splice(index, 1)
    if (index === 0) await replaced(at, agent)
  }

  /** After event_take: its lease is this session's already, any other one of the group follows. */
  async function first(agent) {
    const at = place(agent), index = at ? at.open.indexOf(agent) : -1
    if (index < 1) return
    const [before] = at.open
    at.open.unshift(...at.open.splice(index, 1))
    await replaced(at, before)
  }

  /** `agent` was the first session of the group. */
  async function replaced(at, agent) {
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
  return { add: guarded('Poll', add), remove, first }
}

/** The names of the Event tools a session has from this plugin. */
const eventToolsOf = new WeakMap()

/** Gives a session the Event tools as mcp_events.py describes them. They are not an MCP server of
 * dsh's: that would serve every session and not learn which one calls. */
function eventTools(ctx, polls) {
  const given = new Map()   // session -> what takes its tools away

  async function call(agent, name, args, signal) {
    // A commit is not cut off halfway: not by the stop button, not by Ctrl+C in dsh's terminal.
    const options = name === 'commit_auth_apply' ? { detached: true } : { signal: AbortSignal.any([signal, AbortSignal.timeout(CALL)]) }
    const answer = await hook('Events', agent, { ...owner(ctx, agent), request: { id: 1, method: 'tools/call', params: { name, arguments: args } } }, options)
    if (options.signal) signal.throwIfAborted()
    const text = answer?.result?.content[0].text ?? 'No answer from the Event tools; what was asked for may have happened. Look before you call again (event_list, git log).'
    if (answer?.result?.isError !== false) throw new Error(text)
    if (name === 'event_take') await polls.first(agent)
    return text
  }

  async function give(agent) {
    if (!owner(ctx, agent).owner || given.has(agent)) return
    const answer = await hook('Events', agent, { request: { id: 1, method: 'tools/list' } })
    const tools = (answer?.result?.tools ?? []).filter(tool => tool.name !== 'commit_auth_post')   // the reviewer's
    eventToolsOf.set(agent, new Set(tools.map(tool => 'mcp__drsg-events__' + tool.name)))
    given.set(agent, tools.map(({ name, description, inputSchema }) => agent.ctx.tools.register({
      name: 'mcp__drsg-events__' + name, description, parameters: inputSchema, host: 'independent',
      output: { schema: { type: 'string' }, render: (_args, text) => [{ type: 'text', text }] },
      execute: (args, { signal }) => call(agent, name, args, signal) })))
  }

  ctx.on('agent/disposed', ({ agent }) => { given.delete(agent) })
  ctx.effect(() => () => { for (const tools of given.values()) for (const take of tools) take() })
  return agent => give(agent).catch(error => log('Events', error.code ?? error.name))
}

/** Finds the lanes of each session, asks the user where the project has a menu, and gives /lane.
 * `begin` starts a session once that is settled. */
function laneMenu(ctx, polls, giveTools, begin) {
  const asking = new WeakSet(), stop = new AbortController()
  const file = agent => join(MEMORY, 'dsh-lanes', agent.session.header.id)
  const menu = (agent, given) => hook('Lanes', agent, { owner: process.pid, lanes: laneOf.get(agent) ?? '', chosen: laneOf.has(agent), ...given })

  function settle(agent, lanes) {
    laneOf.set(agent, lanes)
    try {
      mkdirSync(dirname(file(agent)), { recursive: true })
      writeFileSync(file(agent), lanes + '\n')
    } catch (error) { log('Lanes', error.code ?? error.name) }   // asked again next time
  }

  /** The lanes the user chooses, or undefined: nothing chosen, or the question was closed. */
  async function choose(agent, next, again) {
    asking.add(agent)
    try {
      while (next?.question) {
        const { answers: [answer] } = await ctx.get('userQuestions').ask({ agent, questions: [next.question], signal: stop.signal })
        next = await menu(agent, { again, answer, sure: next.sure })
      }
      return next?.lanes
    } catch (error) {
      if (error.code === 'ASK_CANCELLED' || error.code === 'ASK_ABORTED') return
      await new Promise(resolve => setTimeout(resolve, 1000).unref())   // dsh, when it ends, fails the questions first
      if (!stop.signal.aborted) log('Lanes', error.code ?? error.name)
    } finally { asking.delete(agent) }
  }

  /** Begins a session, now or when the user has chosen: opening one does not wait for that. */
  async function open(agent, source) {
    if (!isSubagent(agent) && !ctx.get('headlessStartup') && !laneOf.has(agent)) {
      let known = declared()
      if (known === undefined) try {
        known = readFileSync(file(agent), 'utf8').trim()
        utimesSync(file(agent), new Date(), new Date())   // still in use
      } catch {}
      if (known === undefined && agent.session.header.cwd && hasMenu(agent.session.header.cwd)) {
        if (asking.has(agent) || isArchived(ctx, agent)) return
        const next = await menu(agent, {})
        if (next?.question) {
          void choose(agent, next).then(lanes => {
            if (stop.signal.aborted || ctx.agents.get(agent.session.header.id) !== agent) return
            if (lanes !== undefined) settle(agent, lanes)
            return begin(agent, source, true)
          }).catch(error => log('Lanes', error.name))
          return
        }
        known = next?.failed ? undefined : ''
      } else known ??= ''
      if (known !== undefined) laneOf.set(agent, known)
    }
    await begin(agent, source)
  }

  async function change(agent, next) {
    const lanes = await choose(agent, next, true)
    if (lanes === undefined || lanes === laneOf.get(agent) || stop.signal.aborted) return
    await polls.remove(agent)   // under its old lanes
    settle(agent, lanes)
    polls.add(agent)
    changed.add(agent)
    await giveTools(agent)
  }

  ctx.inject(['commands'], ({ commands }) => {
    commands.register({ name: 'lane', description: '重选这个会话的 Event 车道', handler: async ({ agent }) => {
      const no = text => ({ kind: 'error', text })
      if (declared() !== undefined) return no('这个 dsh web 启动时已经用 DRSG_EVENT_LANES 定了车道，所有会话都用它。')
      if (asking.has(agent)) return no('已经在问了，先回答上面的问题。')
      const next = await menu(agent, { again: true })
      if (!next) return no('这个项目没有为 dsh 启用 kit。')
      if (!next.question) return no('列不出车道，原因见 ~/.drsg-memory/logs/dsh.log。')
      void change(agent, next).catch(error => log('Lanes', error.name))
      return { kind: 'success' }
    } })
  })
  ctx.on('workspace/session-unarchiving', ({ sessionId }) => {
    const agent = ctx.agents.get(sessionId)
    if (!agent) return
    setTimeout(() => {   // until then it counts as archived
      if (laneOf.has(agent)) polls.add(agent)
      else open(agent, 'startup').catch(error => log('Lanes', error.name))
    }, 1000).unref()
  }, { global: true })
  ctx.effect(() => () => stop.abort())
  return open
}

/** Lets the Event tools of this plugin run in Auto review without its reviewer, which takes only the
 * user's own words for consent and so stops every reply to an Event. The tools have their own checks.
 * dsh has no setting for this: whoever answers before the reviewer decides, so this listener stays
 * before the reviewer's, also when that one is loaded later or again. */
function withoutReview(ctx) {
  const listen = () => ctx.on('tools/pre-execute', async (exec, next) => {
    const ours = exec.agent && eventToolsOf.get(exec.agent)?.has(exec.name)
    return ours && ctx.get('permissionPresets')?.current(exec.agent.session) === 'auto' ? { kind: 'allow' } : next()
  }, { prepend: true })
  let stop = listen()
  ctx.on('internal/listener', function (event) {
    if (event !== 'tools/pre-execute' || (this.fiber.runtime?.name ?? this.fiber.name) !== 'experimental-auto-review') return
    queueMicrotask(guarded('Review', () => {   // by then the reviewer's is there
      stop()
      stop = listen()
    }))
  }, { global: true })
}

/** Answers the page's question for the label of a session: dsh-lane-label/client.js asks every few
 * seconds, so an answer is kept for a while, one that failed for longer. */
function laneLabel(ctx) {
  const kept = new WeakMap()   // session -> { lanes, until, label }

  function label(agent) {
    const lanes = laneOf.get(agent), known = kept.get(agent)
    if (known && known.lanes === lanes && Date.now() < known.until) return known.label
    const next = { lanes, until: Date.now() + 10000 }
    next.label = hook('Lanes', agent, { ...owner(ctx, agent), label: true, declared: declared() !== undefined }).then(answer => {
      if (answer?.failed) next.until = Date.now() + 60000
      return answer?.text ? answer : {}
    })
    kept.set(agent, next)
    return next.label
  }

  ctx.inject(['webServer'], web => {
    web.effect(() => web.webServer.register({ kind: 'exact', path: '/drsg-kit/lane', async handler(request, response, peer) {
      let answer = {}
      try {
        const agent = ctx.agents.get(new URL(request.url, 'http://dsh').searchParams.get('session'))
        // A visitor of a shared session is not told.
        if (agent && !isSubagent(agent) && peer?.principal.kind === 'owner') answer = await label(agent)
      } catch (error) { log('Lanes', error.code ?? error.name) }
      response.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' })
      response.end(JSON.stringify(answer))
    } }))
  })
}

/** Compaction, as in Claude Code: dsh's summary is asked for the kit's handoff fields as well, the next
 * session finds it, and this one gets its briefing again. */
function compaction(ctx) {
  const extended = new WeakSet(), summaries = new WeakMap(), saved = new WeakSet()
  const quiet = (event, ...args) => hook(event, ...args).catch(error => log(event, error.code ?? error.name))

  ctx.on('llm/stream', function (options, next) {
    const agent = options.purpose === 'compaction' && !extended.has(options) && ctx.agents.get(options.sessionId)
    if (!agent || isSubagent(agent)) return next()
    const runtime = this
    return (async function* () {
      let answer
      try { answer = await hook('PreCompact', agent, {}) } catch (error) { log('PreCompact', error.code ?? error.name) }
      if (!answer?.context) return yield* next()
      // Another request, because this one is its caller's. What it begins with stays, and so does the cache.
      const more = { ...options, messages: [...options.messages, { role: 'user', content: [{ type: 'text', text: answer.context }] }] }
      extended.add(more)
      yield* runtime.stream(more)
    })()
  }, { global: true, prepend: true })

  ctx.on('session/event', guarded('PostCompact', (session, { type, data }) => {
    if (type === 'compaction/summary') summaries.set(session, data.summary.filter(part => part.type === 'text').map(part => part.text).join('\n'))
    if (type !== 'compaction/end' || data.error !== undefined) return
    const agent = ctx.agents.get(session.header.id)
    if (!agent || isSubagent(agent)) return
    saved.add(agent)
    quiet('PostCompact', agent, { trigger: data.sourceCommandId ? 'manual' : 'auto', compact_summary: summaries.get(session), ...owner(ctx, agent) })
    opening.set(agent, quiet('SessionStart', agent, { source: 'compact', ...owner(ctx, agent) }))
  }), { global: true })

  // Until then its handoff is not for others. When all of dsh ends, they see that by themselves.
  const closed = guarded('Closed', agent => { if (saved.delete(agent)) quiet('Closed', agent, {}) })
  ctx.on('workspace/session-archived', ({ sessionId }) => closed(ctx.agents.get(sessionId)), { global: true })
  ctx.on('agent/disposed', ({ agent }) => closed(agent))
}

/** What dsh_transcript.py needs of an event, or nothing: no images, no long results, no copy of the stream. */
function brief({ type, time, data }) {
  const texts = content => (content ?? []).filter(part => part.type === 'text')
  const { message } = data
  if (type === 'user/message') return [{ type, time, data: { source: { kind: data.source.kind }, content: texts(data.content) } }]
  if (type === 'tool/call') return [{ type, time, data }]
  if (type === 'assistant/message') return [{ type, time, data: { message: { id: message.id, content: texts(message.content) } } }]
  if (type !== 'tool/result') return []
  const text = texts(message.content).map(part => part.text).join('\n')
  const short = text.length > 4000 ? text.slice(0, 2000) + '\n…\n' + text.slice(-2000) : text   // a failure shows at either end
  return [{ type, time, data: { message: { toolCallId: message.toolCallId, isError: message.isError, content: [{ type: 'text', text: short }] } } }]
}

/** Writes down what a session did when it is archived or gone, as at the end of a Claude Code session. */
function records(ctx) {
  const worked = new WeakSet()   // since this plugin was loaded: one opened only to be read has nothing new

  const ended = guarded('Ended', agent => {
    if (!agent || isSubagent(agent) || !worked.delete(agent.session)) return
    const { session } = agent, { id, cwd } = session.header
    const file = join(tmpdir(), 'drsg-' + randomUUID())
    writeFileSync(file, JSON.stringify({ session_id: id, cwd, hook_event_name: 'SessionEnd', events: session.ownEvents().flatMap(brief) }), { flag: 'wx', mode: 0o600 })
    const input = openSync(file)
    unlinkSync(file)
    // dsh may be ending, too: this process goes on without it, and so does what it reads.
    const child = spawn('python3', [join(TOOLS, 'dsh-hook.py'), 'Ended'], { cwd, stdio: [input, 'ignore', 'ignore'], detached: true })
    child.on('error', error => log('Ended', error.code ?? error.name))
    child.unref()
    closeSync(input)
  })

  ctx.on('session/event', (session, { type }) => { if (type === 'turn/start') worked.add(session) }, { global: true })
  ctx.on('workspace/session-archived', ({ sessionId }) => ended(ctx.agents.get(sessionId)), { global: true })
  ctx.on('agent/disposed', ({ agent }) => ended(agent))
}

/** The kit's reminders before a turn ends, once in a turn: one more step then follows. */
function reminders(ctx) {
  const reminded = new WeakMap()   // session -> the turn

  /** What was said and called in the turn that is ending. */
  function events(session) {
    const found = []
    for (let at = session.seq - 1; at >= 0; at--) {
      const event = session.eventAt(at)
      if (event.type === 'turn/start') break
      if (event.type !== 'tool/result') found.unshift(...brief(event))
    }
    return found
  }

  ctx.on('agent/turn-stopping', async ({ agent, turn, signal }) => {
    try {
      if (isSubagent(agent) || reminded.get(agent) === turn) return
      const answer = await hook('Stop', agent, { events: events(agent.session) }, { signal: AbortSignal.any([signal, AbortSignal.timeout(TIMEOUT.Stop)]) })
      if (!answer?.remind) return
      reminded.set(agent, turn)
      agent.steer(message(answer.remind))
    } catch (error) { log('Stop', error.code ?? error.name) }
  })
}

/** Names a session that began with an Event after it, as `codex resume` shows it. A name found there stays. */
function nameAfter(ctx, session, title) {
  const titles = ctx.get('sessionTitle')
  if (title && titles && !titles.get(session)) titles.rename(session, title)
}

/** Whether a session, or the one that started this sub-agent, works on an Event and the user has said
 * nothing since. */
const forEvent = new WeakSet()
function worksOnEvent(ctx, agent) {
  while (agent && isSubagent(agent)) agent = ctx.agents.get(agent.session.header.parentSession)
  return forEvent.has(agent)
}

/** What the kit's question becomes in this session: a dialog, a refusal, or nothing. */
function asked(ctx, agent, question, tool) {
  // dsh hands these two on to sub-agents. Auto review has judged the call already, but it may take
  // the words of an Event for a reason to commit.
  const mode = ctx.get('permissionPresets')?.current(agent.session)
  if (mode === 'danger-full-access' || mode === 'auto' && !(tool === 'bash' && worksOnEvent(ctx, agent))) return undefined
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
  const polls = guarded('Poll', watch)(ctx) ?? { add() {}, async remove() {}, async first() {} }
  const giveTools = guarded('Events', eventTools)(ctx, polls) ?? (() => {})
  const openSession = guarded('Lanes', laneMenu)(ctx, polls, giveTools, begin) ?? begin
  guarded('Review', withoutReview)(ctx)
  guarded('Lanes', laneLabel)(ctx)
  guarded('PreCompact', compaction)(ctx)
  guarded('Stop', reminders)(ctx)
  guarded('Ended', records)(ctx)
  let agentsOnly = false
  const noRules = new WeakSet()   // sessions whose project needs none added

  /** Starts a session's part of the kit. `later`: the user has just chosen its lanes. Without a
   * `source` it was open before this plugin was loaded, and has its briefing. */
  async function begin(agent, source, later) {
    polls.add(agent)
    const tools = giveTools(agent)
    if (!source) { if (later) changed.add(agent); return tools }
    const briefing = hook('SessionStart', agent, { source, ...owner(ctx, agent) })
    if (later) opening.set(agent, briefing)   // the user may be typing already: it goes with that message
    const [answer] = await Promise.all([briefing, tools])
    if (!later && answer?.context) agent.inject(message(answer.context))
  }

  for (const agent of ctx.agents.list()) if (!isSubagent(agent)) openSession(agent).catch(error => log('Lanes', error.name))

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
      if (!isSubagent(agent)) await openSession(agent, source)
    } catch (error) { log('SessionStart', error.name) }
  })

  ctx.on('agent/pre-step', async (step, next) => {
    const decision = await next()
    if (decision.kind !== 'enter') return decision
    const added = [], { session } = step.agent
    try {
      const others = step.messages.filter(m => m.source?.kind !== WAKE)
      if (step.messages.some(m => m.source?.kind === 'user')) forEvent.delete(step.agent)
      else if (others.length < step.messages.length) forEvent.add(step.agent)
      if (others.length < step.messages.length) {
        const answer = await hook('Wake', step.agent, { ...owner(ctx, step.agent), hook_event_name: 'UserPromptSubmit', prompt: WAKE_TEXT })
        if (answer?.stop && !others.length) return { kind: 'reject' }
        if (!answer?.stop) added.push(message(answer?.context ?? UNREAD))
        guarded('Name', nameAfter)(ctx, session, answer?.title)
      }
    } catch (error) { log('Wake', error.name) }
    try {
      const news = [await opening.get(step.agent)]
      opening.delete(step.agent)
      if (changed.delete(step.agent)) news.push(await hook('Lanes', step.agent, { ...owner(ctx, step.agent), told: true }))
      added.unshift(...news.filter(answer => answer?.context).map(answer => message(answer.context)))
    } catch (error) { log('Lanes', error.name) }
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
    if (!exec.agent || !GUARDED.has(exec.name) && !SCRIPT.test(exec.name)) return next()
    let question
    try {
      const verdict = await hook('PreToolUse', exec.agent, { tool_name: exec.name, tool_input: exec.arguments })
      if (verdict?.deny) return { kind: 'deny', reason: verdict.deny }
      if (verdict?.failed && SCRIPT.test(exec.name)) return { kind: 'deny', reason: UNCHECKED_SCRIPT }
      question = verdict?.ask ?? (verdict?.failed && /\b(git|gh)\b/.test(exec.arguments?.command) ? UNCHECKED : undefined)
    } catch (error) { log('PreToolUse', error.name) }
    // Another plugin may still refuse; its answer comes first.
    const rest = await next()
    return (question && rest.kind === 'allow' && asked(ctx, exec.agent, question, exec.name)) || rest
  })
}
