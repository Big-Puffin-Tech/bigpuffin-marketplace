// The values the assistant plugin's hooks module keeps in the session's state: what bigpuffin work is doing on this
// computer, read from its lock file, which the Dashboard row and the work pane draw from, and the business's own work,
// which the work pane reads from okb_work_status.

/** A run of bigpuffin work as its lock file names it: the jobs it is helping with, those waiting of each kind, those
 * done and failed so far, and when it started, in milliseconds since 1970 and as the local time the run wrote, such as
 * 7:35 pm. current is the job it holds, and recent the jobs it ended last, newest first. null while no run holds the
 * lock. */
export type WorkStatus = {
  jobs: number
  kinds: Record<string, number>
  done: number
  failed: number
  started: number
  startedAt: string
  current: { kind: string; name: string; stage: string; made: number | null; seconds: number } | null
  recent: { kind: string; name: string; ok: boolean; made: number | null; seconds: number }[]
} | null

/** The business's own work, from okb_work_status, read once a minute while the work pane is open: each kind that waits
 * or was done in the last hour, when the last good read was, in milliseconds since 1970, and whether the latest read
 * failed. null until the pane's first read. */
export type BusinessWork = {
  lines: { kind: string; label: string; unit: string; waiting: number; atLeast: boolean; done: number; now: string[] }[]
  at: number
  failed: boolean
} | null

declare module 'claude-code' {
  interface PluginState {
    assistant: { work: WorkStatus; business: BusinessWork }
  }
}
