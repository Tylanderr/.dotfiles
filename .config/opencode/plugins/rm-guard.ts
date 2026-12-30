import path from "node:path"
import { realpathSync } from "node:fs"

// Hard backstop for `rm`: any rm invocation made through the bash tool must
// only touch paths strictly inside the directory opencode is running in.
// Fails closed: anything that cannot be resolved statically is blocked.

type Tok = { text: string; expands: boolean; glob: boolean }
type Seg = Tok[]
type Parsed = { segs: Seg[]; hidden: Set<Seg> }

// Shell keywords that can precede a command.
const KEYWORDS = new Set(["{", "!", "if", "then", "else", "elif", "do", "while", "until"])
// Commands that run another command given as their trailing arguments.
const WRAP_PREFIX = new Set(["sudo", "doas", "command", "builtin", "env", "time", "nice", "nohup", "exec"])
// Flags of WRAP_PREFIX commands that change directory or re-split the command line.
const CHDIR_FLAG = /^(-C|-D|-S|--chdir|--split-string)/
const WRAPPERS = new Set([
  "xargs", "timeout", "find", "ionice", "stdbuf", "parallel", "watch", "busybox", "setsid", "chroot", "unshare", "flock",
  "trap", "coproc", "function", "ssh", "strace", "ltrace", "nsenter", "systemd-run", "tmux", "screen", "at", "batch", "sg", "runuser",
])
// Programs that take a command/program text as an argument.
const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh", "fish", "eval", "su", "script"])
const INTERPRETERS = new Set(["python", "python3", "perl", "ruby", "node", "bun", "deno", "php", "lua", "awk", "gawk", "nvim", "vim", "vi", "ex"])
const STDIN_SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh", "fish"])
const CD = new Set(["cd", "pushd", "popd", "chdir"])
// Commands that can create symlinks/files that a same-command rm could then traverse.
const MAKERS = new Set(["ln", "mv", "cp", "install", "rsync", "tar", "unzip", "mount"])
const GIT_MAKERS = new Set(["checkout", "switch", "restore", "clone", "pull", "merge", "rebase", "reset", "stash", "cherry-pick", "apply", "am", "worktree"])
const ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*=/
// "rm" as a word inside a larger string; quotes and backslashes are stripped first.
const RM_RE = /(^|[\s;&|(`{}=!:])(\S*\/)?rm(?![A-Za-z0-9_.\/-])/
const mentionsRm = (t: Tok) => RM_RE.test(t.text.replace(/[\\'"]/g, ""))

function base(t: string) {
  return t.split("/").pop() ?? t
}

function prefixish(t: string) {
  const b = base(t)
  return KEYWORDS.has(b) || WRAP_PREFIX.has(b) || ASSIGN.test(t) || t.startsWith("-")
}

// Splits a command into simple-command segments. Substitutions ($(...) and
// backticks, also inside double quotes) become their own segments. A segment
// that is the continuation of a substitution used as the command name (for
// example `$(which rm) -rf x`) is reported in `hidden`.
function tokenize(src: string): Parsed {
  const segs: Seg[] = []
  const hidden = new Set<Seg>()
  let seg: Seg = []
  let cur = ""
  let has = false
  let expands = false
  let glob = false
  let pendingHidden = false
  let depth = 0
  const stack: { q: "" | "'" | '"'; depth: number; bt: boolean; cmdPos: boolean }[] = []
  const endTok = () => {
    if (has) seg.push({ text: cur, expands, glob })
    cur = ""; has = false; expands = false; glob = false
  }
  const endSeg = () => {
    endTok()
    if (seg.length) {
      segs.push(seg)
      if (pendingHidden) { hidden.add(seg); pendingHidden = false }
    }
    seg = []
  }
  const cmdPos = () => seg.every((t) => prefixish(t.text)) && (!has || (seg.length === 0 && !ASSIGN.test(cur)))
  let q: "" | "'" | '"' = ""
  for (let i = 0; i < src.length; i++) {
    const c = src[i]
    if (q === "'") {
      if (c === "'") q = ""
      else cur += c
      continue
    }
    if (c === "\\") {
      const n = src[i + 1]
      if (n === undefined) continue
      if (n === "\n") { i++; continue }
      cur += n; has = true; i++
      continue
    }
    if (c === "`") {
      const top = stack[stack.length - 1]
      if (top && top.bt) {
        endSeg(); stack.pop(); q = top.q
        if (top.cmdPos) pendingHidden = true
      } else {
        const cp = cmdPos()
        endSeg(); stack.push({ q, depth, bt: true, cmdPos: cp }); q = ""
      }
      continue
    }
    if (c === "$" && src[i + 1] === "(") {
      const cp = cmdPos()
      endSeg(); stack.push({ q, depth, bt: false, cmdPos: cp }); depth++; q = ""; i++
      continue
    }
    if (q === '"') {
      if (c === '"') q = ""
      else {
        if (c === "$") expands = true
        cur += c
      }
      continue
    }
    if (c === "'" || c === '"') { q = c; has = true; continue }
    if (c === "#" && !has) {
      while (i < src.length && src[i] !== "\n") i++
      i--
      continue
    }
    if (c === ")") {
      endSeg(); depth--
      const top = stack[stack.length - 1]
      if (top && !top.bt && depth === top.depth) {
        stack.pop(); q = top.q
        if (top.cmdPos) pendingHidden = true
      }
      continue
    }
    if (c === "(") { endSeg(); depth++; continue }
    if (c === ";" || c === "&" || c === "|" || c === "\n") {
      // keep redirection forms like 2>&1 / >&2 / &> attached to the segment
      if (c === "&" && (cur.endsWith(">") || cur.endsWith("<") || src[i + 1] === ">")) { cur += c; has = true; continue }
      endSeg(); pendingHidden = false
      continue
    }
    if (c === " " || c === "\t") { endTok(); continue }
    if (c === "$" || c === "{") expands = true
    if (c === "~" && !has) expands = true
    if (c === "*" || c === "?" || c === "[") glob = true
    cur += c; has = true
  }
  endSeg()
  return { segs, hidden }
}

function realish(p: string): string {
  // realpath of the deepest existing ancestor; the final component is not
  // dereferenced because rm unlinks a symlink rather than following it.
  const parent = path.dirname(p)
  let head = parent
  const rest: string[] = []
  for (;;) {
    try {
      head = realpathSync(head)
      break
    } catch {
      const up = path.dirname(head)
      if (up === head) break
      rest.unshift(path.basename(head))
      head = up
    }
  }
  return path.join(head, ...rest, path.basename(p))
}

const WILD = /[*?[]/

function checkTarget(tok: Tok, cwd: string, root: string): string | undefined {
  const t = tok.text
  if (tok.expands) return `"${t}" uses shell expansion that cannot be resolved safely`
  if (t === "") return "empty path"
  const parts = t.split("/")
  // ".." is resolved physically by the kernel (after following symlinks), so a
  // lexical check cannot be trusted.
  if (parts.includes("..")) return `"${t}" contains ".." which cannot be verified`
  let lit = t
  // A trailing slash makes the kernel follow a final symlink.
  const follow = !tok.glob && (t.endsWith("/") || t.endsWith("/."))
  if (tok.glob) {
    // Only the final component may be a glob; wildcard directories could match
    // symlinks that lead outside the root.
    const last = parts.length - 1
    const i = parts.findIndex((s) => WILD.test(s))
    if (i !== last || t.endsWith("/")) return `"${t}" is a glob that is not confined to the final path component`
    const g = parts[last]
    if (g.startsWith(".") || g.startsWith("[")) return `"${t}" is a dotfile glob`
    lit = parts.slice(0, last).join("/") || (t.startsWith("/") ? "/" : ".")
    // the glob expands to children of lit
    lit = path.join(lit, "x")
  }
  const resolved = path.resolve(cwd, lit)
  const real = follow ? path.dirname(realish(path.join(resolved, "x"))) : realish(resolved)
  const inside = (p: string) => p.startsWith(root + path.sep)
  if (!inside(resolved) || !inside(real)) return `"${t}" resolves outside ${root}`
  const rel = path.relative(root, real).split(path.sep)
  if (rel.includes(".git")) return `"${t}" is inside .git`
  return undefined
}

export function checkCommand(command: string, cwd: string, workdir?: string): string | undefined {
  let root: string
  try { root = realpathSync(cwd) } catch { root = path.resolve(cwd) }
  // Relative paths are resolved from the bash tool's working directory.
  let wd = root
  if (workdir) {
    const w = path.resolve(root, workdir)
    try { wd = realpathSync(w) } catch { wd = w }
  }
  const { segs, hidden } = tokenize(command)
  let sawCd = false
  let sawMaker = false
  const rms: Seg[] = []
  for (const seg of segs) {
    if (hidden.has(seg)) return "a command name produced by a substitution cannot be verified; call rm directly with explicit paths"
    let i = 0
    let wrap = ""
    while (i < seg.length) {
      const w = seg[i].text
      const b = base(w)
      if (KEYWORDS.has(b) || ASSIGN.test(w)) { i++; continue }
      if (WRAP_PREFIX.has(b)) { wrap ||= b; i++; continue }
      if (wrap && w.startsWith("-")) {
        if (CHDIR_FLAG.test(w)) return `${wrap} ${w} changes directory or re-parses the command and cannot be verified`
        if (wrap === "command" && /^-[vV]/.test(w)) { i = seg.length; break }
        i++; continue
      }
      break
    }
    if (i >= seg.length) continue
    const word = seg[i]
    const cmd = base(word.text)
    const args = seg.slice(i + 1)
    if (/[${]/.test(word.text) || word.glob) return `command name "${word.text}" uses expansion or a glob and cannot be verified`
    if (CD.has(cmd)) sawCd = true
    if (MAKERS.has(cmd) || (cmd === "git" && args.some((a) => GIT_MAKERS.has(a.text)))) sawMaker = true
    if (cmd === "rm") { rms.push(args); continue }
    if (wrap && args.some(mentionsRm)) return `rm invoked through ${wrap} cannot be verified; call rm directly with explicit paths`
    if (WRAPPERS.has(cmd) && args.some(mentionsRm)) {
      return `rm invoked through ${cmd} cannot be verified; call rm directly with explicit paths`
    }
    if ((SHELLS.has(cmd) || INTERPRETERS.has(cmd)) && args.some(mentionsRm)) {
      return `rm inside ${cmd} cannot be verified; call rm directly with explicit paths`
    }
    if (STDIN_SHELLS.has(cmd) && (!args.length || args.some((a) => a.text === "-s"))) {
      return `${cmd} reading commands from stdin cannot be verified`
    }
    if (cmd === "eval" && args.some((a) => a.expands)) return "eval of an expanded string cannot be verified"
    if (STDIN_SHELLS.has(cmd)) {
      const k = args.findIndex((a) => /^-[A-Za-z]*c$/.test(a.text))
      if (k >= 0 && args[k + 1]?.expands) return `${cmd} -c with an expanded string cannot be verified`
    }
  }
  if (!rms.length) return undefined
  if (sawCd) return "rm cannot be combined with cd/pushd in one command; run rm from the opencode directory with relative or absolute paths"
  if (sawMaker) return "rm cannot be combined with ln/mv/cp/tar/unzip/git checkout etc. in one command (they can create symlinks the check cannot see)"
  for (const args of rms) {
    let opts = true
    let any = false
    for (let j = 0; j < args.length; j++) {
      const a = args[j]
      if (/^\d*(>>?|<)(&\d+)?$/.test(a.text)) { j++; continue }
      if (/^(\d*>>?|&>|<)/.test(a.text) || /^\d*>&\d+$/.test(a.text)) continue
      if (opts && a.text === "--") { opts = false; continue }
      if (opts && a.text.startsWith("-") && a.text.length > 1) continue
      any = true
      const err = checkTarget(a, wd, root)
      if (err) return err
    }
    if (!any) return "rm with no explicit target"
  }
  return undefined
}

const plugin = async ({ directory }: { directory: string }) => ({
  "tool.execute.before": async (input: any, output: any) => {
    if (input.tool !== "bash") return
    const command = output.args?.command
    if (typeof command !== "string") return
    const workdir = output.args?.workdir
    const err = checkCommand(command, directory, typeof workdir === "string" ? workdir : undefined)
    if (err) throw new Error(`RM GUARD: blocked. ${err}. rm may only delete files inside ${directory} (never .git or the directory itself).`)
  },
})

export default plugin
