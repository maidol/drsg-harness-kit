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
const TIMEOUT = { SessionStart: 16000, Rules: 11000, UserPromptSubmit: 11000, PreToolUse: 10000 }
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

/** The answer of dsh-hook.py: undefined when it has none, { failed: true } when it fails. */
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
      if (failed || code !== 0) { log(event, failed ?? `exit ${code ?? signal}`); return resolve({ failed: true }) }
      const text = Buffer.concat(parts).toString()
      try { resolve(text.trim() ? JSON.parse(text) : undefined) } catch { log(event, 'unreadable answer'); resolve({ failed: true }) }
    })
    child.stdin.end(JSON.stringify({ session_id: id, cwd, hook_event_name: event, ...fields }))
  })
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
      const answer = await hook('SessionStart', agent, { source })
      if (answer?.context) agent.inject(message(answer.context))
    } catch (error) { log('SessionStart', error.name) }
  })

  ctx.on('agent/pre-step', async (step, next) => {
    const decision = await next()
    if (decision.kind !== 'enter') return decision
    const added = [], { session } = step.agent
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
      const answer = prompt && await hook('UserPromptSubmit', step.agent, { prompt })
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
