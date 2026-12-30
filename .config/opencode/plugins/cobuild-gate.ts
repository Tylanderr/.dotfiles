import path from "node:path"
import { statSync } from "node:fs"
import { fileURLToPath } from "node:url"

type Todo = { id?: string; content: string; status: string; priority?: string }
type Unit = {
  id: string
  label: string
  content: string
  position: number
  // Repository-relative files declared by the todo. Empty means the unit uses
  // the legacy undeclared form and its first write locks exactly one file.
  files: string[]
  // Why the declared file list is unusable; every write is blocked when set.
  invalid?: string
  open: boolean
  approved: boolean
  // Declared files already written under the current approval.
  written: Set<string>
  feedbackRevision: boolean
}
type SessionGate = {
  agent?: string
  approvalAvailable: boolean
  verificationRequested: boolean
  feedbackRevisionAvailable: boolean
  verifyActive: boolean
  verifyAuthorized: boolean
  verifyDirty: boolean
  // Set by a plan-handoff approve until the first todowrite replaces the old list.
  planHandoff: boolean
  verificationTestEdits: Set<string>
  todoLoadFailed: boolean
  todos: Todo[]
  unit?: Unit
  // Production writes recorded by the gate whose tool call has not reported success.
  pendingWrites: Map<string, PendingWrite>
}
type PendingWrite = {
  unit: Unit
  files: string[]
  added: string[]
  fingerprints: Map<string, string>
  approvalAvailable: boolean
  unitApproved: boolean
  feedbackRevisionAvailable: boolean
}

function fingerprint(file: string, worktree: string): string {
  try {
    const stat = statSync(path.resolve(worktree, file))
    return `${stat.size}:${stat.mtimeMs}`
  } catch {
    return "missing"
  }
}

// A gate block the agent may correct and retry within the same turn, so the
// generic "End this turn" suffix is not appended.
class GateRetry extends Error {}

const sessions = new Map<string, SessionGate>()

const readOnlyTools = new Set(["read", "glob", "grep", "list", "todoread", "webfetch", "websearch", "skill"])
const writeTools = new Set(["edit", "write", "apply_patch"])

// Files whose content opencode captures at load: this plugin, the agent
// prompts, and the config that references them.
const watchedFiles: string[] = (() => {
  try {
    const self = fileURLToPath(import.meta.url)
    const root = path.resolve(path.dirname(self), "..")
    return [self, path.join(root, "prompts", "cobuild.txt"), path.join(root, "prompts", "coworker.txt"), path.join(root, "opencode.json")]
  } catch {
    return []
  }
})()

function currentMtime(file: string): number | undefined {
  try {
    return statSync(file).mtimeMs
  } catch {
    return undefined
  }
}

const loadedMtimes = new Map(watchedFiles.map((file) => [file, currentMtime(file)]))
const staleWarnings = new Set<string>()

function staleFiles(): string[] {
  return watchedFiles.filter((file) => currentMtime(file) !== loadedMtimes.get(file))
}

function gate(sessionID: string): SessionGate {
  let state = sessions.get(sessionID)
  if (!state) {
    state = {
      approvalAvailable: false,
      verificationRequested: false,
      feedbackRevisionAvailable: false,
      verifyActive: false,
      verifyAuthorized: false,
      verifyDirty: false,
      planHandoff: false,
      verificationTestEdits: new Set(),
      todoLoadFailed: false,
      todos: [],
      pendingWrites: new Map(),
    }
    sessions.set(sessionID, state)
  }
  return state
}

function repositoryPath(file: unknown, directory: string, worktree: string): string | undefined {
  if (typeof file !== "string" || !file) return undefined
  const resolved = path.resolve(directory, file)
  const relative = path.relative(worktree, resolved).split(path.sep).join("/")
  if (!relative || relative === ".." || relative.startsWith("../") || path.isAbsolute(relative)) return undefined
  return relative
}

// One atomic unit (a behavior change plus its directly related tests and
// support) may span at most this many declared files.
const MAX_UNIT_FILES = 3

// Todo form: `Unit N/M — path[, path...]: symbol — description`.
function makeUnit(todo: Todo, position: number, worktree: string): Unit {
  const label = todo.content.match(/\b(?:Unit \d+\/\d+|Repair \d+)\b/)?.[0] ?? todo.content
  const declared = todo.content.match(/\b(?:Unit \d+\/\d+|Repair \d+)\s+—\s+(.+?):\s+/)?.[1]
  const files: string[] = []
  let invalid: string | undefined
  if (declared) {
    for (const entry of declared.split(",").map((value) => value.trim()).filter(Boolean)) {
      const file = repositoryPath(entry, worktree, worktree)
      if (!file) {
        invalid = `${label} declares a path outside the repository: ${entry}`
        continue
      }
      if (!files.includes(file)) files.push(file)
    }
    if (!invalid && files.length > MAX_UNIT_FILES) {
      invalid = `${label} declares ${files.length} files; one unit may declare at most ${MAX_UNIT_FILES}. Split it into separate units`
    }
  }
  return {
    id: todo.id ?? todo.content,
    label,
    content: todo.content,
    position,
    files,
    invalid,
    open: true,
    approved: false,
    written: new Set(),
    feedbackRevision: false,
  }
}

function fileList(files: string[]): string {
  return files.length ? files.join(", ") : "none"
}

function isUnit(todo: Todo): boolean {
  return /^Unit \d+\/\d+ — /.test(todo.content)
}

function isRepair(todo: Todo): boolean {
  return /^Repair \d+ — /.test(todo.content)
}

function isGated(todo: Todo): boolean {
  return isUnit(todo) || isRepair(todo)
}

function isVerify(todo: Todo): boolean {
  return /^Verify — /.test(todo.content)
}

// With several Verify todos (a completed one plus a newly requested one), the
// open one is current; otherwise the most recent.
function currentVerify(todos: Todo[]): Todo | undefined {
  const verifies = todos.filter(isVerify)
  return verifies.find((todo) => !isClosed(todo)) ?? verifies[verifies.length - 1]
}

function isClosed(todo: Todo): boolean {
  return todo.status === "completed" || todo.status === "cancelled"
}

function gatedLabel(todo: Todo): string | undefined {
  return todo.content.match(/^(Unit \d+\/\d+|Repair \d+) — /)?.[1]
}

// Todo text after its `Unit N/M — ` or `Repair N — ` label, so a renumbered
// todo still matches its earlier entry.
function gatedBody(content: string): string {
  return content.replace(/^(?:Unit \d+\/\d+|Repair \d+) — /, "")
}

function sameGated(a: Todo, b: { id?: string; content: string }): boolean {
  if (a.id && b.id && a.id === b.id) return true
  return a.content === b.content || gatedBody(a.content) === gatedBody(b.content)
}

// A Unit or Repair may become completed only when it is the bound unit with an
// approval, a write, or an open feedback revision behind it, or when it is the
// next open unit and an unused approval covers it (a unit whose declared files
// need no change). Anything else is a completion without an approved change.
function checkCompletions(state: SessionGate, previous: Todo[], next: Todo[]): void {
  const firstOpen = previous.find((todo) => isGated(todo) && !isClosed(todo))
  let approvalUsed = false
  for (const todo of next) {
    if (!isGated(todo) || todo.status !== "completed") continue
    const before = previous.find((candidate) => isGated(candidate) && sameGated(candidate, todo))
    if (before?.status === "completed") continue
    const unit = state.unit
    if (unit && unit.open && (unit.approved || unit.written.size > 0 || unit.feedbackRevision) &&
      sameGated(todo, { id: unit.id, content: unit.content })) continue
    if (state.approvalAvailable && !approvalUsed && before && before === firstOpen) {
      approvalUsed = true
      continue
    }
    throw new Error(`COBUILD GATE: ${gatedLabel(todo) ?? todo.content} cannot be completed without an approved change. Leave it as it was, report, and end this turn.`)
  }
  if (approvalUsed) state.approvalAvailable = false
}

// Re-insert gated todos that a todowrite silently dropped (for example when
// the agent writes only a Verify todo). Units are restored only when the new
// list contains no Unit todos at all, so a deliberate re-plan with renumbered
// units is not duplicated. Repairs are restored by label whenever missing, so
// pending repairs cannot be skipped by omitting them.
function restoreDroppedGated(previous: Todo[], next: Todo[]): Todo[] {
  const nextLabels = new Set(next.map(gatedLabel).filter(Boolean))
  const nextHasUnits = next.some(isUnit)
  const missing = previous.filter((todo) => {
    const label = gatedLabel(todo)
    if (!label || nextLabels.has(label)) return false
    return isRepair(todo) || (isUnit(todo) && !nextHasUnits)
  })
  if (missing.length === 0) return next
  const restored = missing.map((todo) => ({ content: todo.content, status: todo.status, priority: todo.priority ?? "high" }))
  const verifyIndex = next.findIndex(isVerify)
  if (verifyIndex < 0) return [...next, ...restored]
  return [...next.slice(0, verifyIndex), ...restored, ...next.slice(verifyIndex)]
}

function phase(todos: Todo[]): "none" | "implement" | "repair" | "ready" | "verify" | "done" {
  const units = todos.filter(isUnit)
  const verify = currentVerify(todos)
  // A Verify todo without Units (e.g. units dropped from the list) still
  // defines the verification phase rather than disabling the gate state.
  if (units.length === 0 && !verify) return "none"
  if (units.some((todo) => !isClosed(todo))) return "implement"
  const repairs = todos.filter(isRepair)
  if (repairs.some((todo) => !isClosed(todo))) return "repair"
  if (!verify) return "ready"
  return verify.status === "completed" ? "done" : verify.status === "in_progress" ? "verify" : "ready"
}

function nextTodoUnit(state: SessionGate, worktree: string): Unit | undefined {
  const position = state.todos.findIndex((todo) => isGated(todo) && !isClosed(todo))
  const todo = state.todos[position]
  if (!todo) return undefined
  const unit = makeUnit(todo, position, worktree)
  unit.approved = todo.status === "in_progress" || todo.status === "completed"
  return unit
}

function feedbackTodoUnit(state: SessionGate, worktree: string): Unit | undefined {
  let position = state.todos.findIndex((todo) => isGated(todo) && todo.status === "in_progress")
  if (position < 0) {
    for (let index = 0; index < state.todos.length; index += 1) {
      const todo = state.todos[index]
      if (todo && isGated(todo) && todo.status === "completed") position = index
    }
  }
  const todo = state.todos[position]
  if (!todo) return undefined
  const unit = makeUnit(todo, position, worktree)
  unit.approved = todo.status === "in_progress" || todo.status === "completed"
  return unit
}

function isUnitComplete(todos: unknown, unit: Unit): boolean {
  if (!Array.isArray(todos)) return false
  const rows = todos as Todo[]
  const byID = unit.id && rows.findIndex((todo) => todo.id === unit.id)
  const byContent = rows.findIndex((todo) => todo.content === unit.content)
  const index = typeof byID === "number" && byID >= 0
    ? byID
    : byContent >= 0
      ? byContent
      : unit.position
  const todo = rows[index]
  return todo?.status === "completed" &&
    ((todo.id && todo.id === unit.id) || todo.content === unit.content || index === unit.position)
}

function todoPosition(todos: Todo[], unit: Unit): number {
  if (unit.id) {
    const index = todos.findIndex((todo) => todo.id === unit.id)
    if (index >= 0) return index
  }
  const byContent = todos.findIndex((todo) => todo.content === unit.content)
  return byContent >= 0 ? byContent : unit.position
}

async function refreshTodos(state: SessionGate, client: any, sessionID: string, force = false): Promise<void> {
  if (!force && state.todos.length > 0) return
  const response = await client.session.todo({ path: { id: sessionID } })
  if (response.error) throw new Error("could not reload the session todo list")
  if (!Array.isArray(response.data)) throw new Error("session todo response was not a list")
  state.todos = response.data.map((todo: Todo) => ({ id: todo.id, content: todo.content, status: todo.status, priority: todo.priority }))
}

// The CoBuild handoff line, tolerating Markdown emphasis, code spans, and
// curly quotes around the words.
const handoffLine = /Switch[\s*_`]+to[\s*_`]+CoBuild[\s*_`]+and[\s*_`]+send[\s*_`]+exactly[\s*_`]+["'\u201c\u201d*_`]*approve\b/i

// True when the latest assistant message with text is a coworker plan ending
// with the CoBuild handoff line. Assistant messages without text (aborted or
// empty replies, e.g. to an "approve" sent to coworker by mistake) are
// skipped. Failures mean "no", keeping the verification behavior.
async function latestAssistantIsCoworkerPlan(client: any, sessionID: string): Promise<boolean> {
  try {
    const response = await client.session.messages({ path: { id: sessionID } })
    const rows = response?.data
    if (!Array.isArray(rows)) return false
    for (let index = rows.length - 1; index >= 0; index -= 1) {
      const info = rows[index]?.info
      if (info?.role !== "assistant") continue
      const text = (rows[index].parts ?? [])
        .filter((part: any) => part?.type === "text" && typeof part.text === "string" && part.synthetic !== true)
        .map((part: any) => part.text)
        .join("\n")
      if (!text.trim()) continue
      if ((info.agent ?? info.mode) !== "coworker") return false
      return handoffLine.test(text)
    }
  } catch {
    // fall through
  }
  return false
}

function patchPaths(patchText: unknown): string[] {
  if (typeof patchText !== "string") return []
  const paths: string[] = []
  for (const line of patchText.split(/\r?\n/)) {
    const file = line.match(/^\*\*\* (?:Update|Add|Delete) File: (.+)$/)?.[1]
    const move = line.match(/^\*\*\* Move to: (.+)$/)?.[1]
    if (file) paths.push(file.trim())
    if (move) paths.push(move.trim())
  }
  return paths
}

function safeShellCommand(command: unknown, verificationAllowed: boolean): boolean {
  if (typeof command !== "string" || /[;|<>`\n\r]|&&|\|\||\$\(|\$\{|\(\s*\)/.test(command)) return false
  const value = command.trim()
  if (/^(pwd|ls|file|stat|wc)(\s|$)/.test(value)) return true
  if (/^rg\s/.test(value) && !/--pre(?:=|\s|$)/.test(value)) return true
  if (/^git\s+(status|diff|log|show|branch --show-current|rev-parse --show-toplevel|rev-parse --verify -q HEAD)(\s|$)/.test(value)) {
    return !/--(?:output|ext-diff|textconv)(?:=|\s|$)|(?:^|\s)(?:-c|--config-env)(?:=|\s|$)/.test(value)
  }
  if (!verificationAllowed || /(?:--fix|--write|spotless:apply|\bnpx\b|\bnpm exec\b|\bapply\b|skipTests|skipITs|maven\.test\.skip|--?skip(?:-tests)?(?:\b|=)|--passWithNoTests|(?:^|\s)(?:-u|--update-?snapshots?|--bless|--approve)(?:\s|=|$))|(?:^|\s)-D[^\s]*(?:skip|test\.skip|checkstyle\.skip)[^\s]*(?:\s|$)/i.test(unquote(value))) return false
  return verificationCommandPattern.test(value)
}

function testOnlyPath(file: string): boolean {
  const normalized = file.replace(/\\/g, "/")
  const parts = normalized.split("/")
  const lowerParts = parts.map((part) => part.toLowerCase())
  const name = parts.at(-1) ?? ""
  const lowerName = name.toLowerCase()
  const configFile = /^(?:pom\.xml|build\.gradle(?:\.kts)?|settings\.gradle(?:\.kts)?|package\.json|package-lock(?:\.json)?|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|cargo\.lock|poetry\.lock|pipfile\.lock|tsconfig[^/]*\.json|[^/]+\.config\.[^/]+|pytest\.ini|pyproject\.toml|setup\.cfg|cargo\.toml|go\.(?:mod|sum))$/.test(lowerName)
  const configPath = lowerParts.some((part) => part === "config" || part === "configs")
  if (configFile || configPath || /\.(?:properties|ya?ml|toml|ini|conf|gradle)$/.test(lowerName) || /^(?:application|logback|logging)[.-]/.test(lowerName)) return false
  if (lowerParts.some((part) => part === "main" || part === "production" || part === "prod")) return false
  const testDirectories = new Set(["test", "tests", "__tests__", "spec", "specs", "testdata", "test-support", "test-utils", "testing", "__mocks__", "__snapshots__", "fixtures", "snapshots"])
  if (lowerParts.some((part) => testDirectories.has(part))) return true
  return /(?:Test|Tests)\.(?:java|kt)$/.test(name) || /IT\.java$/.test(name) ||
    /Spec\.(?:kt|groovy|scala)$/.test(name) || /_test\.go$/i.test(name) ||
    /^test_.*\.py$/i.test(name) || /_test\.py$/i.test(name) || lowerName === "conftest.py" ||
    /\.(?:test|spec)\.[^.]+$/i.test(name) || /\.snap$/i.test(name)
}

function deletesFile(tool: string, args: any): boolean {
  return (tool === "apply_patch" && typeof args?.patchText === "string" && /^\*\*\* Delete File:/m.test(args.patchText)) ||
    (tool === "write" && typeof args?.content === "string" && args.content.length === 0) ||
    (tool === "edit" && typeof args?.newString === "string" && args.newString.length === 0)
}

// Argument values may be bare or wrapped in single/double quotes. Quoted text
// uses the same safe character class as bare text (no whitespace, `$`, or
// backticks), so quoting cannot introduce expansion or extra arguments.
const safeValue = String.raw`[\w./,:@#+*-]+`
const safeToken = String.raw`[\w./,:@#+*=-]+`
const quoted = (body: string) => String.raw`(?:${body}|'${body}'|"${body}")`
const verificationTool = String.raw`(?:(?:mvn|\.\/mvnw) (?:-Dtest=[\w.*#,-]+ )?test|(?:mvn|\.\/mvnw) (?:verify|compile|test-compile|checkstyle:check)|npm test|npm run (?:test|build|lint|typecheck)|pnpm (?:test|build|lint|typecheck)|yarn (?:test|build|lint|typecheck)|bun test|bun run (?:test|build|lint|typecheck)|pytest|python -m pytest|cargo (?:test|build|check|clippy)|go (?:test|build|vet)|gradle (?:test|build)|\.\/gradlew (?:test|build)|tsc --noEmit|eslint|ruff check|mypy)`
const verificationArgument = String.raw`(?:--|--?[A-Za-z][\w-]*(?:=${quoted(safeValue)})?|${quoted(safeToken)})`
const verificationCommandPattern = new RegExp(String.raw`^${verificationTool}(?:\s+${verificationArgument})*$`)

// Remove quote characters so denylist checks see `'--fix'` as `--fix`.
function unquote(value: string): string {
  return value.replace(/['"]/g, "")
}

function isVerificationCommand(command: unknown): boolean {
  if (typeof command !== "string") return false
  return verificationCommandPattern.test(command.trim())
}

function safeVerificationCommand(command: unknown): boolean {
  if (typeof command !== "string") return false
  const value = command.trim()
  const plain = unquote(value)
  if (/(?:^|\s)(?:publish|deploy|release|install|clean|package|sign|upload|push|apply|--fix|--write|-u|--update|--bless|--approve|npx|npm exec)(?:\s|$)/i.test(plain)) return false
  if (/(?:^|\s)-w(?:\s|$)|--noEmit(?:=|\s+)false|\bnoEmit\s*=\s*false/i.test(plain)) return false
  if (/(?:^|\s)-D[^\s]*(?:skip|checkstyle\.skip)[^\s]*(?:\s|$)/i.test(plain)) return false
  return isVerificationCommand(value)
}

// Paths removed by a plain `git rm [--cached] [-q] [--] <file>...` or
// `rm [-f] [--] <file>...` (directory limit enforced by rm-guard.ts) command, or
// undefined when the command is not that form. No recursion, force, globs,
// quoting, or shell syntax, so every target is one explicit repository file.
function gitRmPaths(command: unknown, directory: string, worktree: string): string[] | undefined {
  if (typeof command !== "string" || /[;|<>`\n\r]|&&|\|\||\$\(|\$\{/.test(command)) return undefined
  const tokens = command.trim().split(/\s+/)
  const plainRm = tokens[0] === "rm"
  if (!plainRm && (tokens[0] !== "git" || tokens[1] !== "rm")) return undefined
  const files: string[] = []
  let flagsDone = false
  for (const token of tokens.slice(plainRm ? 1 : 2)) {
    if (!flagsDone && token === "--") {
      flagsDone = true
      continue
    }
    if (!flagsDone && (plainRm ? token === "-f" : token === "--cached" || token === "-q")) continue
    if (!/^[\w./@+-]+$/.test(token) || token.startsWith("-")) return undefined
    const file = repositoryPath(token, directory, worktree)
    if (!file) return undefined
    files.push(file)
  }
  return files.length ? files : undefined
}

function mutatingPaths(tool: string, args: any, directory: string, worktree: string): string[] | undefined {
  if (tool === "edit" || tool === "write") {
    const file = repositoryPath(args?.filePath, directory, worktree)
    return file ? [file] : undefined
  }
  if (tool === "apply_patch") {
    const files = patchPaths(args?.patchText).map((file) => repositoryPath(file, directory, worktree))
    if (files.some((file) => !file)) return undefined
    return files as string[]
  }
}

const plugin = async ({ directory, worktree, client }: { directory: string; worktree: string; client: any }) => {
  // One line per gate decision in opencode.log (service=cobuild-gate).
  const log = (level: "debug" | "info" | "warn" | "error", message: string, extra: Record<string, unknown> = {}) => {
    try {
      const result = client?.app?.log?.({ body: { service: "cobuild-gate", level, message, extra } })
      if (result && typeof result.catch === "function") result.catch(() => {})
    } catch {
      // logging must never affect the gate
    }
  }

  // opencode reads plugins and agent prompts once per project instance, so
  // edits made while it runs are silently ignored until a restart.
  const warnIfStale = (sessionID: string) => {
    const changed = staleFiles()
    if (changed.length === 0) return
    const key = `${sessionID}:${changed.map((file) => `${file}@${currentMtime(file)}`).join(",")}`
    if (staleWarnings.has(key)) return
    staleWarnings.add(key)
    const names = changed.map((file) => path.basename(file)).join(", ")
    log("warn", "gate files changed since load", { files: changed })
    try {
      const result = client?.tui?.showToast?.({
        body: {
          title: "CoBuild gate is stale",
          message: `${names} changed since opencode loaded it. Restart opencode to use the new version.`,
          variant: "warning",
          duration: 10000,
        },
      })
      if (result && typeof result.catch === "function") result.catch(() => {})
    } catch {
      // toast is best effort
    }
  }

  return {
  "chat.message": async (input: any, output: any) => {
    const state = gate(input.sessionID)
    state.agent = input.agent
    state.planHandoff = false
    if (input.agent === "cobuild" || input.agent === "coworker") warnIfStale(input.sessionID)
    if (input.agent !== "cobuild") {
      state.approvalAvailable = false
      state.feedbackRevisionAvailable = false
      state.verifyActive = false
      state.verifyAuthorized = false
      return
    }

    // The first non-synthetic text part is the user's prompt. Ignore editor
    // context attached after it when determining exact approval.
    const prompt = output.parts.find((part: any) => part.type === "text" && part.synthetic !== true)
    const userText = prompt?.type === "text" ? prompt.text.trim() : ""
    if (userText === "approve") {
      state.approvalAvailable = false
      state.feedbackRevisionAvailable = false
      state.todoLoadFailed = false
      let branch = "ignored"
      let currentPhase: ReturnType<typeof phase> | undefined
      try {
        await refreshTodos(state, client, input.sessionID, true)
        currentPhase = phase(state.todos)
        const handoff = currentPhase === "none" || currentPhase === "done" ||
          ((currentPhase === "ready" || currentPhase === "verify") &&
            await latestAssistantIsCoworkerPlan(client, input.sessionID))
        if (handoff) {
          // Plan handoff: this approve covers the plan and Unit 1. The first
          // write is validated against the Unit todo created this turn. A
          // finished or abandoned earlier plan is replaced by the new list.
          state.unit = undefined
          state.approvalAvailable = true
          state.verificationRequested = false
          state.verifyActive = false
          state.verifyAuthorized = false
          state.verifyDirty = false
          state.verificationTestEdits.clear()
          state.planHandoff = currentPhase !== "none"
          branch = "handoff"
        } else if (currentPhase === "implement" || currentPhase === "repair") {
          const next = nextTodoUnit(state, worktree)
          if (next) {
            if (currentPhase === "repair" && !isRepair({ id: next.id, content: next.content, status: "pending" })) {
              branch = "repair-phase without pending Repair"
            } else {
              next.approved = true
              state.unit = next
              state.approvalAvailable = true
              state.verificationRequested = false
              branch = "unit"
            }
          }
        } else if (currentPhase === "ready" || currentPhase === "verify") {
          const completedRepair = currentPhase === "verify" && state.unit &&
            isRepair({ id: state.unit.id, content: state.unit.content, status: "completed" }) && !state.unit.open
          if (currentPhase === "ready" || completedRepair) {
            state.verifyDirty = false
          }
          state.unit = undefined
          state.verifyActive = true
          state.verifyAuthorized = true
          state.verificationRequested = true
          branch = "verify"
        } else {
          state.unit = undefined
          state.verifyActive = false
          state.verifyAuthorized = false
          state.verificationRequested = false
        }
      } catch {
        state.todoLoadFailed = true
        branch = "todo load failed"
      }
      log("info", "approve", {
        sessionID: input.sessionID,
        phase: currentPhase,
        branch,
        approvalAvailable: state.approvalAvailable,
        unit: state.unit?.label,
        unitApproved: state.unit?.approved,
        verifyAuthorized: state.verifyAuthorized,
      })
      return
    }

    state.approvalAvailable = false
    state.todoLoadFailed = false
    try {
      await refreshTodos(state, client, input.sessionID, true)
    } catch {
      state.todoLoadFailed = true
    }
    state.verificationRequested = /\b(test|tests|testing|verify|verification|validate|validation|build|compile|lint|typecheck)\b/i.test(userText)
    if (phase(state.todos) === "verify" || (phase(state.todos) === "ready" && state.verifyActive)) {
      state.verifyActive = state.verifyAuthorized
      state.verificationRequested = state.verifyAuthorized || state.verificationRequested
      return
    }
    if (phase(state.todos) === "repair" && (!state.unit || !state.unit.open || !isRepair({ id: state.unit.id, content: state.unit.content, status: "in_progress" }))) {
      state.unit = undefined
      state.feedbackRevisionAvailable = false
      return
    }
    // After Verify completes, further work is a new ad-hoc plan (section 1b),
    // never a feedback revision of a finished unit.
    if (phase(state.todos) === "done") {
      state.unit = undefined
      state.feedbackRevisionAvailable = false
      return
    }
    // A unit that was approved but never written (e.g. an approve whose
    // writes were all blocked) is not a feedback target; the approval lapses
    // with this message and the target is recomputed from the todo list.
    if (state.unit && state.unit.open && state.unit.written.size === 0) state.unit = undefined
    if (!state.unit || !state.unit.open) {
      state.unit = feedbackTodoUnit(state, worktree)
    }
    state.feedbackRevisionAvailable = Boolean(state.unit)
    if (state.feedbackRevisionAvailable && state.unit) {
      state.unit.open = true
      state.unit.written.clear()
      state.unit.feedbackRevision = true
    }
  },

  event: async ({ event }: { event: any }) => {
    if (event.type !== "todo.updated") return
    const state = sessions.get(event.properties.sessionID)
    if (!state || state.agent !== "cobuild") return
    state.todos = event.properties.todos.map((todo: Todo) => ({ id: todo.id, content: todo.content, status: todo.status, priority: todo.priority }))
    if (phase(state.todos) === "verify" && state.verifyAuthorized) state.verifyActive = true
    if (phase(state.todos) === "repair" || phase(state.todos) === "done") {
      state.verifyActive = false
      state.verifyAuthorized = false
      state.verificationRequested = false
    }
  },

  "tool.execute.before": async (input: any, output: any) => {
    const state = gate(input.sessionID)
    if (state.agent !== "cobuild") return

    if (readOnlyTools.has(input.tool)) return

    if (input.tool === "todowrite") {
      if (Array.isArray(output.args?.todos)) {
        if (state.todos.length === 0) {
          try {
            await refreshTodos(state, client, input.sessionID)
          } catch {
            // Without the previous list there is nothing to restore.
          }
        }
        const incoming = output.args.todos as Todo[]
        const replacing = state.planHandoff && incoming.some((todo) => isUnit(todo) && !isClosed(todo))
        if (replacing) {
          // New plan after a finished/abandoned one: the new list stands alone,
          // so old Units, Repairs, and Verify are neither restored nor kept.
          const old = state.todos
          const stale = (todo: Todo) => (isGated(todo) || isVerify(todo)) &&
            old.some((before) => (isGated(before) || isVerify(before)) &&
              ((before.id && before.id === todo.id) || before.content === todo.content))
          const kept = incoming.filter((todo) => !stale(todo))
          incoming.splice(0, incoming.length, ...kept)
          state.planHandoff = false
          state.todos = []
        } else {
          const restored = restoreDroppedGated(state.todos, incoming)
          if (restored !== incoming) incoming.splice(0, incoming.length, ...restored)
          checkCompletions(state, state.todos, incoming)
        }
      }
      if (state.unit && Array.isArray(output.args?.todos)) {
        const currentIndex = todoPosition(output.args.todos, state.unit)
        if (currentIndex >= 0) {
          for (let index = currentIndex + 1; index < output.args.todos.length; index += 1) {
            const todo = output.args.todos[index]
            if (isGated(todo) && todo.status !== "cancelled") todo.status = "pending"
          }
        }
      }
      if (Array.isArray(output.args?.todos)) {
        const todos = output.args.todos as Todo[]
        const verify = currentVerify(todos)
        const existingVerify = currentVerify(state.todos)
        if (verify?.status === "in_progress" && existingVerify?.status === "completed") {
          throw new Error("a completed Verify todo cannot be reopened; report the new verification request instead")
        }
        if (verify?.status === "in_progress" && existingVerify?.status !== "in_progress" && !state.verifyAuthorized) {
          throw new Error('a fresh exact "approve" is required before starting verification')
        }
        state.todos = todos.map((todo) => ({ id: todo.id, content: todo.content, status: todo.status, priority: todo.priority }))
        if (phase(state.todos) === "repair") {
          state.verifyActive = false
          state.verifyAuthorized = false
          state.verificationRequested = false
        }
        if (phase(state.todos) === "verify" && state.verifyAuthorized) state.verifyActive = true
        if (phase(state.todos) === "ready" && verify) {
          state.verifyActive = false
          state.verificationRequested = false
          state.verifyAuthorized = false
        }
        if (phase(state.todos) === "done") {
          state.verifyActive = false
          state.verifyAuthorized = false
          state.verificationRequested = false
        }
      }
      return
    }

    try {
      // A `git rm` of explicit files is gated exactly like a write to them.
      const gitRm = input.tool === "bash" ? gitRmPaths(output.args?.command, directory, worktree) : undefined
      if (input.tool === "bash" && !gitRm) {
        const verificationPhase = phase(state.todos) === "verify" || (phase(state.todos) === "ready" && state.verifyActive)
        const verificationAllowed = state.verifyAuthorized && verificationPhase
        const preapprovalCheck = state.verificationRequested && !verificationPhase
        const command = output.args?.command
        if (safeShellCommand(command, false)) return
        if (!verificationAllowed && !preapprovalCheck && isVerificationCommand(command)) {
          throw new Error(`verification is not active (phase: ${phase(state.todos)}, authorized: ${state.verifyAuthorized}); a fresh exact "approve" at the final gate starts it`)
        }
        if (verificationAllowed && verificationPhase && !safeVerificationCommand(command)) throw new Error("verification command or arguments are outside the strict verification allowlist")
        if (!safeShellCommand(command, verificationAllowed || preapprovalCheck)) throw new Error("shell command is outside the read-only/verification allowlist")
        if (verificationAllowed && verificationPhase && state.verifyDirty && isVerificationCommand(output.args?.command)) state.verifyDirty = false
        return
      }

      // A pending write whose files are unchanged on disk never succeeded (the
      // tool failed after passing the gate), so give back what it consumed.
      for (const [id, pending] of state.pendingWrites) {
        state.pendingWrites.delete(id)
        if (!pending.files.every((file) => fingerprint(file, worktree) === pending.fingerprints.get(file))) continue
        for (const file of pending.added) pending.unit.written.delete(file)
        pending.unit.approved = pending.unit.approved || pending.unitApproved || pending.approvalAvailable
        if (pending.feedbackRevisionAvailable) state.feedbackRevisionAvailable = true
        if (pending.approvalAvailable) state.approvalAvailable = true
      }

      // Only a write that passes every check spends an approval. Blocks before
      // that point leave it intact, so a corrected retry in this turn works.
      if (!writeTools.has(input.tool) && !gitRm) {
        throw new GateRetry(`the ${input.tool} tool is not available to CoBuild; use read, glob, or grep to inspect and edit, write, or apply_patch for the unit's declared files. Nothing was spent; any "approve" is still available`)
      }
      const approvedThisTurn = state.approvalAvailable
      const priorUnitApproved = state.unit?.approved ?? false
      const priorFeedbackAvailable = state.feedbackRevisionAvailable
      if (state.todoLoadFailed) throw new Error("could not reload the session todo list; send a fresh exact approve or feedback message to retry")

      const paths = gitRm ?? mutatingPaths(input.tool, output.args, directory, worktree)
      if (!paths) throw new GateRetry('could not resolve all write paths inside the repository; use paths inside the worktree and retry. Nothing was spent; any "approve" is still available')
      const targets = [...new Set(paths)]
      if (targets.length === 0) throw new GateRetry('could not determine which file this write changes; retry with an explicit file. Nothing was spent; any "approve" is still available')
      const currentPhase = phase(state.todos)
      if (currentPhase === "verify" || (currentPhase === "ready" && state.verifyActive)) {
        if (!state.verifyAuthorized) throw new Error('a fresh exact "approve" is required before automatic verification repairs')
        if (gitRm) throw new Error("git rm is not available during verification; create an approved Repair todo")
        if (paths.length !== 1) throw new Error("an automatic test-only repair may change exactly one file per write")
        if (input.tool !== "edit" && input.tool !== "write" && input.tool !== "apply_patch") throw new Error("only edit, write, or apply_patch may make an automatic test-only repair")
        if (deletesFile(input.tool, output.args)) throw new Error("automatic verification repairs may not delete files; create an approved Repair todo")
        if (!paths.every(testOnlyPath)) throw new Error("production/config/ambiguous change: add a Repair N — path[, path]: symbol — description todo, report, and end the turn at the approval gate")
        if (state.verifyDirty) throw new Error("rerun verification and inspect its output before another automatic test-only repair")
        state.verifyDirty = true
        for (const file of paths) state.verificationTestEdits.add(file)
        return
      }

      if (!state.unit) {
        if (!approvedThisTurn) throw new Error('no unused exact "approve" authorizes a write')
        await refreshTodos(state, client, input.sessionID)
        // A parallel write may have bound the unit while this one awaited.
        if (!state.unit) {
          const next = nextTodoUnit(state, worktree)
          if (!next) {
            // Nothing was authorized yet, so the approval is not spent: the
            // agent records the Unit todo and retries the write.
            throw new GateRetry('no Unit todo exists yet. Record the pending Unit todo (Unit N/M — path[, path]: symbol — description) with todowrite, then retry this write in this turn; the "approve" is still available')
          }
          if (next.invalid) throw new Error(next.invalid)
          if (next.files.length && targets.some((file) => !next.files.includes(file))) {
            throw new GateRetry(`the next pending unit is ${next.label}, which may change only ${fileList(next.files)}. Retry with one of those files; the "approve" is still available`)
          }
          // Transfer the approval to the unit, as a todowrite would have.
          next.approved = true
          state.unit = next
          state.approvalAvailable = false
        }
      } else if (!state.unit.open) {
        throw new Error("the current unit is complete; wait for a fresh exact user approval")
      }

      const unit = state.unit
      if (unit.invalid) throw new Error(unit.invalid)
      if (unit.files.length === 0) {
        // Legacy todo without declared files: the first write locks one file.
        if (targets.length !== 1) {
          throw new Error(`${unit.label} declares no files, so its first write must change exactly one file; declare the unit's files in its todo (Unit N/M — path[, path]: symbol — description)`)
        }
        unit.files = [targets[0]]
      }
      const undeclared = targets.filter((file) => !unit.files.includes(file))
      if (undeclared.length) {
        throw new GateRetry(`${fileList(undeclared)} is not declared for ${unit.label}; only ${fileList(unit.files)} may change. Retry with a declared file, or if this unit really needs that file, report it and end the turn. Nothing was spent`)
      }
      if (!approvedThisTurn && !unit.approved && !state.feedbackRevisionAvailable && unit.written.size === 0) {
        throw new Error('a fresh exact "approve" or feedback message is required before writing')
      }

      // Declared files, production or test, may be written repeatedly until
      // the unit's todo completes; scope is bounded by the declared files and
      // by the unit closing on completion.
      const added = targets.filter((file) => !unit.written.has(file))
      state.pendingWrites.set(String(input.callID ?? `${Date.now()}-${Math.random()}`), {
        unit,
        files: targets,
        added,
        fingerprints: new Map(targets.map((file) => [file, fingerprint(file, worktree)])),
        approvalAvailable: approvedThisTurn,
        unitApproved: priorUnitApproved,
        feedbackRevisionAvailable: priorFeedbackAvailable,
      })
      for (const file of targets) unit.written.add(file)
      state.approvalAvailable = false
      state.unit.approved = false
      if (!state.unit.feedbackRevision) state.feedbackRevisionAvailable = false
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error)
      log("warn", "gate blocked tool", {
        tool: input.tool,
        reason: message,
        retry: error instanceof GateRetry,
        phase: phase(state.todos),
        approvalAvailable: state.approvalAvailable,
        unit: state.unit?.label,
        unitApproved: state.unit?.approved,
      })
      if (error instanceof GateRetry) throw new Error(`COBUILD GATE: ${message}.`)
      throw new Error(`COBUILD GATE: ${message}. End this turn. A new exact "approve" or feedback message may retry.`)
    }
  },

  "tool.execute.after": async (input: any, output: any) => {
    const state = gate(input.sessionID)
    if (state.agent !== "cobuild") return

    if (input.callID !== undefined) state.pendingWrites.delete(String(input.callID))

    if (input.tool === "todowrite" && Array.isArray(input.args?.todos)) {
      state.todos = input.args.todos.map((todo: Todo) => ({ id: todo.id, content: todo.content, status: todo.status, priority: todo.priority }))
      // A plan-handoff approve is a session-wide flag until Unit todos exist.
      // Once they do, bind it to Unit 1 like a normal unit approval, so it
      // survives a blocked write and only a successful write spends it.
      if (state.approvalAvailable && !state.unit && phase(state.todos) === "implement" &&
        !state.todos.some((todo) => isGated(todo) && todo.status === "completed")) {
        const next = nextTodoUnit(state, worktree)
        if (next && isUnit({ id: next.id, content: next.content, status: "pending" })) {
          next.approved = true
          state.unit = next
          state.approvalAvailable = false
          log("info", "handoff approval bound", { unit: next.label, files: next.files })
        }
      }
      const verify = currentVerify(state.todos)
      if (verify?.status === "completed") {
        const files = [...state.verificationTestEdits].sort()
        output.output += `\n\nCOBUILD VERIFICATION: Verify completed. Automatic test-only edits: ${files.length ? files.join(", ") : "none"}. Include each file and its reason in the final summary.`
        state.verifyActive = false
        state.verifyAuthorized = false
        state.verificationRequested = false
        state.verifyDirty = false
        state.verificationTestEdits.clear()
      } else if (phase(state.todos) === "verify") {
        state.verifyActive = state.verifyAuthorized
      } else if (phase(state.todos) === "repair") {
        state.verifyActive = false
        state.verifyAuthorized = false
        state.verificationRequested = false
      } else if (phase(state.todos) === "ready" && verify) {
        state.verifyActive = false
        state.verificationRequested = false
        state.verifyAuthorized = false
      }
    }

    if (input.tool === "edit" || input.tool === "write" || input.tool === "apply_patch") {
      const paths = mutatingPaths(input.tool, input.args, directory, worktree) ?? []
      if ((phase(state.todos) === "verify" || (phase(state.todos) === "ready" && state.verifyActive)) && paths.every(testOnlyPath)) {
        output.output += `\n\nCOBUILD VERIFICATION: Automatic test-only repair in ${paths.join(", ")}. Re-run relevant verification and inspect the output before making another repair.`
        return
      }
    }

    if (!state.unit) return

    if (input.tool === "todowrite" && Array.isArray(input.args?.todos)) {
      if (isUnitComplete(input.args.todos, state.unit)) {
        state.unit.open = false
        state.unit.feedbackRevision = false
        state.unit.approved = false
      }
    }
    if (["edit", "write", "apply_patch"].includes(input.tool) ||
      (input.tool === "bash" && gitRmPaths(input.args?.command, directory, worktree))) {
      const unit = state.unit
      output.output += unit.feedbackRevision
        ? `\n\nCOBUILD GATE: Revision edit for ${unit.label} (unit files: ${fileList(unit.files)}). Continue only revisions to this unit within its declared files. You may make additional edits for this feedback; when done, complete only this todo, report, and end your turn. A fresh exact "approve" is required before another unit.`
        : `\n\nCOBUILD GATE: Approved write for ${unit.label} (unit files: ${fileList(unit.files)}). Further writes to these files are allowed only for this unit's change and the tests that directly cover it. When done, complete only this todo, report, and end your turn. A fresh exact "approve" is required before another unit.`
    }
  },
  }
}

export default plugin
