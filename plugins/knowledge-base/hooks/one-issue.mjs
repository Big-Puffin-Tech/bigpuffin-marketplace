// Keeps the assistant, under each of its names, to one issue in each reply. Runs as a
// Stop hook, with the hook's input on stdin as Claude Code gives it. For that agent, it counts the sentences
// ending in a question mark in the reply's own prose: outside fenced code, block quotes and table rows, so a quoted
// reply, a drafted message or a table of records is not counted. More than one, with `stop_hook_active` false, sends
// the reply back once to be rewritten with the first question only. A second try stands, and every other session's
// reply goes ahead. The reply is `last_assistant_message`, or the last agent turn of `transcript_path` on a Claude
// Code that gives none.
//
// In a session whose tool list holds the desktop app's next-step box, wrap_up, a turn that drew a question card with the
// connector's show_card, kind question, and carried out no wrap_up call is sent back once too, to ask the card's question
// in the box, as the records skill's "Asking the person" says.
//
// So is a turn that showed a card the person acts on, whose tool's result asked for the next-step box with one button,
// Done, and carried out no wrap_up call, as the records skill's "After a card the person acts on" says. A wrap_up whose
// only button is Done, after such a card, is the turn's one question, so the reply's own prose may ask none.
import { readFileSync, realpathSync } from "node:fs";
import { argv, stdin, stdout } from "node:process";
import { fileURLToPath } from "node:url";
import { AGENTS } from "./agent-tools.mjs";
import { readSession } from "./session-copy.mjs";

/** The agents the hook keeps to one issue: the assistant's names, as agent-tools.mjs holds them. */
export const KEPT = Object.keys(AGENTS);

export const REASON = "Your reply asks more than one question. Ask the first one only, and stop.";

export const WRAP_UP = "mcp__ccd_turn__wrap_up";
export const CARD_REASON = `You showed a question card with show_card, and asked nothing in the next-step box. Ask the card's question word for word with ${WRAP_UP}, and stop.`;

export const DONE_REASON = "End the turn with the next-step box and a Done button, as the card's tool says.";
export const DONE_QUESTION_REASON = "The next-step box's Done button is this turn's one question. Ask nothing else in the reply, and stop.";

/** The session's lines, each parsed, with the lines that are not JSON left out. */
export function lines(text) {
  return String(text ?? "").split("\n").filter(Boolean).flatMap(l => { try { return [JSON.parse(l)]; } catch { return []; } });
}

/** Whether a line is a message the person wrote, rather than a tool result, a compaction summary or a note from Claude Code. */
function personWrote(line) {
  if (line?.type !== "user" || line.isMeta || line.isSidechain || line.isCompactSummary) return false;
  const content = line.message?.content;
  if (typeof content === "string") return true;
  return Array.isArray(content) && content.some(b => b?.type === "text") && !content.some(b => b?.type === "tool_result");
}

/** The ids of the calls in the turn, since the person's last message, whose name and input pass the test, and that were
 * carried out: each has its result, and it is no refusal. A result test, given, must pass on the result's text too. */
function carriedOut(parsed, test, resultTest = () => true) {
  const turn = parsed.slice(parsed.findLastIndex(personWrote) + 1).filter(l => !l.isSidechain);
  const blocks = role => turn.filter(l => l.type === role).flatMap(l => Array.isArray(l.message?.content) ? l.message.content : []);
  const ids = blocks("assistant").filter(b => b?.type === "tool_use" && test(String(b.name ?? ""), b.input ?? {})).map(b => b.id);
  return blocks("user").filter(b => b?.type === "tool_result" && ids.includes(b.tool_use_id) && !b.is_error && resultTest(resultText(b)))
    .map(b => b.tool_use_id);
}

/** A tool result's text. */
function resultText(block) {
  const c = block?.content;
  return typeof c === "string" ? c : Array.isArray(c) ? c.map(x => (x?.type === "text" ? x.text : "")).join("\n") : "";
}

/** Whether a tool's result asked for the next-step box with Done, as a card the person acts on asks. */
const asksDone = text => text.includes("one button, Done");

/** Whether a wrap_up call's input holds one button alone, Done. */
const doneOnly = input => Array.isArray(input?.actions) && input.actions.length === 1 && !input.actions[0]?.action
  && String(input.actions[0]?.label ?? "").trim() === "Done";

/** Whether the turn showed a card the person acts on, on any connector: a tool whose result asked for the Done box. */
function waitingCard(parsed) {
  return carriedOut(parsed, name => /^mcp__.+__show_[a-z_]+$/.test(name), asksDone).length > 0;
}

/** Whether the turn showed a card the person acts on and carried out no wrap_up call whose one button is Done, in a
 * session whose tool list names wrap_up. A box with no button, or another, leaves the person nothing to press. */
export function doneUnasked(text) {
  if (!String(text ?? "").includes(`"name":"${WRAP_UP}"`)) return false;
  const parsed = lines(text);
  return waitingCard(parsed) && carriedOut(parsed, (name, input) => name === WRAP_UP && doneOnly(input)).length === 0;
}

/** Whether the turn showed a card the person acts on and ended with the Done box. */
export function doneAsked(text) {
  const parsed = lines(text);
  return waitingCard(parsed) && carriedOut(parsed, (name, input) => name === WRAP_UP && doneOnly(input)).length > 0;
}

/** Whether the turn drew a question card with show_card, on any connector, and carried out no wrap_up call, in a
 * session whose tool list names wrap_up. */
export function cardUnasked(text) {
  if (!String(text ?? "").includes(`"name":"${WRAP_UP}"`)) return false;
  const parsed = lines(text);
  return carriedOut(parsed, (name, input) => /^mcp__.+__show_card$/.test(name) && input.kind === "question").length > 0
    && carriedOut(parsed, name => name === WRAP_UP).length === 0;
}

/** The questions a reply asks in its own prose: each sentence ending in a question mark, outside fenced
 * code, block quotes and table rows. A fence closes only on the marker that opened it. */
export function questions(reply) {
  let fence = null, count = 0;
  for (const line of String(reply ?? "").split("\n")) {
    const opens = line.match(/^\s*(```|~~~)/)?.[1];
    if (fence) { if (opens === fence) fence = null; continue; }
    if (opens) { fence = opens; continue; }
    if (/^\s*(>|\|)/.test(line)) continue;
    count += (line.replace(/`[^`]*`/g, "").match(/\?(?=\s|$|["')\]*_])/g) ?? []).length;
  }
  return count;
}

/** The reply the hook judges: `last_assistant_message`, or the transcript's last agent turn without it. */
export function reply(input) {
  if (typeof input?.last_assistant_message === "string") return input.last_assistant_message;
  if (!input?.transcript_path) return "";
  return readSession(input.transcript_path).turns.filter(turn => turn.who === "Agent").at(-1)?.text ?? "";
}

/** The hook's answer for one input: the block with its reason, or null when the reply goes ahead. */
export function decide(input) {
  if (!KEPT.includes(input?.agent_type) || input?.stop_hook_active) return null;
  const asked = questions(reply(input));
  if (asked > 1) return { decision: "block", reason: REASON };
  let text = "";
  try { text = input?.transcript_path ? readFileSync(input.transcript_path, "utf8") : ""; } catch {}
  if (cardUnasked(text)) return { decision: "block", reason: CARD_REASON };
  if (doneUnasked(text)) return { decision: "block", reason: DONE_REASON };
  if (asked > 0 && doneAsked(text)) return { decision: "block", reason: DONE_QUESTION_REASON };
  return null;
}

const real = file => { try { return realpathSync(file); } catch { return file; } };
// Any failure here lets the reply go ahead: the hook guards the reply's shape, and nothing else.
if (argv[1] && real(fileURLToPath(import.meta.url)) === real(argv[1])) {
  try {
    let text = "";
    for await (const chunk of stdin) text += chunk;
    const block = decide(JSON.parse(text));
    if (block) stdout.write(JSON.stringify(block));
  } catch {}
  process.exit(0);
}
