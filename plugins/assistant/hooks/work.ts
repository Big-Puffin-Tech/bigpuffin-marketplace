// What bigpuffin work is doing on this computer, read from the lock file it holds in the session's folder, as the
// Dashboard row and the work pane draw it. A hook module cannot import the knowledge-base plugin's cli/work.mjs, so the
// lock file's and the stop file's names are written here too, and kept the same as LOCK_FILE and STOP_FILE there.
import type { BusinessWork, WorkStatus } from '../types'

/** The lock file bigpuffin work holds in the session's folder, cwd, while it runs device jobs. */
export function workLockPath(cwd: string): string {
  return `${cwd.replace(/\/$/, '')}/.okb-work.json`
}

/** The file the work pane's Stop button writes, which bigpuffin work looks for before each job. */
export function workStopPath(cwd: string): string {
  return `${cwd.replace(/\/$/, '')}/.okb-work.stop`
}

/** How long a lock may be held before it counts as left by a run that ended: work.mjs's 5 minutes, and 5 more. */
const STALE_MS = 10 * 60 * 1000

const count = (v: unknown): number => (Number.isInteger(v) && (v as number) > 0 ? (v as number) : 0)
const text = (v: unknown, max: number): string => (typeof v === 'string' ? v.slice(0, max) : '')
const madeOf = (v: unknown): number | null => (Number.isInteger(v) && (v as number) >= 0 ? (v as number) : null)

/** The job bigpuffin work holds, as the pane draws it. It has its kind, its file's path or subject, and the step it is
 * on. It also has the parts made so far, or null, and the seconds it has run. */
export type WorkJob = NonNullable<NonNullable<WorkStatus>['current']>
/** A job bigpuffin work ended: its kind, its name, whether it was done, the parts it made, or null, and its seconds. */
export type WorkEnded = NonNullable<WorkStatus>['recent'][number]

/** What bigpuffin work is doing, from the lock file's text at time now: { jobs, kinds, done, failed, started,
 * startedAt, current, recent }. startedAt is the local time the run wrote, such as 7:35 pm, as a hook knows no time
 * zone. It gives null when no run holds the lock or the run helps with no job. A field missing or of the wrong type
 * reads as empty. */
export function workStatus(text_: unknown, now: number): WorkStatus {
  try {
    const lock = JSON.parse(String(text_))
    const jobs = count(lock?.jobs)
    if (typeof lock?.started !== 'number' || now - lock.started > STALE_MS || jobs < 1) {
      return null
    }
    const kinds: Record<string, number> = {}
    for (const [kind, n] of Object.entries(lock.kinds ?? {})) {
      if (count(n) > 0) {
        kinds[kind] = count(n)
      }
    }
    const c = lock.current
    const current: WorkJob | null =
      c && typeof c === 'object' && typeof c.kind === 'string'
        ? {
            kind: text(c.kind, 40),
            name: text(c.name, 300),
            stage: text(c.stage, 20) || 'start',
            made: madeOf(c.made),
            seconds: typeof c.since === 'number' ? Math.max(0, Math.round((now - c.since) / 1000)) : 0,
          }
        : null
    const recent: WorkEnded[] = (Array.isArray(lock.recent) ? lock.recent : [])
      .filter((r: unknown) => r && typeof r === 'object' && typeof (r as { kind?: unknown }).kind === 'string')
      .slice(0, 6)
      .map((r: Record<string, unknown>) => ({
        kind: text(r.kind, 40),
        name: text(r.name, 300),
        ok: r.ok === true,
        made: madeOf(r.made),
        seconds: count(r.seconds),
      }))

    return {
      jobs,
      kinds,
      done: count(lock.done),
      failed: count(lock.failed),
      started: lock.started,
      startedAt: text(lock.started_at, 20),
      current,
      recent,
    }
  } catch {
    return null
  }
}

const plural = (n: number, one: string, many: string): string => `${n} ${n === 1 ? one : many}`

/** The words on the Dashboard row's work button. */
export const helpingLine = (n: number): string => `Helping with ${plural(n, 'job', 'jobs')}`

/** What each kind of device job does, in the person's words, as the work pane lists them. */
const KIND_LABELS: Record<string, string> = {
  extract: 'Reading files',
  embed: 'Getting files ready for search',
  profile: 'Profiling the copies of your systems',
  match: 'Matching records across your systems',
  drift: "Checking your systems' fields against the data dictionary",
}

/** The work pane's line for a kind of job; a kind it doesn't know is named as OKB names it. */
export const kindLabel = (kind: string): string => KIND_LABELS[kind] ?? `Other jobs (${kind})`

/** A file's path split into its name and the folder it is in, as the pane shows them. */
export function splitPath(path: string): { name: string; folder: string } {
  const at = path.lastIndexOf('/')

  return at < 0 ? { name: path, folder: '' } : { name: path.slice(at + 1), folder: path.slice(0, at) }
}

/** The steps of each kind of job the pane draws, in order: [stage, the step's name]. A kind with none is drawn as busy. */
export const KIND_STEPS: Record<string, [string, string][]> = {
  extract: [
    ['download', 'Download'],
    ['read', 'Read its text'],
    ['save', 'Split into parts'],
  ],
  embed: [
    ['model', 'Load the model'],
    ['vectors', 'Make vectors'],
    ['search', 'Ready for search'],
  ],
}

/** Which of a kind's steps the job is on, from its stage: an index into KIND_STEPS[kind], or -1 for a kind with none.
 * A job that has not said its stage yet is on the first, so the drawing never moves back. */
export function stepIndex(kind: string, stage: string): number {
  const steps = KIND_STEPS[kind]
  if (!steps) {
    return -1
  }
  const at = steps.findIndex(([s]) => s === stage)

  return at < 0 ? 0 : at
}

/** What the job is doing now, in the person's words. */
export function stepLine(job: WorkJob): string {
  const parts = (n: number) => plural(n, 'part', 'parts')
  switch (`${job.kind}:${job.stage}`) {
    case 'extract:download':
      return 'Downloading it from your storage'
    case 'extract:read':
      return 'Reading its text on this computer'
    case 'extract:save':
      return job.made !== null ? `Saving its text as ${parts(job.made)}` : 'Saving its text'
    case 'embed:model':
      return 'Loading the search model'
    case 'embed:vectors':
      return job.made !== null ? `Making vectors: ${parts(job.made)} done` : 'Making vectors'
    default:
      return job.kind === 'embed' ? 'Making vectors' : 'Working on it'
  }
}

/** Seconds as the pane says them: 42 s, 3 min 5 s. */
export function duration(seconds: number): string {
  return seconds < 60 ? `${seconds} s` : `${Math.floor(seconds / 60)} min ${seconds % 60} s`
}

/** Claude Code's record of the plugins installed, from the assistant plugin's own folder, CLAUDE_PLUGIN_ROOT: each
 * plugin's copy is kept under <plugins folder>/cache/, and the record beside the cache. null for a folder not under one. */
export function installedPluginsPath(root: string): string | null {
  const at = root.lastIndexOf('/plugins/cache/')

  return at < 0 ? null : `${root.slice(0, at)}/plugins/installed_plugins.json`
}

type Install = { scope?: unknown; projectPath?: unknown; installPath?: unknown }

/** The bigpuffin command's file in the knowledge-base plugin the record installs for the folder cwd: an install for the
 * folder itself first, then the person's own. null when the record names none. */
export function bigpuffinCli(record: unknown, cwd: string): string | null {
  try {
    const plugins = JSON.parse(String(record))?.plugins ?? {}
    const installs: Install[] = Object.entries(plugins)
      .filter(([name]) => name.startsWith('knowledge-base@'))
      .flatMap(([, list]) => (Array.isArray(list) ? list : []))
    const chosen =
      installs.find(i => i?.scope === 'project' && i?.projectPath === cwd) ?? installs.find(i => i?.scope === 'user') ?? installs[0]

    return typeof chosen?.installPath === 'string' ? `${chosen.installPath}/cli/bigpuffin.mjs` : null
  } catch {
    return null
  }
}

/** One kind of the business's own work as the pane draws it, from okb_work_status: its words, what waits, whether the
 * count stopped at its cap, how many were done in the last hour, and who does it now. */
export type BusinessLine = NonNullable<BusinessWork>['lines'][number]

/** okb_work_status's answer, as bigpuffin prints it, as the pane's lines: each kind that waits or was done in the last
 * hour. null when the answer is not okb_work_status's. */
export function businessWork(stdout: unknown): BusinessLine[] | null {
  try {
    const work = JSON.parse(String(stdout))?.work
    if (!Array.isArray(work)) {
      return null
    }

    return work
      .filter(w => w && typeof w === 'object' && typeof w.kind === 'string')
      .map(w => ({
        kind: text(w.kind, 40),
        label: text(w.label, 60) || text(w.kind, 40),
        unit: text(w.unit, 20),
        waiting: count(w.waiting),
        atLeast: w.at_least === true,
        done: count(w.done_last_hour),
        now: (Array.isArray(w.now) ? w.now : []).filter((d: unknown) => typeof d === 'string').slice(0, 4),
      }))
      .filter(l => l.waiting > 0 || l.done > 0)
  } catch {
    return null
  }
}

/** Who does a kind of work, in the person's words, as okb_work_status names them. */
const DOERS: Record<string, string> = {
  you: 'your computer',
  other: "another person's computer",
  database: "the business's database",
  session: 'a Claude Code session',
}

/** How many of one kind of the business's own work wait, as the pane's row gives it. */
export function businessWaiting(l: BusinessLine): string {
  return `${l.waiting.toLocaleString('en-GB')}${l.atLeast ? '+' : ''}`
}

/** The pane's line under a kind's row: how many were done in the last hour, and who does it. */
export function businessDetail(l: BusinessLine): string {
  const by = l.now.map(d => DOERS[d]).filter(Boolean)
  const unit = l.done === 1 ? l.unit.replace(/s$/, '') : l.unit

  return `${l.done.toLocaleString('en-GB')} ${unit} done in the last hour${by.length ? ` · by ${by.join(' and ')}` : ''}`
}
