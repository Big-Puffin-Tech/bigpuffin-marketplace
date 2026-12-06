// Whether the session's folder is a Big Puffin folder. The Dashboard button and Big Puffin's look are drawn only there:
// Big Puffin's plugins are installed at user scope, so their hooks load in every folder on the computer.
//
// A folder is Big Puffin's when all three hold:
//   - its .claude/settings.json names one of Big Puffin's agents, as the knowledge-base plugin's hooks/agent-tools.mjs
//     AGENTS lists them;
//   - its actor file, .okb-actor.json, names a project;
//   - its folder mark, .bigpuffin-folder.json, names that same project.
// The agent's name alone cannot decide it: another product built on OKB uses the same agent names and the same actor
// file. The mark is written by Big Puffin's sign-in and by bigpuffin sync, as the knowledge-base plugin's
// mcp/lib/actor-file.mjs says.
// Each hook reads the files with $.fs.read itself: Claude Code's validator refuses $ passed to a function in another file.
const AGENTS = ['assistant:assistant', 'bigpuffin:database-operator', 'business-analyst:business-analyst']

const PROJECT_REF = /^[a-z0-9]{20}$/

/** The three files of the session's folder, cwd, that decide it. */
export function folderFiles(cwd: string): { settings: string; actor: string; mark: string } {
  const root = cwd.replace(/\/$/, '')

  return { settings: `${root}/.claude/settings.json`, actor: `${root}/.okb-actor.json`, mark: `${root}/.bigpuffin-folder.json` }
}

function parse(text: unknown): Record<string, unknown> | null {
  try {
    const value = JSON.parse(String(text))

    return value && typeof value === 'object' && !Array.isArray(value) ? value : null
  } catch {
    return null
  }
}

/**
 * True when the three files' texts make a Big Puffin folder. A file that is missing (null) or is not JSON gives false.
 */
export function isBigPuffinFolder(settings: unknown, actor: unknown, mark: unknown): boolean {
  if (settings == null || actor == null || mark == null) {
    return false
  }
  const agent = parse(settings)?.agent
  const ref = parse(actor)?.project_ref

  return typeof agent === 'string' && AGENTS.includes(agent.trim())
    && typeof ref === 'string' && PROJECT_REF.test(ref)
    && parse(mark)?.project_ref === ref
}
