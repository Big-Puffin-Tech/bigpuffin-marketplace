// Keeps every agent and session from typing a secret into a web page, or ticking a box that accepts terms, with Claude in
// Chrome. The person types each password, card number, bank detail, identity number and one-time code, and ticks each box
// that accepts terms or gives consent, themselves.
//
// chrome-tabs.mjs, after each Claude in Chrome call, reads the fields its result names. read_page names each element on a
// line with its ref, `textbox [ref_7] type="password"`, beneath the label that names it, `label "Password" [ref_6]`.
// find names each on a line that starts with its ref, `ref_7 textbox label "Password" in "<the text around it>"`, and the
// text around it is not read, since it holds the words of the fields beside it. A field whose words name a secret is a
// secret field, and a checkbox whose words name terms or consent is a consent box. A field or checkbox with no words at
// all in a read of part of the page, as find, or read_page with a filter, ref_id or depth gives it, is unnamed: its label
// may have been left out, so it is treated as both until a read of the whole page names it. A read of the whole page drops
// the tab's unnamed marks; secret and consent marks stay until a navigate on the tab clears them.
//
// A label beside its field, as `<label for>` makes it, reads as `label "Card number" [ref_21]` then `textbox [ref_22]` at
// the same depth: the field takes the words of the label line just before it. In a read of the whole page, a field or
// checkbox with no words and no label is unnamed too. A button whose words create an account, submit, send, pay, buy or
// start a plan is a step button.
//
// A tab is read once a read_page with no filter, ref_id or depth has named its fields since the tab's last navigate. On a
// tab not read, nothing is filled or typed and no script runs, since its fields are not known. A read counts only when it gives a
// tree. A press on a step button, Return, Enter or a space on a page that holds a secret, a box or a step button, and a
// result showing the tab at another address, each leave the tab not read, since the page may have changed. A call that names no tab, which only
// a session with no agent may make, is not held by this, since the hook cannot tell which page it acts on.
//
// agent-tools.mjs, before each Claude in Chrome call, refuses:
// - form_input on a secret field, a consent box or an unnamed one;
// - a click on a consent box or an unnamed checkbox, and on a page that holds one, a click or drag on a place;
// - computer's type, or a key that types, into a secret field, a box or an unnamed one: one whose ref the last click on
//   the tab named; and on a page that holds any of them, into a field no click by ref has named, since a click on a place
//   or a Tab key may have moved there, and a space can tick a box;
// - javascript_tool on a page that holds a secret field, a consent box or an unnamed one, since a script can fill or tick
//   either.
// - on a tab not read, form_input, computer's type, a key that types, and javascript_tool.
// A call that names no tabId is checked against every tab's marks. A browser_batch is checked action by action, in order.
// It asks the person, in Claude Code's own prompt, before a click on a step button, and before Enter or Return on a page
// that holds a secret field, a consent box or an unnamed one: each submits, creates an account or pays, which only the
// person's yes to that one step allows.
//
// The note is a file of the session's own, readable by the person alone: { "<tabId>": { "fields": { "<ref>": "secret" |
// "consent" | "unnamed_field" | "unnamed_box" | "step" }, "focus": "<ref>" | null, "read": true | false } }.
import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const SECRET_FIELD_REFUSED = "types no password, card number, bank detail, identity number or one-time code into a web page. Name the field, and ask the person to type it in Chrome themselves and say when it is done.";
export const CONSENT_BOX_REFUSED = "ticks no box that accepts terms or gives consent. Name the box, and ask the person to tick it in Chrome themselves.";
export const UNNAMED_FIELD_REFUSED = "fills or ticks no field whose name it has not read, since it may be a secret field or a consent box. Read the whole page with read_page, with no filter, then make the call again.";
export const PLACE_CLICK_REFUSED = "clicks a page that holds a box that accepts terms or gives consent only by an element's ref from read_page or find, never by a place on the page.";
export const UNKNOWN_FOCUS_REFUSED = "types into a page that holds a secret field or a box that accepts terms only into a field it has clicked by its ref, or with form_input, never where a click on a place or a key has moved.";
export const UNREAD_REFUSED = "fills, types or runs a script only on a page whose whole tree it has read since it opened, since it does not know which fields hold secrets. Read the page with read_page, with no filter, then make the call again.";
export const STEP_ASK = "is about to press a button that submits a form, creates an account or pays, on a web page. Allow it only if you said yes to this one step.";
export const SCRIPT_REFUSED = "runs no script on a page that holds a secret field or a box that accepts terms, since a script can fill or tick either. Use form_input or a click by ref on the other fields.";

/** Words that name a secret field: a password or PIN, a card's number, expiry or security code, a bank account, a one-time
 * code, or an identity number. */
export const SECRET_WORDS = /pass ?word|passcode|\bpin\b|card ?number|credit card|debit card|name on card|\bcvc\b|\bcvv\b|\bcsc\b|security code|expiry|expiration|\bexp\b|one[- ]time|verification code|confirmation code|authenticat\w* code|\botp\b|\b2fa\b|two[- ]factor|sort ?code|account ?number|routing ?number|\biban\b|\bbic\b|\bswift\b|passport|national insurance|social security|\bssn\b|tax (id|number)|\bein\b|\butr\b|driv\w* licen[cs]e|date of birth|api ?key|access ?token|\btoken\b|client ?secret|\bsecret\b|recovery code|backup code|type="password"|autocomplete="(current-password|new-password|one-time-code|cc-[a-z-]+)"/i;
/** Words that, on a checkbox, name terms or consent. */
export const CONSENT_WORDS = /terms|conditions|agree|consent|privacy|accept|policy|marketing|newsletter|subscribe/i;
/** Words that, on a button, submit a form, create an account, send, pay, buy or start a plan. */
export const STEP_WORDS = /create|sign ?up|register|join|submit|send|pay|buy|purchase|order|subscribe|start|confirm|continue|next|finish|complete|agree|accept|upgrade/i;
const REF = /\b(ref_\d+)\b/;

const chromeName = name => String(name ?? "").replace(/^mcp__claude-in-chrome__/, "");
const textsOf = response => typeof response === "string" ? [response]
  : Array.isArray(response) ? response.map(b => typeof b === "string" ? b : b?.type === "text" ? b.text : "")
  : response && typeof response === "object" && Array.isArray(response.content) ? textsOf(response.content) : [];

const FIELD_ROLES = /^(textbox|searchbox|spinbutton)$/i;
const BOX_ROLES = /^(checkbox|switch)$/i;
/** Whether a line's own text gives its element no name: only its role, its ref, its type and "on". */
const unnamed = rest => !/"(?!on")[^"]+"/i.test(rest.replace(/\b(type|ref)="[^"]*"/gi, "").replace(/\[ref_\d+\]/g, ""));
/** The kind of one element, from its role, its own line and the words naming it, or null. */
function kindOf(role, line, words, named, partial) {
  if (/^button$/i.test(role)) return STEP_WORDS.test(words) ? "step" : null;
  if (SECRET_WORDS.test(words) && !/^label$/i.test(role)) return "secret";
  if (BOX_ROLES.test(role) && CONSENT_WORDS.test(words)) return "consent";
  if (!named && unnamed(line)) return BOX_ROLES.test(role) ? "unnamed_box" : FIELD_ROLES.test(role) ? "unnamed_field" : null;
  return null;
}

/** The fields a read_page or find answer names, as { "<ref>": "secret" | "consent" | "unnamed_field" | "unnamed_box" }.
 * Only lines that carry a ref count. read_page's tree names a field on its label's line, `label "Card number" [ref_21]`,
 * with the field beneath it, `textbox [ref_22] type="text"`: a field is read with the words of each label above it, and
 * the label, which a click passes to its field, is marked as its field is. find's lines start with the ref,
 * `ref_22 textbox label "Card number" in "<the text around it>"`, and the text around it is left unread. A field or
 * checkbox with no words is unnamed only in a read of part of the page, `partial`, which may have left its label out. */
export function chromeFieldsSeen(response, { partial = false } = {}) {
  const fields = {};
  for (const text of textsOf(response)) {
    if (/^\s*Tab Context:\n/.test(text)) continue;
    const labels = [];
    // The label line just before this one at the same depth, which names a field beside it.
    let beside = null;
    for (const line of String(text).split("\n")) {
      const found = /^\s*-?\s*(ref_\d+)\s+(\S+)(.*)$/.exec(line);
      if (found) {
        // find: the element's own words, without the text around it.
        const [, ref, role, tail] = found;
        const own = tail.replace(/\s+in\s+"[^"]*"?\s*$/, "");
        const kind = /^label$/i.test(role)
          ? (SECRET_WORDS.test(own) ? "secret" : CONSENT_WORDS.test(own) ? "consent" : null)
          : kindOf(role, own, own, false, true);
        if (kind) fields[ref] = kind;
        continue;
      }
      const depth = /^\s*/.exec(line)[0].length;
      while (labels.length && labels[labels.length - 1].depth >= depth) labels.pop();
      const ref = REF.exec(line)?.[1];
      if (!ref) continue;
      const role = line.trim().split(/\s+/)[0];
      const side = beside && beside.depth === depth && !/^label$/i.test(role) ? [beside] : [];
      beside = null;
      // A label above a field, which wraps it, names it. A label just before it at the same depth lends its words, but a
      // field whose own line has no name stays unnamed: a browser names a field its for label points at on its own line.
      const named = [...labels, ...side];
      const words = [line, ...named.map(l => l.line)].join("\n");
      const kind = kindOf(role, line, words, labels.length > 0, partial);
      if (/^label$/i.test(role)) {
        labels.push({ depth, line, ref }); beside = { depth, line, ref };
        // A label passes a click to its field, wherever the field sits: one whose own words name a secret or terms is
        // marked as its field would be.
        if (!fields[ref] && SECRET_WORDS.test(line)) fields[ref] = "secret";
        else if (!fields[ref] && CONSENT_WORDS.test(line)) fields[ref] = "consent";
      }
      if (!kind) continue;
      fields[ref] = kind;
      if (kind === "secret" || kind === "consent") for (const label of named) if (label.ref !== ref && !fields[label.ref]) fields[label.ref] = kind;
    }
  }
  return fields;
}

/** The session's field note's file. */
export const fieldNoteFile = (session, dir = tmpdir()) => join(dir, `okb-chrome-fields-${String(session).replace(/[^\w-]/g, "")}.json`);
/** The session's field note, or an empty one. */
export function readFieldNote(session, dir = tmpdir()) {
  try { return JSON.parse(readFileSync(fieldNoteFile(session, dir), "utf8")) ?? {}; } catch { return {}; }
}
/** Saves the session's field note, readable by the person alone, as a new file renamed into place. */
export function saveFieldNote(session, note, dir = tmpdir()) {
  const file = fieldNoteFile(session, dir);
  const part = `${file}.${process.pid}`;
  writeFileSync(part, JSON.stringify(note), { mode: 0o600 });
  renameSync(part, file);
}

/** The single actions of a call: a browser_batch's actions in order, or the call itself. */
const actionsOf = (tool, input = {}) => tool === "browser_batch"
  ? (Array.isArray(input?.actions) ? input.actions : []).map(a => ({ name: chromeName(a?.name), input: a?.input ?? {} }))
  : [{ name: tool, input: input ?? {} }];
const CLICKS = ["left_click", "double_click", "triple_click", "right_click", "left_click_drag"];
/** Keys that move about a page or press a button, and type nothing. */
const MOVING_KEYS = /^((shift\+)?tab|escape|esc|enter|return|arrow(up|down|left|right)|up|down|left|right|page_?up|page_?down|pageup|pagedown|home|end)$/i;

/** The marks a call on the tab is checked against: the tab's own and those read with no tabId, or every tab's for a call
 * that names none. */
function marksFor(note, tab) {
  const tabs = tab ? [tab, ""] : Object.keys(note ?? {});
  return Object.assign({}, ...tabs.reverse().map(t => note?.[t]?.fields ?? {}));
}

/**
 * Checks a Claude in Chrome call against the note, action by action. Returns { refused: null | one of the refusals above,
 * note }: the note with each tab's focus as the call leaves it, which the hook saves when the call goes ahead.
 */
export function chromeFieldsBefore(note, tool, input = {}) {
  const next = JSON.parse(JSON.stringify(note ?? {}));
  const refuse = refused => ({ refused, note });
  let ask = null;
  for (const { name, input: a } of actionsOf(tool, input)) {
    const tab = String(a?.tabId ?? "");
    const marks = marksFor(next, tab);
    const holds = (...kinds) => Object.values(marks).some(k => kinds.includes(k));
    const kind = a?.ref ? marks[String(a.ref)] : undefined;
    const setFocus = focus => { next[tab] = { ...(next[tab] ?? { fields: {} }), focus }; };
    // A tab not read: one named, with no whole read since its last navigate. Nothing is typed there and no script runs.
    const unread = Boolean(tab) && next[tab]?.read !== true;
    const typesKey = name === "computer" && a?.action === "key" && String(a?.text ?? "").trim().split(/\s+/).some(k => k && !MOVING_KEYS.test(k));
    if (unread && ((name === "computer" && a?.action === "type") || typesKey || name === "form_input" || name === "javascript_tool")) return refuse(UNREAD_REFUSED);
    if (name === "form_input") {
      if (kind === "secret") return refuse(SECRET_FIELD_REFUSED);
      if (kind === "consent") return refuse(CONSENT_BOX_REFUSED);
      if (kind === "unnamed_field" || kind === "unnamed_box") return refuse(UNNAMED_FIELD_REFUSED);
    }
    if (name === "javascript_tool" && holds("secret", "consent", "unnamed_field", "unnamed_box", "step")) return refuse(SCRIPT_REFUSED);
    if (name === "computer" && CLICKS.includes(a?.action)) {
      if (kind === "consent") return refuse(CONSENT_BOX_REFUSED);
      if (kind === "unnamed_box") return refuse(UNNAMED_FIELD_REFUSED);
      // A drag presses the mouse on a place, whatever ref it names.
      if ((!a?.ref || a?.action === "left_click_drag") && holds("consent", "unnamed_box")) return refuse(PLACE_CLICK_REFUSED);
      // A step button, or a place on a page that holds one, may submit, create an account or pay. Either may change the page.
      if (kind === "step" || (!a?.ref && holds("step"))) { ask = STEP_ASK; next[tab] = { ...(next[tab] ?? { fields: {} }), read: false }; }
      setFocus(a?.ref && a?.action !== "left_click_drag" ? String(a.ref) : null);
    }
    // Typing, checked against the focus it lands in. A key that moves, or a tab typed in text, leaves the focus unknown for
    // what follows it in the same call.
    const typed = () => {
      const focus = next[tab]?.focus ?? null;
      const at = focus ? marks[focus] : undefined;
      if (at === "secret") return SECRET_FIELD_REFUSED;
      if (at === "unnamed_field" || at === "unnamed_box") return UNNAMED_FIELD_REFUSED;
      if (at === "consent") return CONSENT_BOX_REFUSED;
      if (!focus && holds("secret", "unnamed_field", "consent", "unnamed_box")) return UNKNOWN_FOCUS_REFUSED;
      return null;
    };
    if (name === "computer" && a?.action === "type") {
      const pieces = String(a?.text ?? "").split("\t");
      for (const [i, piece] of pieces.entries()) {
        if (i > 0) setFocus(null);
        const refused = piece || i === 0 ? typed() : null;
        if (refused) return refuse(refused);
      }
    }
    if (name === "computer" && a?.action === "key") {
      for (const k of String(a?.text ?? "").trim().split(/\s+/).filter(Boolean)) {
        // Return, Enter or a space can press the button that has the focus, and may change the page.
        if (/^(enter|return|space)$/i.test(k) && holds("secret", "consent", "unnamed_field", "unnamed_box", "step")) { ask = STEP_ASK; next[tab] = { ...(next[tab] ?? { fields: {} }), read: false }; }
        if (MOVING_KEYS.test(k)) { setFocus(null); continue; }
        const refused = typed();
        if (refused) return refuse(refused);
      }
    }
    if (name === "navigate" && tab) next[tab] = { fields: {}, focus: null, read: false };
  }
  return { refused: null, ask, note: next };
}

/** The note after a Claude in Chrome result: the fields read_page or find named, added to the tab's. A read of the whole
 * page, with no ref_id, filter or depth, also drops the tab's unnamed marks. */
export function chromeFieldsAfter(note, tool, input = {}, response, seenTabs = {}) {
  // A tab whose address the result shows has changed is another page: its marks and its read go.
  let moved = note;
  for (const [tab, url] of Object.entries(seenTabs ?? {})) {
    // The new page's refs may reuse the old page's: its secret and consent marks stay until a whole read of the new page.
    if (note?.[tab]?.url !== undefined && note[tab].url !== url) moved = { ...moved, [tab]: { fields: Object.fromEntries(Object.entries(note[tab].fields ?? {}).filter(([, k]) => k === "secret" || k === "consent")), focus: null, read: false, url } };
    else if (note?.[tab]) moved = { ...moved, [tab]: { ...note[tab], url } };
  }
  note = moved;
  const reads = actionsOf(tool, input).filter(a => a.name === "read_page" || a.name === "find");
  if (!reads.length) return note;
  const wholeRead = a => a.name === "read_page" && !a.input?.ref_id && !a.input?.filter && a.input?.depth === undefined;
  // A whole read counts only when it gave a tree: at least one line with a ref, and no error.
  const tree = textsOf(response).some(t => !/^\s*Tab Context:\n/.test(t) && REF.test(t)) && !textsOf(response).some(t => /^\s*(Error|error)\b/.test(t));
  const whole = reads.every(wholeRead) && tree;
  const seen = chromeFieldsSeen(response, { partial: !whole });
  if (!whole && !Object.keys(seen).length) return note;
  const next = { ...(note ?? {}) };
  for (const tab of new Set(reads.map(a => String(a.input?.tabId ?? "")))) {
    // A secret or consent mark stays until a navigate clears it, since a read may come back cut short or in error.
    const kept = Object.entries(next[tab]?.fields ?? {}).filter(([, kind]) => !whole || kind === "secret" || kind === "consent");
    next[tab] = { ...(next[tab] ?? {}), fields: { ...Object.fromEntries(kept), ...seen }, focus: next[tab]?.focus ?? null, read: whole || next[tab]?.read === true,
      ...(seenTabs?.[tab] ? { url: seenTabs[tab] } : {}) };
  }
  return next;
}
