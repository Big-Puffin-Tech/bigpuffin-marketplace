// Tells the agent, as UserPromptSubmit's additionalContext, which of the business's systems sent OKB a change alert
// since the agent last fetched from them:
//
//   node "${CLAUDE_PLUGIN_ROOT}/hooks/changes.mjs"
//
// It runs only while the knowledge-base plugin's watch setting is on, in a session opened on an agent folder, as
// session-history.mjs finds one, as the folder's signed-in person. It calls okb_changed_sources once, and waits 1.5
// seconds at most from its start. A call that failed or was late adds nothing, so a turn never waits longer for it.
import { realpathSync } from "node:fs";
import { stdin, stdout } from "node:process";
import { fileURLToPath } from "node:url";
import { watchOn } from "../cli/work.mjs";

/** How long the hook waits for OKB. */
export const LIMIT_MS = 1500;

/** A change's time, as the line gives it: 2026-12-03 14:05 UTC, or the text OKB gave where it isn't a time. */
const when = value => {
  const t = Date.parse(String(value ?? ""));
  return Number.isFinite(t) ? `${new Date(t).toISOString().slice(0, 16).replace("T", " ")} UTC` : String(value ?? "an unknown time");
};

/** A source's name as OKB keeps it: lower-case letters, digits and _, so nothing else reaches the agent's context. */
const SOURCE = /^[a-z][a-z0-9_]{0,62}$/;

/** The line for the changed sources, rows of { source, changed_at }, or null when there are none. */
export function changesLine(rows) {
  const list = (Array.isArray(rows) ? rows : rows?.items ?? []).filter(r => typeof r?.source === "string" && SOURCE.test(r.source));
  if (!list.length) return null;
  const named = list.map(r => `${r.source} (changed ${when(r.changed_at)}, seen ${String(r.changed_at ?? "")})`).join(", ");
  return `Big Puffin: ${list.length === 1 ? "this source has" : "these sources have"} changed since the agent last fetched from ${list.length === 1 ? "it" : "them"}: ${named}. `
    + "For each one, start a background subagent with the haiku model that fetches only what changed since that time, through that source's own connector, and saves it in OKB, as the sources skill's section on changed sources says. "
    + "Once its fetch is saved, call okb_clear_change with the knowledge-base plugin's rpc tool, with p_source set to the source's name and p_seen to its seen time exactly as given here, so a change that came during the fetch stays listed. Don't wait for the fetch before answering the person.";
}

/** The hook's output for the changed sources' rows, or null when there is no line. */
export function output(rows) {
  const line = changesLine(rows);
  return line ? { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: line } } : null;
}

/** ask()'s answer, or null once limitMs has passed or it failed. */
export async function inTime(ask, limitMs = LIMIT_MS) {
  let timer;
  const late = new Promise(done => { timer = setTimeout(() => done(null), limitMs); });
  try { return await Promise.race([Promise.resolve().then(ask).catch(() => null), late]); }
  finally { clearTimeout(timer); }
}

/** The sign-in of the session's agent folder: its actor file's, or the knowledge-base plugin's settings', or null. */
async function signIn(cwd, env) {
  const { sessionFolder } = await import("./session-history.mjs");
  const at = sessionFolder(cwd, env);
  if (!at) return null;
  if (at.connection === "actor") {
    const { readActor } = await import("../mcp/lib/actor-file.mjs");
    const actor = readActor(at.folder);
    return actor?.ok ? { ref: actor.value.project_ref, email: actor.value.auth_email, folder: at.folder } : null;
  }
  const { connection } = await import("./session-upload.mjs");
  const who = connection();
  return who ? { ...who, folder: at.folder } : null;
}

/** OKB's okb_changed_sources as the person, with the knowledge-base plugin's own sign-in. */
async function changedSources(who) {
  const { createTools } = await import("../mcp/lib/tools.mjs");
  return createTools({ ref: who.ref, email: who.email, agentFolder: who.folder, defaultSchema: "okb" }).call("okb_changed_sources", {});
}

/** Runs the hook for one input: the output to print, or null. The limit counts from the start, the sign-in
 * included. call stands in for OKB in the tests: it takes the function's name and gives its answer. */
export async function run(input, { env = process.env, call = null, limitMs = LIMIT_MS } = {}) {
  if (!watchOn(env)) return null;
  const rows = await inTime(async () => {
    if (call) return call("okb_changed_sources", {});
    const who = await signIn(input?.cwd, env);
    return who ? changedSources(who) : null;
  }, limitMs);
  return output(rows);
}

const real = file => { try { return realpathSync(file); } catch { return file; } };
// A failure here adds nothing, and the turn goes on. The exit doesn't wait for a call still open past the limit.
if (process.argv[1] && real(fileURLToPath(import.meta.url)) === real(process.argv[1])) {
  try {
    let text = "";
    for await (const chunk of stdin) text += chunk;
    let input = {};
    try { input = JSON.parse(text); } catch {}
    const out = await run(input);
    if (out) { stdout.write(JSON.stringify(out), () => process.exit(0)); await new Promise(() => {}); }
  } catch {}
  process.exit(0);
}
