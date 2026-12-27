// The kit's plugin for dsh (deepseek-harness). It only carries events to dsh-hook.py and the
// answers back; what they mean is decided in Python, by the scripts Claude Code and Codex use.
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
const TIMEOUT = { SessionStart: 16000, UserPromptSubmit: 11000 }

export const name = 'drsg-kit'
export const inject = ['agents']

/** One line about a failure: the event and the kind of error, never what the session said. */
function log(event, what) {
  try {
    mkdirSync(join(MEMORY, 'logs'), { recursive: true })
    appendFileSync(join(MEMORY, 'logs', 'dsh.log'), `${new Date().toISOString()} ${event}: ${what}\n`)
  } catch {}
}

/** The answer of dsh-hook.py, or undefined when it has none or fails. */
function hook(event, agent, fields) {
  const { id, cwd } = agent.session.header
  return new Promise(resolve => {
    const child = spawn('python3', [join(TOOLS, 'dsh-hook.py'), event],
      { cwd, stdio: ['pipe', 'pipe', 'ignore'], signal: AbortSignal.timeout(TIMEOUT[event]) })
    const parts = []
    child.stdout.on('data', part => parts.push(part))
    child.stdin.on('error', () => {})
    let failed
    child.on('error', error => { failed = error.name === 'AbortError' ? 'timeout' : error.code ?? error.name })
    child.on('close', (code, signal) => {
      if (failed || code !== 0) { log(event, failed ?? `exit ${code ?? signal}`); return resolve() }
      const text = Buffer.concat(parts).toString()
      try { resolve(text.trim() ? JSON.parse(text) : undefined) } catch { log(event, 'unreadable answer'); resolve() }
    })
    child.stdin.end(JSON.stringify({ session_id: id, cwd, hook_event_name: event, ...fields }))
  })
}

/** Context from the kit. With `user` as its source it would become the session's title. */
const message = text => ({ id: randomUUID(), role: 'user', content: [{ type: 'text', text }], source: { kind: 'drsg-harness-kit' } })

/** What the user typed for this step. */
const typed = messages => messages.filter(m => m.source?.kind === 'user')
  .flatMap(m => m.content).filter(part => part.type === 'text').map(part => part.text).join('\n')

const isSubagent = agent => agent.session.header.origin === 'subagent'

function token() {
  const line = readFileSync(join(MEMORY, 'env'), 'utf8').split('\n').find(row => row.startsWith('DRSG_TOKEN='))
  return line?.slice('DRSG_TOKEN='.length).trim().replace(/^["']|["']$/g, '') ?? ''
}

export function apply(ctx) {
  // The memory server's token goes from the kit's own file into this process, not into a dsh file.
  ctx.on('internal/config', (fiber, next) => {
    const config = next()
    // dsh asks once without a configuration, too.
    if (!config || !String(fiber.entry?.id).endsWith('drsg-kit-memory')) return config
    try {
      return { ...config, headers: { ...config.headers, Authorization: `Bearer ${token()}` } }
    } catch (error) { log('token', error.code ?? error.name); return config }
  }, { global: true, prepend: true })

  ctx.on('agent/created', async ({ agent, source }) => {
    try {
      if (isSubagent(agent)) return
      const answer = await hook('SessionStart', agent, { source })
      if (answer?.context) agent.inject(message(answer.context))
    } catch (error) { log('SessionStart', error.name) }
  })

  ctx.on('agent/pre-step', async (step, next) => {
    const decision = await next()
    try {
      const prompt = decision.kind === 'enter' && !isSubagent(step.agent) ? typed(step.messages) : ''
      const answer = prompt && await hook('UserPromptSubmit', step.agent, { prompt })
      if (answer?.context) return { ...decision, messages: [...decision.messages, message(answer.context)] }
    } catch (error) { log('UserPromptSubmit', error.name) }
    return decision
  })
}
