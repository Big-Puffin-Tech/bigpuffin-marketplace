import { atom, read, update } from 'claude-code'
import type { Register } from 'claude-code'

import type { BusinessWork, WorkStatus } from '../types'
import { folderFiles, isBigPuffinFolder } from './folder.ts'
import { MARK_PNG, MARK_SVG } from './icon.ts'
import { makeColors } from './make-colors.js'
import { HELP_TEXT, HOME_TEXT, LOOK } from './look.mjs'
import {
  bigpuffinCli,
  businessDetail,
  businessWaiting,
  businessWork,
  duration,
  helpingLine,
  installedPluginsPath,
  KIND_STEPS,
  kindLabel,
  splitPath,
  stepIndex,
  stepLine,
  workLockPath,
  workStatus,
  workStopPath,
} from './work.ts'
import { busySvg, restSvg, stepsSvg } from './work-art.ts'

const { theme } = makeColors(LOOK)

// Big Puffin's look and its row above the prompt, drawn only in a Big Puffin folder: Big Puffin's mark, then the
// Dashboard and Help buttons, at the right of the row. Dashboard sends "What is
// outstanding?" as the person, which draws the home card. Help sends "Help" as the person, which draws the help card:
// what the person can do with Big Puffin. While bigpuffin work runs the business's device jobs on this computer, the
// row also has a "Helping with N jobs" button, read every second from the lock file it holds in the folder. A press on
// it opens the work pane. It shows the file Big Puffin is working on and the step it is on, drawn moving on the desktop
// app. It shows how far the run has gone, what waits of each kind and the files it finished last. Its Stop button asks
// the run to hand its job back and end. Under this computer's jobs it shows "On the business's database": each kind of
// the business's own work still waiting in the scopes the person reads, as okb_work_status gives it, with how many were
// done in the last hour and who does it. The pane runs the knowledge-base plugin's bigpuffin command in the folder, with
// its saved sign-in, when it opens and once a minute while it is open. A read that fails keeps the last good one and
// says how long ago it was.
const LOOK_EVERY_MS = 1000
const BUSINESS_EVERY_MS = 60_000
const BUSINESS_TIMEOUT_MS = 30_000
const PANE = 'bigpuffin-work'
const PANE_TITLE = 'Big Puffin at work'
const work = atom({ plugin: 'assistant', key: 'work' } as const, null as WorkStatus)
const same = (a: WorkStatus, b: WorkStatus): boolean => JSON.stringify(a) === JSON.stringify(b)
const business = atom({ plugin: 'assistant', key: 'business' } as const, null as BusinessWork)

/** A file's text, or null when it can't be read. */
async function readText($: any, path: string): Promise<string | null> {
  try {
    return await $.fs.read(path)
  } catch {
    return null
  }
}

/** Reads okb_work_status as the folder's person, with the knowledge-base plugin's bigpuffin command, and keeps it. A
 * read that fails keeps the last good lines, marked failed. */
async function readBusiness($: any, cwd: string): Promise<void> {
  let lines: ReturnType<typeof businessWork> = null
  try {
    const env: Record<string, string> = await $.process.hookEnv()
    const record = installedPluginsPath(env.CLAUDE_PLUGIN_ROOT ?? '')
    const cli = record ? bigpuffinCli(await readText($, record), cwd) : null
    if (cli) {
      const ran = await $.process.run(['node', cli, 'okb_work_status'], { cwd, timeoutMs: BUSINESS_TIMEOUT_MS })
      lines = ran.exitCode === 0 ? businessWork(ran.stdout) : null
    }
  } catch {}
  const at = await $.clock.now()
  await update($, business, (old: BusinessWork) => (lines ? { lines, at, failed: false } : { lines: old?.lines ?? [], at: old?.at ?? 0, failed: true }))
}

/** How long ago a time was, in minutes, as the pane says it. */
const ago = (then: number, now: number): string => {
  const minutes = Math.max(0, Math.round((now - then) / 60_000))

  return minutes < 1 ? 'just now' : `${minutes} ${minutes === 1 ? 'minute' : 'minutes'} ago`
}

export const register: Register = on => {
  let shown = false
  let cwd = ''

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
    cwd = e.cwd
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
      const status = workStatus(text, await $.clock.now())
      if (!same(status, await read($, work))) {
        await update($, work, () => status)
      }
    })
    // The business's own work, once a minute while the work pane is open.
    $.clock.every(BUSINESS_EVERY_MS, async () => {
      if ((await $.ui.panes()).some(p => p.id === PANE)) {
        await readBusiness($, cwd)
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
    const { Box, Button } = $.ui.resolve(e)
    const status = await read($, work)
    // The terminal draws the mark as a picture two cells wide and one tall; the desktop, editor and phone as a vector.
    const mark =
      e.surface === 'terminal'
        ? $.ui.resolve(e).Image({ key: 'mark', source: { png: MARK_PNG }, columns: 2, rows: 1, alt: ' ' })
        : $.ui.resolve(e).Svg({ source: MARK_SVG, alt: 'Big Puffin', width: 18, height: 18 })

    // The app's own button, as measured in the Claude desktop app: rounded, one line tall, and a label the app makes
    // readable in light and dark. A colour of our own around it left the label unreadable in one mode or the other.
    return (
      <Box flexDirection="row" justifyContent="flex-end" alignItems="center" gap="sm">
        {status ? (
          <Button key="work" label={helpingLine(status.jobs)} onPress={() => {
            void readBusiness($, cwd)
            void $.ui.open({ id: PANE, title: PANE_TITLE })
          }} />
        ) : null}
        {mark}
        <Button key="dashboard" label="Dashboard" onPress={() => void $.prompt.submit({ text: HOME_TEXT, asUser: true })} />
        <Button key="help" label="Help" onPress={() => void $.prompt.submit({ text: HELP_TEXT, asUser: true })} />
      </Box>
    )
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Button, Text, Progress } = $.ui.resolve(e)
    const status = await read($, work)
    const drawn = e.surface !== 'terminal'
    const Svg = drawn ? ($.ui.resolve(e) as { Svg?: typeof Box }).Svg : undefined
    const width = Math.max(30, Math.min(60, e.props.bodyColumns - 2))
    const tick = (ok: boolean) => (ok ? <Text color="success">✓</Text> : <Text color="error">✗</Text>)
    // A row with its label, a dotted leader and its value, as WAITING draws them.
    const leader = (key: string, label: string, value: string) => (
      <Text key={key}>
        {label} <Text dimColor>{'.'.repeat(Math.max(2, width - label.length - value.length - 2))}</Text> {value}
      </Text>
    )
    // The business's own work, under this computer's jobs: each kind a bar, with what was done and who does it under it.
    const owned = await read($, business)
    const now_ = await $.clock.now()
    const onDatabase = owned ? (
      <Box key="business" flexDirection="column" gap="xs" borderStyle="round" borderColor="subtle" paddingX="md" paddingY="sm">
        <Text dimColor size="footnote">
          ON THE BUSINESS'S DATABASE
        </Text>
        {owned.lines.length ? (
          owned.lines.map(l => (
            <Box key={`b-${l.kind}`} flexDirection="column">
              <Progress
                label={l.label}
                value={l.done}
                max={l.done + l.waiting}
                valueText={`${businessWaiting(l)} waiting`}
                color={l.waiting === 0 ? 'success' : 'claude'}
              />
              <Text dimColor size="footnote">
                {businessDetail(l)}
              </Text>
            </Box>
          ))
        ) : owned.failed ? null : (
          <Text>
            <Text color="success">✓</Text> Nothing waits.
          </Text>
        )}
        {owned.failed ? (
          <Text dimColor>
            {owned.at ? `It couldn't be read just now. The last good read was ${ago(owned.at, now_)}.` : "It couldn't be read yet."}
          </Text>
        ) : null}
      </Box>
    ) : null

    // With nothing to do here, the pane keeps the busy pane's shape. A card shows this computer at rest, and the work on
    // the business's database follows it.
    if (!status) {
      return (
        <Box flexDirection="column" gap="sm" paddingY="sm">
          <Text>Big Puffin is keeping your knowledge base up to date.</Text>
          <Box key="rest" flexDirection="column" gap="xs" borderStyle="round" borderColor="success" paddingX="md" paddingY="sm">
            <Text dimColor size="footnote">
              THIS COMPUTER  ·  ALL DONE
            </Text>
            <Text bold>Big Puffin has nothing to do on this computer right now.</Text>
            {Svg ? (
              <Svg source={restSvg()} alt="Up to date" />
            ) : (
              <Text color="success">✓ Up to date</Text>
            )}
            <Text dimColor>It picks up its jobs again after your next message.</Text>
          </Box>
          {onDatabase}
          <Text dimColor>It only works in scopes you can change, and pauses while this computer runs on its battery.</Text>
        </Box>
      )
    }
    const job = status.current
    const steps = job ? (KIND_STEPS[job.kind] ?? []) : []
    const at = job ? stepIndex(job.kind, job.stage) : -1
    const total = status.done + status.failed + status.jobs
    const kinds = Object.entries(status.kinds).sort((a, b) => b[1] - a[1])

    // The job Big Puffin holds: its file and the step it is on. The desktop app draws the steps moving, and the terminal
    // writes them as a line of words. A bar runs while the step has no known end.
    const now = job ? (
      <Box key="now" flexDirection="column" gap="xs" borderStyle="round" borderColor="claude" paddingX="md" paddingY="sm">
        <Text dimColor size="footnote">
          {`${kindLabel(job.kind).toUpperCase()}  ·  ${duration(job.seconds)}`}
        </Text>
        {job.name ? (
          <Box flexDirection="row" gap="xs">
            <Text bold wrap="truncate-middle">
              {splitPath(job.name).name}
            </Text>
            {splitPath(job.name).folder ? (
              <Text dimColor wrap="truncate-start">
                {`in ${splitPath(job.name).folder}`}
              </Text>
            ) : null}
          </Box>
        ) : null}
        {/* With no width given, the drawing takes its own 420 pixels, or the pane's width where the pane is narrower. */}
        {Svg && steps.length ? (
          <Svg source={stepsSvg(steps.map(([, l]) => l), at)} alt={`Step ${at + 1} of ${steps.length}: ${steps[at]?.[1] ?? ''}`} />
        ) : Svg ? (
          <Svg source={busySvg()} alt="Working" width={40} height={16} />
        ) : steps.length ? (
          <Text>
            {steps.map(([, l], i) => (
              <Text key={`s${i}`} color={i < at ? 'success' : i === at ? 'claude' : undefined} dimColor={i > at} bold={i === at}>
                {`${i < at ? '✓' : i === at ? '●' : '○'} ${l}${i < steps.length - 1 ? '  ─  ' : ''}`}
              </Text>
            ))}
          </Text>
        ) : null}
        <Text color="claude">{stepLine(job)}</Text>
        <Progress label="In progress" color="claude" />
      </Box>
    ) : null

    // Each kind of job that waits, and how many.
    const waitRow = ([kind, n]: [string, number]) => leader(`k-${kind}`, kindLabel(kind), String(n))

    // The files the run finished last, newest first.
    const ended = status.recent.map((r, i) => (
      <Box key={`r${i}`} flexDirection="row" gap="sm">
        {tick(r.ok)}
        <Text wrap="truncate-middle">{r.name ? splitPath(r.name).name : kindLabel(r.kind)}</Text>
        <Text dimColor>{[r.made !== null ? `${r.made} ${r.made === 1 ? 'part' : 'parts'}` : '', duration(r.seconds)].filter(Boolean).join(' · ')}</Text>
      </Box>
    ))

    return (
      <Box flexDirection="column" gap="sm" paddingY="sm">
        <Text>Big Puffin is using this computer to keep your knowledge base up to date.</Text>
        {now}
        <Box flexDirection="column" gap="xs">
          <Progress
            label="Jobs in this run"
            value={status.done + status.failed}
            max={total}
            valueText={`${status.done + status.failed} of ${total}`}
            color="success"
          />
          <Text>
            {status.startedAt ? `Done since ${status.startedAt}: ` : 'Done so far: '}
            {status.done}
            {status.failed > 0 ? <Text color="error">{`   Failed: ${status.failed}`}</Text> : null}
            {`   Left: ${status.jobs}`}
          </Text>
        </Box>
        {kinds.length > 0 ? (
          <Box flexDirection="column">
            <Text dimColor size="footnote">
              WAITING
            </Text>
            {kinds.map(waitRow)}
          </Box>
        ) : null}
        {ended.length > 0 ? (
          <Box flexDirection="column">
            <Text dimColor size="footnote">
              FINISHED
            </Text>
            {ended}
          </Box>
        ) : null}
        {onDatabase}
        <Text dimColor>It only works in scopes you can change, and pauses while this computer runs on its battery.</Text>
        <Box flexDirection="row" paddingBottom="sm">
          <Button
            key="stop"
            label="Stop for now"
            onPress={async () => {
              await $.fs.write(workStopPath(cwd), '')
              $.ui.toast('Big Puffin will stop after the step it is on, and start again after your next message.')
            }}
          />
        </Box>
      </Box>
    )
  })
}
