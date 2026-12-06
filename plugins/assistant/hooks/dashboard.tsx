import { atom, read, update } from 'claude-code'
import type { Register } from 'claude-code'

import { folderFiles, isBigPuffinFolder } from './folder.ts'
import { MARK_PNG, MARK_SVG } from './icon.ts'
import { makeColors } from './make-colors.js'
import { HELP_TEXT, HOME_TEXT, LOOK } from './look.mjs'

const { theme } = makeColors(LOOK)

// Big Puffin's look and its row above the prompt, drawn only in a Big Puffin folder: Big Puffin's mark, then the
// Dashboard and Help buttons, at the right of the row. Dashboard sends "What is
// outstanding?" as the person, which draws the home card. Help sends "Help" as the person, which draws the help card:
// what the person can do with Big Puffin. While bigpuffin work runs the business's device jobs on this computer, the
// row also says "Helping with N jobs", read every few seconds from the lock file it holds in the folder.
const LOOK_EVERY_MS = 3000
const helping = atom({ plugin: 'assistant', key: 'helpingWith' } as const, 0)

/** The lock file bigpuffin work holds in the session's folder, cwd, as the knowledge-base plugin's cli/work.mjs names it. */
export function workLockPath(cwd: string): string {
  return `${cwd.replace(/\/$/, '')}/.okb-work.json`
}

/** How long a lock may be held before it counts as left by a run that ended: work.mjs's 5 minutes, and 5 more. */
const STALE_MS = 10 * 60 * 1000

/** How many jobs bigpuffin work is helping with, from the lock file's text at time now, or 0 when no run holds it. */
export function helpingWith(text: unknown, now: number): number {
  try {
    const lock = JSON.parse(String(text))
    const jobs = Number(lock?.jobs)
    if (typeof lock?.started !== 'number' || now - lock.started > STALE_MS || !Number.isInteger(jobs) || jobs < 1) {
      return 0
    }

    return jobs
  } catch {
    return 0
  }
}

/** The words beside the Dashboard button. */
export const helpingLine = (n: number): string => `Helping with ${n} ${n === 1 ? 'job' : 'jobs'}`

export const register: Register = on => {
  let shown = false

  on('session.start', async ($, e, next) => {
    // Each file is read on its own, so one that is missing reads as null and the folder is not Big Puffin's.
    const files = folderFiles(e.cwd)
    const readFile = async (path: string) => {
      try {
        return await $.fs.read(path)
      } catch {
        return null
      }
    }
    shown = isBigPuffinFolder(await readFile(files.settings), await readFile(files.actor), await readFile(files.mark))
    if (!shown) {
      return next(e)
    }
    const lock = workLockPath(e.cwd)
    $.clock.every(LOOK_EVERY_MS, async () => {
      let text: unknown = ''
      try {
        text = await $.fs.read(lock)
      } catch {}
      const n = helpingWith(text, await $.clock.now())
      if (n !== (await read($, helping))) {
        await update($, helping, () => n)
      }
    })
    // A host that draws no theme, such as `claude plugin test`, has no $.theme.
    try {
      await $.theme.set({ colors: theme })
    } catch {}

    return next(e)
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    if (!shown || e.props.hasSurvey) {
      return next(e)
    }
    const { Box, Button, Text } = $.ui.resolve(e)
    const jobs = await read($, helping)
    // The terminal draws the mark as a picture two cells wide and one tall; the desktop, editor and phone as a vector.
    const mark =
      e.surface === 'terminal'
        ? $.ui.resolve(e).Image({ key: 'mark', source: { png: MARK_PNG }, columns: 2, rows: 1, alt: ' ' })
        : $.ui.resolve(e).Svg({ source: MARK_SVG, alt: 'Big Puffin', width: 18, height: 18 })

    // The app's own button, as measured in the Claude desktop app: rounded, one line tall, and a label the app makes
    // readable in light and dark. A colour of our own around it left the label unreadable in one mode or the other.
    return (
      <Box flexDirection="row" justifyContent="flex-end" alignItems="center" gap="sm">
        {jobs > 0 ? <Text key="helping" dimColor>{helpingLine(jobs)}</Text> : null}
        {mark}
        <Button key="dashboard" label="Dashboard" onPress={() => void $.prompt.submit({ text: HOME_TEXT, asUser: true })} />
        <Button key="help" label="Help" onPress={() => void $.prompt.submit({ text: HELP_TEXT, asUser: true })} />
      </Box>
    )
  })
}
