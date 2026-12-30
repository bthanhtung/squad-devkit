// Pure helpers of the squad deck: parsing, redaction, formatting. No `$` here,
// so every function is testable on its own.

import type { Kind, Perms, PlanProgress, Run as BaseRun, Verdict } from '../types'

export type { Kind, Perms, PlanProgress, Verdict }
export type Run = BaseRun & { worktree?: string; merged?: boolean; discarded?: boolean }

export const MAX_RUNS = 30
export const TAIL_BYTES = 16384

// --- Cleaning -------------------------------------------------------------

const ANSI_CSI = /\u001b\[[0-?]*[ -/]*[@-~]/g
const ANSI_OSC = /\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)?/g
const CONTROLS = /[\u0000-\u001f\u007f-\u009f​-‏‪-‮⁦-⁩﻿]/g

/** Removes ANSI sequences, control and bidi characters; whitespace runs become one space. */
export function strip(text: string): string {
  return text
    .replace(ANSI_OSC, '')
    .replace(ANSI_CSI, '')
    .replace(/[\t\r\n]+/g, ' ')
    .replace(CONTROLS, '')
}

const REDACTIONS: [RegExp, string][] = [
  [/-----BEGIN [A-Z0-9 ]+-----[\s\S]*?(?:-----END [A-Z0-9 ]+-----|$)/g, '***'],
  [/(authorization\s*[:=]\s*)(?:(?:bearer|basic|token)\s+)?[^\s'"]+/gi, '$1***'],
  [/\b(bearer\s+)[A-Za-z0-9._~+/=-]{6,}/gi, '$1***'],
  [
    /\b((?:[A-Za-z0-9]+[_-])*(?:token|key|secret|password|passwd))(=|:\s)("[^"]*"|'[^']*'|[^\s'"]+)/gi,
    '$1$2***',
  ],
  [/\bgh[pousr]_[A-Za-z0-9]{20,}/g, '***'],
  [/\bgithub_pat_[A-Za-z0-9_]{20,}/g, '***'],
  [/\bsk-[A-Za-z0-9_-]{16,}/g, '***'],
  [/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/g, '***'],
  [/\bxox[bpas]-[A-Za-z0-9-]{10,}/g, '***'],
  [/\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*/g, '***'],
  [/(?<!\d)\d{8,10}:[A-Za-z0-9_-]{30,}/g, '***'],
  [/(\/\/[^\s:@/]+:)[^\s@/]+@/g, '$1***@'],
]

/** Replaces credentials a command or a log line may carry with `***`. */
export function redact(text: string): string {
  let out = text
  for (const [pattern, to] of REDACTIONS) out = out.replace(pattern, to)
  return out
}

/** Redacts first (a PEM block spans lines), then strips and shortens. */
export function clean(text: string, max = 120): string {
  const out = strip(redact(text)).trim()
  return out.length > max ? `${out.slice(0, max - 1)}…` : out
}

// --- Status files ---------------------------------------------------------

function count(value: string | undefined): number | null {
  return value !== undefined && /^\d{1,15}$/.test(value) ? Number(value) : null
}

/** Reads `key=value` lines; a missing or partial file yields what it has. */
export function parseFields(text: string): Record<string, string> {
  const fields: Record<string, string> = {}
  for (const line of text.split('\n')) {
    const at = line.indexOf('=')
    if (at < 1) continue
    const key = line.slice(0, at)
    if (/^[a-z_]{1,40}$/.test(key)) fields[key] = line.slice(at + 1).trim()
  }
  return fields
}

/** One status file as a Run, or null when it names no worker. */
export function parseStatus(text: string, fallbackId = ''): Run | null {
  const f = parseFields(text)
  const id = clean(f.worker || fallbackId, 40)
  if (id === '') return null
  const actual = f.actual_model && f.actual_model !== 'unknown' ? f.actual_model : f.model
  const word = (value: string | undefined, max: number, other = ''): string =>
    value !== undefined && new RegExp(`^[a-z_-]{1,${max}}$`).test(value) ? value : other
  return {
    id,
    manager: clean(f.manager ?? '', 40),
    engine: clean(f.engine ?? '', 20),
    model: clean(actual ?? '', 40),
    role: clean(f.role ?? '', 24),
    state: word(f.state, 20, 'unknown'),
    started: count(f.started) ?? 0,
    finished: count(f.finished),
    verify: word(f.verify, 20),
    verdict: word(f.verdict, 24),
    tokensIn: count(f.tokens_in),
    tokensOut: count(f.tokens_out),
    timeoutSeconds: count(f.timeout_seconds),
    budgetTokens: count(f.budget_tokens),
    plan: (f.plan ?? '').slice(0, 400),
    title: clean(f.title ?? '', 80),
    isScopeViolation: (f.scope_violation ?? '') !== '',
    log: f.log ?? '',
    activity: '',
    worktree: f.worktree ?? '',
    merged: (f.merged ?? '') !== '',
    discarded: (f.discarded ?? '') !== '',
  }
}

/** Runs of this session, the newest per worker id, running first then newest. */
export function pickRuns(runs: Run[], since: number): Run[] {
  const newest = new Map<string, Run>()
  for (const run of runs) {
    if (run.started < since) continue
    const seen = newest.get(run.id)
    if (seen === undefined || run.started >= seen.started) newest.set(run.id, run)
  }
  const rank = (run: Run) => (run.state === 'running' ? 0 : 1)

  return [...newest.values()].sort(
    (a, b) => rank(a) - rank(b) || b.started - a.started || a.id.localeCompare(b.id),
  )
}

/** Actionable latest runs, ordered by urgency and recency. */
export function needsYou(runs: Run[]) {
  const items: { run: Run; kind: 'failed' | 'verify' | 'merge'; reason: string; action: string }[] = []
  for (const run of pickRuns(runs, 0)) {
    if (run.state === 'running') continue
    if (['failed', 'stopped', 'lost', 'timeout', 'error'].includes(run.state)) {
      items.push({ run, kind: 'failed', reason: run.state, action: 'rerun or split' })
    } else if (run.verify === 'fail' || run.verify === 'timeout') {
      items.push({ run, kind: 'verify', reason: `verify ${run.verify}`, action: 'fix or discard' })
    } else if (run.state === 'completed' && !!run.worktree && !run.merged && !run.discarded) {
      items.push({ run, kind: 'merge', reason: 'ready to merge', action: `review diff, then squad-worker --merge ${run.id}` })
    }
  }
  const rank = { failed: 0, verify: 1, merge: 2 }
  return items.sort((a, b) => rank[a.kind] - rank[b.kind] || b.run.started - a.run.started || a.run.id.localeCompare(b.run.id))
}

// --- Activity -------------------------------------------------------------

const KEYS = ['file_path', 'filePath', 'path', 'command', 'pattern', 'url', 'description']

function shortInput(input: unknown): string {
  if (typeof input !== 'object' || input === null) return ''
  const fields = input as Record<string, unknown>
  for (const key of KEYS) {
    const value = fields[key]
    if (typeof value === 'string' && value !== '') {
      return key === 'command' ? clean(value, 60) : clean(value, 80)
    }
  }
  return ''
}

function label(tool: string, input: unknown): string {
  const name = clean(tool, 24)
  const rest = shortInput(input)
  return rest === '' ? name : `${name} ${rest}`
}

function textOf(value: unknown): string {
  return typeof value === 'string' ? clean(value, 100) : ''
}

/** What one JSON line shows, or '' when it shows nothing. */
function fromLine(line: unknown): string {
  if (typeof line !== 'object' || line === null) return ''
  const row = line as Record<string, any>
  // claude stream-json: an assistant message of content blocks.
  const blocks = row.type === 'assistant' ? row.message?.content : undefined
  if (Array.isArray(blocks)) {
    const use = [...blocks].reverse().find(b => b?.type === 'tool_use')
    if (use !== undefined) return label(String(use.name ?? 'tool'), use.input)
    const text = [...blocks].reverse().find(b => b?.type === 'text' && textOf(b.text) !== '')
    return text === undefined ? '' : textOf(text.text)
  }
  // opencode json: a part that is a tool or a text.
  const part = row.part
  if (typeof part === 'object' && part !== null) {
    if (part.type === 'tool') return label(String(part.tool ?? 'tool'), part.state?.input)
    if (part.type === 'text') return textOf(part.text)
  }
  return ''
}

// A line cut by the tail (or too long to parse) still names its tool.
function scrape(line: string): string {
  const tools = [...line.matchAll(/"(?:name|tool)":"([A-Za-z_][A-Za-z0-9_.-]{0,40})"/g)]
  const last = tools.at(-1)
  if (last === undefined) return ''
  const rest = line.slice((last.index ?? 0) + last[0].length)
  const arg = /"(?:file_path|filePath|path|command)":"((?:[^"\\]|\\.){1,200})/.exec(rest)
  return label(last[1] ?? 'tool', arg === null ? undefined : { path: arg[1] })
}

/**
 * The newest activity in the tail of a worker log: the last tool or text of a
 * claude or opencode JSON stream, else the last non-empty line.
 */
export function activity(tail: string): string {
  const lines = tail.split('\n').filter(line => line.trim() !== '')
  let fallback = ''
  for (let i = lines.length - 1; i >= 0 && i >= lines.length - 40; i--) {
    const line = lines[i] ?? ''
    if (line.startsWith('{')) {
      let parsed: unknown
      try {
        parsed = JSON.parse(line)
      } catch {
        // cut at either end: the first line of a tail, or one still being written
        const scraped = scrape(line)
        if (scraped !== '') return scraped
        continue
      }
      const shown = fromLine(parsed)
      if (shown !== '') return shown
    } else if (fallback === '') {
      fallback = clean(line, 100)
    }
  }
  return fallback
}

// --- Formatting -----------------------------------------------------------

function endOf(run: Run, now: number): number {
  return run.state === 'running' ? now : (run.finished ?? now)
}

export function elapsed(run: Run, now: number): string {
  const end = endOf(run, now)
  const seconds = Math.max(0, Math.round(end - run.started))
  if (run.started === 0) return ''
  if (seconds < 60) return `${seconds}s`
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, '0')}s`
  return `${Math.floor(seconds / 3600)}h ${String(Math.floor((seconds % 3600) / 60)).padStart(2, '0')}m`
}

/** A thin bar of `width` cells: `filled` then `empty`; fraction is clamped to [0, 1]. */
export function bar(fraction: number, width: number): { filled: string; empty: string } {
  const cells = Number.isFinite(width) ? Math.max(1, Math.floor(width)) : 1
  const share = Number.isFinite(fraction) ? Math.min(1, Math.max(0, fraction)) : 0
  const full = Math.round(share * cells)

  return { filled: '━'.repeat(full), empty: '─'.repeat(cells - full) }
}

const DEFAULT_LIMIT = 2700 // seconds: the worker default of 45 minutes
const SCOUT_LIMIT = 600 // a scout gets 10 minutes

/** The run's time limit in seconds: its own, else its role's default (old status files). */
export function timeLimit(run: Run): number {
  if (run.timeoutSeconds !== null && run.timeoutSeconds > 0) return run.timeoutSeconds
  return run.role === 'scout' ? SCOUT_LIMIT : DEFAULT_LIMIT
}

/** Time spent over the run's limit, or null when it has not started. Can exceed 1. */
export function timeFraction(run: Run, now: number): number | null {
  if (run.started === 0) return null
  return Math.max(0, endOf(run, now) - run.started) / timeLimit(run)
}

/** A fraction as a whole percent, held to 0..100; a finished run shows 100%. */
export function percent(fraction: number, isFinished = false): string {
  if (isFinished) return '100%'
  const share = Number.isFinite(fraction) ? Math.min(1, Math.max(0, fraction)) : 0

  return `${Math.floor(share * 100)}%`
}

/** Tokens used over the run's budget, or null without a budget. Can exceed 1. */
export function tokenFraction(run: Run): number | null {
  if (run.budgetTokens === null || run.budgetTokens === 0) return null
  return ((run.tokensIn ?? 0) + (run.tokensOut ?? 0)) / run.budgetTokens
}

export function tokens(n: number | null): string {
  if (n === null) return '–'
  if (n < 1000) return String(n)
  if (n < 1e6) return `${(n / 1000).toFixed(n < 1e4 ? 1 : 0).replace(/\.0$/, '')}k`
  return `${(n / 1e6).toFixed(1).replace(/\.0$/, '')}M`
}

export function summary(runs: Run[]) {
  const running = runs.filter(run => run.state === 'running').length
  const done = runs.filter(run => run.state === 'completed').length
  const failed = runs.filter(run => run.state === 'failed' || run.state === 'stopped').length

  return { running, done, failed }
}

export function statusText(runs: Run[], season: boolean | Season = false): string | undefined {
  if (runs.length === 0) return undefined
  const { running, done, failed } = summary(runs)
  const prefix = season === true || season === 'christmas' ? '🎄 ' : season === 'tet' ? '🧧 ' : ''

  return `${prefix}squad ${running}▶ ${done}✓ ${failed}✗`
}

// --- Seasonal theme -------------------------------------------------------

export type Season = 'christmas' | 'tet' | null

/**
 * The season in force: an explicit choice (or SQUAD_THEME) wins; `auto` picks by
 * local date — Dec 1–25 Christmas, Dec 26–31 and January–February Tết, else none.
 */
export function seasonOf(nowMs: number, choice?: string, envTheme?: string): Season {
  const pick = (choice !== undefined && choice !== '' && choice !== 'auto' ? choice : envTheme ?? 'auto')
    .trim()
    .toLowerCase()
  if (pick === 'christmas' || pick === 'xmas' || pick === 'on' || pick === '1') return 'christmas'
  if (pick === 'tet' || pick === 'lunar' || pick === 'newyear' || pick === 'new-year') return 'tet'
  if (pick === 'off' || pick === 'none' || pick === '0') return null
  if (!Number.isFinite(nowMs) || nowMs <= 0) return null
  const date = new Date(nowMs)
  const month = date.getMonth()
  if (month === 11) return date.getDate() <= 25 ? 'christmas' : 'tet'

  return month === 0 || month === 1 ? 'tet' : null
}

/** True while the Christmas season is in force. */
export function isChristmas(nowMs: number, choice?: string, envTheme?: string): boolean {
  return seasonOf(nowMs, choice, envTheme) === 'christmas'
}

const PHI = 0.6180339887498949

/**
 * Build a discrete-particle falling-snow grid with golden-ratio column distribution
 * (no modulo resonance / paired-flake clumping at any terminal width). Each flake owns
 * a vertical column (gentle ±1 sway every 3 rows) and falls straight downward row by row.
 */
export function snowGrid(width: number, height: number, frame: number): string[] {
  const w = Math.max(12, Math.floor(width))
  const h = Math.max(1, Math.floor(height))
  const f = Math.floor(Math.max(0, frame))
  const grid: string[][] = Array.from({ length: h }, () => Array.from({ length: w }, () => ' '))
  const nFlakes = Math.max(12, Math.min(36, Math.round((w * h) / 24)))
  for (let i = 0; i < nFlakes; i++) {
    const speedFrame = i % 2 === 0 ? f : Math.floor(f / 2)
    const phase = (i * 11 + Math.floor((i * i) / 3)) % h
    const row = (speedFrame + phase) % h
    const baseCol = Math.floor((((i + 1) * PHI) % 1) * w)
    const sway = (Math.floor((row + i) / 3) % 3) - 1
    const col = (((baseCol + sway) % w) + w) % w
    const glyph = i % 3 === 0 ? '❄' : i % 5 === 0 ? '✦' : '·'
    // Avoid placing flakes within 2 columns on the same row so snow never looks clumped.
    if (grid[row][col] !== ' ' && glyph !== '❄') continue
    let near = false
    for (let dc = -2; dc <= 2; dc++) {
      if (dc === 0) continue
      const nc = col + dc
      if (nc >= 0 && nc < w && grid[row][nc] !== ' ') {
        near = true
        break
      }
    }
    if (near) continue
    grid[row][col] = glyph
  }

  return grid.map(cells => cells.join(''))
}

/** Single row helper backed by vertical snowGrid. */
export function snowRow(width: number, frame: number, row: number, height = 4): string {
  const rows = snowGrid(width, height, frame)
  const idx = ((Math.floor(row) % rows.length) + rows.length) % rows.length

  return rows[idx]
}

/** Deterministic single-line Christmas sky (vertical snow + smoothly gliding reindeer & Santa). */
export function christmasSky(width: number, frame: number, row = 0, height = 4): { before: string; sleigh: string; after: string } {
  const skyW = Math.max(4, Math.floor(width))
  const f = Math.floor(Math.max(0, frame))
  const sleigh = skyW >= 14 ? '🦌🦌🛷🎅' : '🦌🎅'
  const sleighW = skyW >= 14 ? 8 : 4
  const span = Math.max(0, skyW - sleighW)
  const pos = span > 0 ? span - ((f * 2) % (span + 1)) : 0
  const bg = snowRow(skyW, f, row, height)
  const before = bg.slice(0, pos)
  const after = bg.slice(pos + sleighW, skyW)

  return { before, sleigh, after }
}

/** A wide (2-column) glyph; `tetGrid` reserves the next cell (`''`) so join('') keeps display width == w. */
const isWide = (ch: string) => (ch.codePointAt(0) ?? 0) > 0xffff

/** Substring of `text` covering display columns [from, to); a split wide glyph becomes spaces. */
function sliceCols(text: string, from: number, to: number): string {
  let col = 0
  let out = ''
  for (const ch of text) {
    const width = isWide(ch) ? 2 : 1
    const start = col
    const end = col + width
    col = end
    if (end <= from || start >= to) continue
    out += start >= from && end <= to ? ch : ' '.repeat(Math.min(end, to) - Math.max(start, from))
  }
  if (col < to) out += ' '.repeat(to - Math.max(col, from))

  return out
}

/**
 * Build a discrete-particle Tết grid mirroring snowGrid: falling blossoms/stars with
 * golden-ratio columns, ±1 sway and ±2 spacing, plus a firework bursting on row 0 or 1.
 */
export function tetGrid(width: number, height: number, frame: number): string[] {
  const w = Math.max(12, Math.floor(width))
  const h = Math.max(1, Math.floor(height))
  const f = Math.floor(Math.max(0, frame))
  const grid: string[][] = Array.from({ length: h }, () => Array.from({ length: w }, () => ' '))
  const isFree = (row: number, col: number, span: number): boolean => {
    if (col < 0 || col + span > w) return false
    for (let dc = -2; dc <= 2; dc++) {
      if (dc >= 0 && dc < span) continue
      const nc = col + dc
      if (nc >= 0 && nc < w && grid[row][nc] !== ' ') return false
    }

    return true
  }
  const place = (row: number, col: number, glyph: string): void => {
    grid[row][col] = glyph
    if (isWide(glyph)) grid[row][col + 1] = ''
  }
  if (h >= 2) {
    for (let k = 0; k < 3; k++) {
      if ((Math.floor(f / 2) + k) % 3 !== 0) continue
      const col = Math.floor((((k + 7) * PHI) % 1) * w)
      const row = k % 2
      if (!isFree(row, col, 2)) continue
      place(row, col, k % 2 === 0 ? '🎆' : '🎇')
    }
  }
  const nParticles = Math.max(12, Math.min(36, Math.round((w * h) / 24)))
  for (let i = 0; i < nParticles; i++) {
    const speedFrame = i % 2 === 0 ? f : Math.floor(f / 2)
    const phase = (i * 11 + Math.floor((i * i) / 3)) % h
    const row = (speedFrame + phase) % h
    const baseCol = Math.floor((((i + 1) * PHI) % 1) * w)
    const sway = (Math.floor((row + i) / 3) % 3) - 1
    const col = (((baseCol + sway) % w) + w) % w
    const glyph = i % 3 === 0 ? (Math.floor(i / 3) % 2 === 0 ? '🌸' : '🌼') : i % 5 === 0 ? '✦' : '·'
    const span = isWide(glyph) ? 2 : 1
    if (!isFree(row, col, span)) continue
    place(row, col, glyph)
  }

  return grid.map(cells => cells.join(''))
}

/** Deterministic single-line Tết sky (vertical blossoms + gliding lion dance & lucky money). */
export function tetSky(width: number, frame: number, row = 0, height = 4): { before: string; sleigh: string; after: string } {
  const skyW = Math.max(4, Math.floor(width))
  const f = Math.floor(Math.max(0, frame))
  const sleigh = skyW >= 14 ? '🦁🧨🧧💰' : '🧧💰'
  const sleighW = skyW >= 14 ? 8 : 4
  const span = Math.max(0, skyW - sleighW)
  const pos = span > 0 ? span - ((f * 2) % (span + 1)) : 0
  const rows = tetGrid(skyW, height, f)
  const idx = ((Math.floor(row) % rows.length) + rows.length) % rows.length
  const bg = rows[idx]

  return { before: sliceCols(bg, 0, pos), sleigh, after: sliceCols(bg, pos + sleighW, skyW) }
}

// --- Layout ---------------------------------------------------------------

export type Shape = 'wide' | 'compact' | 'mini'

/** The layout the pane draws: the person's choice, else what the room allows. */
export function pickShape(choice: string, columns: number, rows: number, workers: number): Shape {
  if (choice === 'wide' || choice === 'compact' || choice === 'mini') return choice
  if (columns < 36) return 'mini'
  const cardRows = 4 * workers + 4
  if (columns >= 110) return cardRows > rows * 2 ? 'mini' : 'wide'
  return cardRows > rows ? 'mini' : 'compact'
}

// --- Permissions ----------------------------------------------------------

const FILE_TOOLS = new Set(['Read', 'Edit', 'Write', 'MultiEdit', 'NotebookEdit', 'Glob', 'Grep'])
const SHELL_TOOLS = new Set(['Bash', 'BashOutput', 'KillShell', 'PowerShell'])

export function kindOf(tool: string): Kind {
  if (FILE_TOOLS.has(tool)) return 'file'
  return SHELL_TOOLS.has(tool) ? 'shell' : 'other'
}

export function emptyPerms(): Perms {
  const zero = () => ({ allow: 0, ask: 0, deny: 0 })

  return { file: zero(), shell: zero(), other: zero() }
}

export function addVerdict(perms: Perms, tool: string, decision: string): Perms {
  if (decision !== 'allow' && decision !== 'ask' && decision !== 'deny') return perms
  const kind = kindOf(tool)

  return { ...perms, [kind]: { ...perms[kind], [decision]: perms[kind][decision] + 1 } }
}

// --- Plans ----------------------------------------------------------------

const BULLET = /^- ([A-Za-z0-9._-]+)(?: \(|:)/
const HEADING = /^### ([A-Za-z0-9._-]+)(?:\s|:|$)/

/** True when `path` is a file below `<workspace>/.squad/plans/`, with no `..` in it. */
export function isPlanPath(path: string, workspace: string): boolean {
  const root = `${workspace.replace(/\/+$/, '')}/.squad/plans/`

  return path.startsWith(root) && path.length > root.length && !path.split('/').includes('..')
}

/** Task ids of a plan's `## Tasks` section: top-level `- id (`, `- id:` and `### id` lines. */
export function parsePlanTasks(text: string): string[] {
  const ids: string[] = []
  let inTasks = false
  for (const line of text.split('\n')) {
    if (line.startsWith('## ')) {
      inTasks = /^##\s+Tasks\s*$/i.test(line)
      continue
    }
    if (!inTasks) continue
    const id = (BULLET.exec(line) ?? HEADING.exec(line))?.[1]
    if (id !== undefined && id.toLowerCase() !== 'none' && !ids.includes(id)) ids.push(id)
  }

  return ids
}

/**
 * Done out of total for one plan. With task ids: an id is done when this tab has a completed
 * run of that worker whose verify did not fail. Without: the plan's own runs.
 */
export function planCounts(ids: string[], runs: Run[], planRuns: Run[]): { done: number; total: number } {
  if (ids.length === 0) {
    return { done: planRuns.filter(run => run.state === 'completed').length, total: planRuns.length }
  }
  const passed = new Set(
    runs.filter(run => run.state === 'completed' && run.verify !== 'fail').map(run => run.id),
  )

  return { done: ids.filter(id => passed.has(id)).length, total: ids.length }
}

/** `3/5 tasks · 60%`; the band passes an empty unit for `3/5 · 60%`. */
export function progressText(done: number, total: number, unit = ' tasks'): string {
  return `${done}/${total}${unit} · ${percent(total === 0 ? 0 : done / total, total > 0 && done >= total)}`
}
