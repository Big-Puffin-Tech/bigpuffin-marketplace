#!/usr/bin/env node
// OKB from a terminal, for a person working without their agent. One command runs any of OKB's
// database functions, and the knowledge-base plugin's file, drawing and printing tools, with the same code the
// plugin's MCP server runs, as the person signed in with sign-in.
//
//   node bigpuffin.mjs setup --folder <folder> --email <email> [--url <project URL> --key <publishable key>] [--agent <plugin>:<agent>] [--new-password]
//   node bigpuffin.mjs setup --owner --folder <folder>
//   node bigpuffin.mjs setup --owner [--folder <folder>] --folder-only
//   node bigpuffin.mjs sign-in [--new-password] [--url <project URL> --key <publishable key>] [--folder <folder> --email <email>]
//   node bigpuffin.mjs sign-in --owner --url <project URL> --key <publishable key> --folder <setup folder>
//   node bigpuffin.mjs sign-in --join --url <project URL> --key <publishable key> [--email <email>] [--folder <folder>]
//   node bigpuffin.mjs sync [--project <ref> --email <email>] [--into <local folder>]
//   node bigpuffin.mjs embed [--project <ref> --email <email>]
//   node bigpuffin.mjs work [--project <ref> --email <email>]
//   node bigpuffin.mjs query <query as JSON, or @file> [--project <ref> --email <email>]
//   node bigpuffin.mjs to-parquet --source <source> --object <object> <file.jsonl> ... [--date <field>] [--key <field>] [--project <ref> --email <email>]
//   node bigpuffin.mjs export [--to <folder>] [--project <ref> --email <email>]
//   node bigpuffin.mjs connector-settings --url <project URL> --slug <slug>
//   node bigpuffin.mjs redeploy <function> [<function> ...] [--folder <folder>]
//   node bigpuffin.mjs uninstall [--yes] [--remove-work]
//   node bigpuffin.mjs [--project <ref> --email <email>] <name> [<argument>=<value> ...]
//
// A folder works in one client's project as one person. sign-in run in a folder with an actor file,
// .okb-actor.json, signs in again as the file's person, with the project's address and key saved at
// the first sign-in. sync installs the newest release of the business's plugins from OKB's Plugins
// scope, as sync.mjs describes. embed makes file search's vectors on this computer, as embed.mjs describes. work runs the
// business's device jobs on this computer, as work.mjs describes; query and to-parquet read and write a source's copies
// with DuckDB, as query.mjs describes; export writes every record the person may read to a folder here as Markdown, as
// lib/export-markdown.mjs describes. uninstall takes Big Puffin's install off the computer and keeps the person's
// folders, as uninstall.mjs describes. connector-settings makes the five settings Big Puffin's connector needs in the
// project, with a Supabase access token typed at its own hidden prompt, as connector-settings.mjs describes. redeploy
// deploys named Big Puffin hosted functions again, from Big Puffin's connector, as an administrator, as redeploy.mjs describes. --folder signs in as --email and writes that folder's actor file, so a session
// opened on it works as that person. The first sign-in asks for the project's address and
// publishable key, unless --url and --key give them.
// SUPABASE_PROJECT_REF and SUPABASE_AUTH_EMAIL, set together, stand in for --project and --email.
// Without --project, a folder holding an actor file works as the file's person.
// A name starting okb_ is an OKB function. An object, a list, a quoted string, true, false and null
// are sent as JSON, and anything else, numbers too, as text; <argument>=@<file> sends the JSON in the
// file, and <argument>.<field>=<value> sets one field of an object. A list of files may be given one
// file at a time. A file argument is a path in the current folder, which is both the folder files are
// read from and the folder results are written to.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { accountEmail, PROJECT_REF } from "../mcp/lib/session.mjs";
import { createTools as databaseTools, TOOLS as DATABASE_TOOLS } from "../mcp/lib/tools.mjs";
import { createTools as pageTools, TOOLS as PAGE_TOOLS } from "../mcp/lib/pages.mjs";
import { readActor } from "../mcp/lib/actor-file.mjs";
import { shellQuote } from "../mcp/lib/shell-quote.mjs";
import { setup, SETUP_USAGE } from "./setup.mjs";
import { runSync, SYNC_USAGE } from "./sync.mjs";
import { uninstall, UNINSTALL_USAGE } from "./uninstall.mjs";
import { connectorSettings, CONNECTOR_SETTINGS_USAGE } from "./connector-settings.mjs";
import { redeploy, REDEPLOY_USAGE } from "./redeploy.mjs";
import { EMBED_USAGE, runEmbed } from "./embed.mjs";
import { driftHandler, embedHandler, extractHandler, matchHandler, profileHandler, runWork, WORK_USAGE } from "./work.mjs";
import { keepCurrent, watchSender } from "./watch.mjs";
import { QUERY_USAGE, runQuery, toParquet, TO_PARQUET_USAGE } from "./query.mjs";
import { EXPORT_USAGE, exportMarkdown } from "./lib/export-markdown.mjs";
import { loadModel } from "../mcp/lib/embedding.mjs";

export const USAGE = `Usage: node bigpuffin.mjs setup [--folder <folder>] --email <email> [--url <project URL> --key <publishable key>] [--agent <plugin>:<agent>] [--new-password | --join]
       node bigpuffin.mjs setup --owner --folder <folder>
       node bigpuffin.mjs setup --owner [--folder <folder>] --folder-only
       node bigpuffin.mjs sign-in [--new-password] [--second-factor] [--business <short name> | --url <project URL> --key <publishable key>] [--folder <folder> --email <email>]
       node bigpuffin.mjs sign-in --owner --url <project URL> --key <publishable key> --folder <setup folder>
       node bigpuffin.mjs sign-in --join --url <project URL> --key <publishable key> [--email <email>] [--folder <folder>]
       node bigpuffin.mjs sync [--project <ref> --email <email>] [--into <local folder>]
       node bigpuffin.mjs embed [--project <ref> --email <email>]
       node bigpuffin.mjs work [--project <ref> --email <email>]
       node bigpuffin.mjs query <query as JSON, or @file> [--project <ref> --email <email>]
       node bigpuffin.mjs to-parquet --source <source> --object <object> <file.jsonl> ... [--date <field>] [--key <field>] [--project <ref> --email <email>]
       node bigpuffin.mjs export [--to <folder>] [--project <ref> --email <email>]
       node bigpuffin.mjs connector-settings --url <project URL> --slug <slug>
       node bigpuffin.mjs redeploy <function> [<function> ...] [--folder <folder>]
       node bigpuffin.mjs uninstall [--yes] [--remove-work]
       node bigpuffin.mjs [--project <ref> --email <email>] <name> [<argument>=<value> ...]

setup sets up a folder for one person in their business's OKB: the folder, ~/bigpuffin unless --folder
names another, where the person puts files for their agent and the agent keeps its work, the agent
the folder works with, its plugin, and the person's sign-in. With --owner, it sets up the owner's folder for the
assistant, and sets Big Puffin up for the business in one run, through Supabase's Management API, with a Supabase
access token typed at a hidden prompt. --folder-only makes the folder alone. node bigpuffin.mjs setup
--help says more.

sign-in signs you in to your business's OKB and asks for your password. In a folder you signed in with
before, it signs you in again as that folder's person. --folder signs you in as --email, and saves the
folder's actor file: a session opened on that folder works as that email. The first sign-in asks for the project's address and publishable key, unless --url
and --key give them, or --business gives your business's short name and the sign-in reads them from Big Puffin's connector. A --folder
not there yet is made, in a folder that is, with the assistant as its agent. --owner is the business's owner's first sign-in, at the end of setup: it asks your name, your
email and the password you choose, and makes your sign-in with the code setup left in the folder, then makes your work
folder, with the assistant, signed in as you. --join is your first
sign-in with the invitation code your administrator gave you: it asks the code and a password you choose. With an
authenticator app on your account, sign-in asks for its six-digit code after your password. --second-factor adds an
authenticator app: it prints the secret and the otpauth:// address to add to the app, and asks for a code from it.

sync installs the newest release of your business's plugins from the Plugins scope of your business's OKB,
signed in as you, and updates each plugin installed from it. node bigpuffin.mjs sync --help says more.

embed makes the vectors file search compares a question with, on this computer, for the parts of your business's files
that wait for one, signed in as you. The first run downloads the gte-small model, once. node bigpuffin.mjs embed --help says more.

work runs your business's device jobs on this computer, one at a time, for up to 5 minutes: the jobs that need no
Claude, such as making file search's vectors and profiling the copies of your systems. The knowledge-base plugin starts
it after each of your turns. node bigpuffin.mjs work --help says more.

query answers a question from a source's copies with DuckDB on this computer, and to-parquet writes JSON-lines files
as Parquet in a source's folder. The first run downloads DuckDB once. node bigpuffin.mjs query --help says more.

export writes every record you may read to a folder on this computer as Markdown, a folder for each scope.
node bigpuffin.mjs export --help says more.

connector-settings makes the five settings Big Puffin's connector needs in your business's Supabase project. It asks
for a Supabase access token at a hidden prompt, and uses it once. node bigpuffin.mjs connector-settings --help says more.

redeploy deploys Big Puffin's hosted functions you name again in your business's Supabase project, from Big Puffin's
connector, as an administrator, as an upgrade asks. node bigpuffin.mjs redeploy --help says more.

uninstall takes Big Puffin's install off this computer, signs you out and keeps your folders. It lists
each item first, and asks you to type yes. node bigpuffin.mjs uninstall --help says more.

<name> is one of OKB's functions, such as okb_show_record or okb_set_state, or one of these tools:
  ${[...DATABASE_TOOLS, ...PAGE_TOOLS].map(t => t.name).filter(n => n !== "read_file").join(", ")}

An object, a list, a quoted string, true, false and null are sent as JSON, and anything else,
numbers too, as text. <argument>=@<file> sends the JSON in the file. <argument>.<field>=<value> sets one field of an object, and a list of files
may be given one file at a time. Files are read from and written to the current folder.
SUPABASE_PROJECT_REF and SUPABASE_AUTH_EMAIL, set together, stand in for --project and --email.
Without --project, a folder holding an actor file works as the person the file names.`;

const HERE = dirname(fileURLToPath(import.meta.url));
const SIGN_IN = resolve(HERE, "../mcp/sign-in.mjs");
// The path is quoted for the person's shell, as the database tools quote their sign-in command.
const quote = shellQuote();
const OKB_SIGN_IN = `node ${quote(resolve(HERE, "bigpuffin.mjs"))} sign-in`;
/** The plugin's id in Claude Code's settings: the knowledge-base plugin from the bigpuffin marketplace. */
export const PLUGIN_ID = "knowledge-base@bigpuffin";
/** Every OKB function is in the okb schema. */
export const SCHEMA = "okb";

/** The email the person gave the knowledge-base plugin's settings at install, from Claude Code's settings, or null. */
export function settingsEmail(home = homedir(), configDir = process.env.CLAUDE_CONFIG_DIR) {
  try {
    const settings = JSON.parse(readFileSync(join(configDir || join(home, ".claude"), "settings.json"), "utf-8"));
    return accountEmail(settings?.pluginConfigs?.[PLUGIN_ID]?.options?.auth_email) || null;
  } catch { return null; }
}

/**
 * The sign-in's arguments. In a folder with an actor file and no other person named, it signs in
 * again as the file's person, in the file's project and folder. Otherwise it signs in as
 * the email given, or the settings' email, with the person's own options.
 */
export function signInArgs(argv, email, cwd = process.cwd()) {
  const named = argv.includes("--email") || argv.includes("--project") || argv.includes("--folder") || argv.includes("--business");
  if (!named) {
    const actor = readActor(cwd);
    if (actor && !actor.ok) throw new Error(actor.problem);
    if (actor) {
      // --url and --key are only for a first sign-in, which this is not.
      const rest = argv.filter((word, i) => !["--url", "--key"].includes(word) && !["--url", "--key"].includes(argv[i - 1]));
      return [SIGN_IN, "--project", actor.value.project_ref, "--email", actor.value.auth_email, "--folder", actor.folder, ...rest];
    }
  }
  email ??= settingsEmail();
  return [SIGN_IN, ...(email && !named ? ["--email", email] : []), ...argv];
}

// A tool's own argument that names a local file: a top-level `file`, or a name ending in _file or _files. An OKB
// function's arguments are the database's, so its only local file is result_file, where the CLI writes the answer.
const isFileArgument = (tool, key) => tool.startsWith("okb_") ? key === "result_file" : key === "file" || /_files?$/.test(key);

/** The command line's options, name and arguments. */
export function parse(argv, cwd = process.cwd()) {
  const out = { project: undefined, email: undefined, name: undefined, args: {} };
  for (let i = 0; i < argv.length; i++) {
    const word = argv[i];
    if (word === "--project" || word === "--email") {
      if (argv[i + 1] === undefined) throw new Error(`${word} needs a value.`);
      out[word.slice(2)] = argv[++i];
    } else if (word === "--help" || word === "-h") {
      out.name = undefined;
      return out;
    } else if (out.name === undefined) {
      out.name = word;
    } else {
      const eq = word.indexOf("=");
      if (eq < 1) throw new Error(`${word} is not <argument>=<value>.`);
      const key = word.slice(0, eq), text = word.slice(eq + 1);
      const dot = key.indexOf(".");
      if (dot > 0) {
        // <argument>.<field>=<value> sets one field of an object argument, with no JSON to type.
        const [name, field] = [key.slice(0, dot), key.slice(dot + 1)];
        const held = out.args[name] ?? {};
        if (held === null || typeof held !== "object" || Array.isArray(held)) throw new Error(`${name} is given as a value and as fields.`);
        if (field in held) throw new Error(`${key} is given twice.`);
        out.args[name] = { ...held, [field]: value(field, text, cwd) };
      } else if (key in out.args) {
        // A file list may be given one file at a time.
        if (!/_files$/.test(key)) throw new Error(`${key} is given twice.`);
        out.args[key] = [].concat(out.args[key], value(key, text, cwd, isFileArgument(out.name, key)));
      } else {
        out.args[key] = value(key, text, cwd, isFileArgument(out.name, key));
      }
    }
  }
  if ((out.project === undefined) !== (out.email === undefined)) throw new Error("--project and --email go together.");
  if (out.project !== undefined && !PROJECT_REF.test(out.project)) throw new Error(`${out.project} is not a project reference.`);
  if (out.email !== undefined && !accountEmail(out.email)) throw new Error(`${out.email} is not an email address.`);
  return out;
}

/** One argument's value: a file's JSON, JSON, or text. A tool's file argument's paths are made full; anything else, such as a field of an object or a bucket path, stays as typed. */
function value(key, text, cwd, localFile = false) {
  let v;
  if (text.startsWith("@")) {
    const file = resolve(cwd, text.slice(1));
    try { v = JSON.parse(readFileSync(file, "utf-8")); }
    catch (err) { throw new Error(`${key}: ${file} is not a JSON file: ${err instanceof Error ? err.message : err}`); }
  } else {
    // Only an object, a list, a quoted string, true, false or null is JSON. A number stays text,
    // so an index such as 1.2 keeps its form; OKB reads text as a number where it takes one.
    const json = /^\s*[[{"]/.test(text) || ["true", "false", "null"].includes(text.trim());
    if (json) { try { v = JSON.parse(text); } catch { v = text; } } else v = text;
  }
  if (localFile) {
    if (typeof v === "string") return resolve(cwd, v);
    if (Array.isArray(v)) return v.map(one => resolve(cwd, String(one)));
    // A single file name for a list, such as progress_files=progress.json.
  }
  return v;
}

/** The saved session to use: the one named, the one the folder's actor file names, or the only one saved on this computer. */
export function account(project, email, home = homedir(), cwd = process.cwd()) {
  const root = join(home, ".config", "supabase-auth");
  if (!project) {
    const actor = readActor(cwd);
    if (actor && !actor.ok) throw new Error(actor.problem);
    if (actor) { project = actor.value.project_ref; email = actor.value.auth_email; }
  }
  if (project) {
    const who = { ref: project, email: accountEmail(email) };
    if (!existsSync(join(root, project, `${who.email}.json`))) throw new Error(`No sign-in is saved on this computer for ${who.email} on project ${project}. Sign in with: ${OKB_SIGN_IN}`);
    return who;
  }
  let saved = [];
  try {
    for (const ref of readdirSync(root)) {
      if (!PROJECT_REF.test(ref)) continue;
      for (const file of readdirSync(join(root, ref))) if (file.endsWith(".json")) saved.push({ ref, email: file.slice(0, -5) });
    }
  } catch { saved = []; }
  if (saved.length === 1) return saved[0];
  if (saved.length === 0) throw new Error(`No sign-in is saved on this computer. Sign in with: ${OKB_SIGN_IN}`);
  throw new Error(`More than one sign-in is saved on this computer. Name one with --project and --email: ${saved.map(s => `--project ${s.ref} --email ${s.email}`).join("; ")}`);
}

/** Runs one name with its arguments. Returns { ok, result } or { ok: false, problem }. */
export async function run({ project, email, name, args }, cwd = process.cwd(), home = homedir()) {
  const pages = pageTools({ agentFolder: cwd });
  const asked = name ?? "";
  // A shared login's password: refused in a Claude Code session, which sets CLAUDECODE, so no agent reads or types one
  // through okb. A person opens a login on the Login card.
  const loginFunction = fn => ["okb_open_login", "okb_save_login"].includes(String(fn ?? "").trim().toLowerCase().replace(/^okb\./, ""));
  if (process.env.CLAUDECODE && (loginFunction(asked) || (asked === "rpc" && loginFunction(args?.function))))
    return { ok: false, problem: "A shared login's password is opened, typed and generated on the Login card alone." };
  let content;
  if (PAGE_TOOLS.some(t => t.name === asked)) {
    if (["draw_board", "draw_graph"].includes(asked)) {
      if (typeof args.progress_files === "string") args = { ...args, progress_files: [args.progress_files] };
    }
    content = await pages.callTool(asked, args);
  } else {
    const databaseTool = DATABASE_TOOLS.some(t => t.name === asked) && asked !== "read_file";
    if (!asked.startsWith("okb_") && !databaseTool) return { ok: false, problem: `${asked} is not an OKB function or a tool. ${USAGE}` };
    const who = account(project, email, home, cwd);
    const database = databaseTools({ ref: who.ref, email: who.email, agentFolder: cwd, defaultSchema: SCHEMA });
    if (asked.startsWith("okb_")) {
      const { result_file, ...callArgs } = args;
      content = await database.callTool("rpc", { function: asked, schema: SCHEMA, args: callArgs, ...(result_file === undefined ? {} : { result_file }) });
    } else {
      content = await database.callTool(asked, args);
    }
  }
  return JSON.parse(content.content[0].text);
}

/** The --project and --email of argv, and the words and other options left: { sign, words, options }. */
function splitOptions(argv, named = []) {
  const sign = [], words = [], options = {};
  for (let i = 0; i < argv.length; i++) {
    if (["--project", "--email", ...named].includes(argv[i])) {
      if (argv[i + 1] === undefined) throw new Error(`${argv[i]} needs a value.`);
      if (["--project", "--email"].includes(argv[i])) sign.push(argv[i], argv[i + 1]);
      else options[argv[i].slice(2)] = argv[i + 1];
      i++;
    } else if (argv[i].startsWith("--")) throw new Error(`${argv[i]} is not an option.`);
    else words.push(argv[i]);
  }
  return { sign, words, options };
}

/** The person a command that takes only --project and --email signs in as: their OKB function caller and Storage. */
export function signedInTools(argv, usage, cwd = process.cwd(), home = homedir()) {
  const options = parse(argv, cwd);
  if (options.name !== undefined) throw new Error(`${options.name} is not an option. ${usage}`);
  // The plugin's own settings name the sign-in once for a terminal.
  if (options.project === undefined && !readActor(cwd) && process.env.SUPABASE_PROJECT_REF && process.env.SUPABASE_AUTH_EMAIL) {
    options.project = process.env.SUPABASE_PROJECT_REF;
    options.email = process.env.SUPABASE_AUTH_EMAIL;
  }
  const who = account(options.project, options.email, home, cwd);
  const database = databaseTools({ ref: who.ref, email: who.email, agentFolder: cwd, defaultSchema: SCHEMA });
  return { call: database.call, storage: database.storage, who };
}

/** bigpuffin work: device jobs run on this computer, as the signed-in person, with the lock in the folder. embed is
 * registered first. Returns the exit code. */
export async function workCommand(argv, cwd = process.cwd(), home = homedir(), io = {}) {
  const { call, storage, who } = signedInTools(argv, WORK_USAGE, cwd, home);
  const current = () => keepCurrent(cwd, { call, send: watchSender(who), email: who.email, say: io.say });
  return runWork({ folder: cwd, call, keepCurrent: current, ...io, handlers: { extract: extractHandler({ storage }), embed: embedHandler(loadModel),
    profile: profileHandler({ storage }), match: matchHandler({ storage }), drift: driftHandler({ storage }) } });
}

/** bigpuffin query: one query over a source's copies, as the signed-in person. Returns the answer, or { ok: false, problem }. */
export async function queryCommand(argv, cwd = process.cwd(), home = homedir()) {
  const { sign, words } = splitOptions(argv);
  if (words.length !== 1) return { ok: false, problem: QUERY_USAGE };
  let query;
  const text = words[0].startsWith("@") ? readFileSync(resolve(cwd, words[0].slice(1)), "utf8") : words[0];
  try { query = JSON.parse(text); } catch (err) { return { ok: false, problem: `The query is not JSON: ${err instanceof Error ? err.message : err}` }; }
  const { call, storage } = signedInTools(sign, QUERY_USAGE, cwd, home);
  return runQuery(query, { call, storage });
}

/** bigpuffin to-parquet: JSON-lines files written as Parquet into a source's folder, as the signed-in person. */
export async function toParquetCommand(argv, cwd = process.cwd(), home = homedir()) {
  const { sign, words, options } = splitOptions(argv, ["--source", "--object", "--date", "--key"]);
  if (!options.source || !options.object || !words.length) return { ok: false, problem: TO_PARQUET_USAGE };
  const files = words.map(f => resolve(cwd, f));
  const missing = files.filter(f => !existsSync(f));
  if (missing.length) return { ok: false, problem: `No such file: ${missing.join(", ")}` };
  const { call, storage } = signedInTools(sign, TO_PARQUET_USAGE, cwd, home);
  return toParquet({ source: options.source, object: options.object, files, date: options.date, key: options.key }, { call, storage });
}

/** bigpuffin export: every record the signed-in person may read, as Markdown in a folder here, okb-export-<today>
 * unless --to names another. Returns the export's answer, or { ok: false, problem }. */
export async function exportCommand(argv, cwd = process.cwd(), home = homedir(), say = () => {}, now = new Date()) {
  const { sign, words, options } = splitOptions(argv, ["--to"]);
  if (words.length) return { ok: false, problem: EXPORT_USAGE };
  const folder = resolve(cwd, options.to ?? `okb-export-${now.toISOString().slice(0, 10)}`);
  const { call } = signedInTools(sign, EXPORT_USAGE, cwd, home);
  return exportMarkdown({ call, folder, now, say });
}

const real = file => { try { return realpathSync(file); } catch { return file; } };
if (process.argv[1] && real(fileURLToPath(import.meta.url)) === real(resolve(process.argv[1]))) {
  if (process.argv[2] === "setup") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${SETUP_USAGE}\n`); process.exit(0); }
    // OKB_SETUP_SIGN_IN and OKB_SETUP_SYNC name a stand-in sign-in and sync, for setup.test.mjs.
    process.exit(await setup(words, { signInArgs, signInPath: process.env.OKB_SETUP_SIGN_IN || SIGN_IN,
      ...(process.env.OKB_SETUP_SYNC ? { syncArgs: [process.env.OKB_SETUP_SYNC] } : {}) }));
  }
  if (process.argv[2] === "uninstall") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${UNINSTALL_USAGE}\n`); process.exit(0); }
    process.exitCode = await uninstall(words);
  } else if (process.argv[2] === "connector-settings") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${CONNECTOR_SETTINGS_USAGE}\n`); process.exit(0); }
    process.exitCode = await connectorSettings(words);
  } else if (process.argv[2] === "redeploy") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${REDEPLOY_USAGE}\n`); process.exit(0); }
    process.exitCode = await redeploy(words);
  } else if (process.argv[2] === "embed") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${EMBED_USAGE}\n`); process.exit(0); }
    let who;
    try {
      const options = parse(words);
      if (options.name !== undefined) throw new Error(`embed takes no ${options.name}.`);
      if (options.project === undefined && !readActor(process.cwd()) && process.env.SUPABASE_PROJECT_REF && process.env.SUPABASE_AUTH_EMAIL) {
        options.project = process.env.SUPABASE_PROJECT_REF;
        options.email = process.env.SUPABASE_AUTH_EMAIL;
      }
      who = account(options.project, options.email);
    } catch (err) { process.stderr.write(`${err instanceof Error ? err.message : err}\n${EMBED_USAGE}\n`); process.exit(2); }
    const database = databaseTools({ ref: who.ref, email: who.email, agentFolder: process.cwd(), defaultSchema: SCHEMA });
    process.exitCode = await runEmbed({ call: database.call, loadModel, download: (bucket, path) => database.storage.download(bucket, path) });
  } else if (process.argv[2] === "work") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${WORK_USAGE}\n`); process.exit(0); }
    try { process.exitCode = await workCommand(words, process.cwd(), homedir(), { say: line => process.stderr.write(`${line}\n`) }); }
    catch (err) { process.stderr.write(`${err instanceof Error ? err.message : err}\n`); process.exitCode = 1; }
  } else if (process.argv[2] === "query" || process.argv[2] === "to-parquet") {
    const words = process.argv.slice(3);
    const query = process.argv[2] === "query";
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${query ? QUERY_USAGE : TO_PARQUET_USAGE}\n`); process.exit(0); }
    let out;
    try { out = await (query ? queryCommand : toParquetCommand)(words); }
    catch (err) { out = { ok: false, problem: err instanceof Error ? err.message : String(err) }; }
    if (out.ok === false) { process.stderr.write(`${out.problem}\n`); process.exitCode = 1; }
    else process.stdout.write(`${JSON.stringify(out, null, 2)}\n`);
  } else if (process.argv[2] === "export") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${EXPORT_USAGE}\n`); process.exit(0); }
    let out;
    try { out = await exportCommand(words, process.cwd(), homedir(), line => process.stderr.write(`${line}\n`)); }
    catch (err) { out = { ok: false, problem: err instanceof Error ? err.message : String(err) }; }
    if (out.ok === false) { process.stderr.write(`${out.problem}\n`); process.exitCode = 1; }
    else {
      process.stdout.write(`Exported ${out.records} records from ${out.scopes} scopes to ${out.folder}.\n`);
      if (out.failed.length) { process.stdout.write(`${out.failed.length} could not be read. README.md lists them.\n`); process.exitCode = 1; }
    }
  } else if (process.argv[2] === "sync") {
    const words = process.argv.slice(3);
    if (words.includes("--help") || words.includes("-h")) { process.stdout.write(`${SYNC_USAGE}\n`); process.exit(0); }
    process.exitCode = await runSync(words);
  } else if (process.argv[2] === "sign-in") {
    let args;
    try { args = signInArgs(process.argv.slice(3)); }
    catch (err) { process.stderr.write(`${err instanceof Error ? err.message : err}\n`); process.exit(1); }
    const ran = spawnSync(process.execPath, args, { stdio: "inherit" });
    process.exit(ran.status ?? 1);
  } else {
    let options;
    try { options = parse(process.argv.slice(2)); }
    catch (err) { process.stderr.write(`${err instanceof Error ? err.message : err}\n${USAGE}\n`); process.exit(2); }
    if (options.name === undefined) { process.stdout.write(`${USAGE}\n`); process.exit(0); }
    // The plugin's own settings name the sign-in once for a terminal.
    if (options.project === undefined && !readActor(process.cwd()) && process.env.SUPABASE_PROJECT_REF && process.env.SUPABASE_AUTH_EMAIL) {
      options.project = process.env.SUPABASE_PROJECT_REF;
      options.email = process.env.SUPABASE_AUTH_EMAIL;
    }
    let out;
    try { out = await run(options); }
    catch (err) { out = { ok: false, problem: err instanceof Error ? err.message : String(err) }; }
    // The exit code is set, and Node ends once its connections close. Calling exit() with a connection
    // still open crashes Node on Windows, as sign-in.mjs found.
    if (out.ok === false) {
      process.stderr.write(`${String(out.problem).replace(" Never ask for the password in chat.", "")}\n`);
      process.exitCode = 1;
    } else {
      const { ok: _ok, ...rest } = out;
      process.stdout.write(JSON.stringify(Object.keys(rest).length === 1 && "result" in rest ? rest.result : rest, null, 2) + "\n");
    }
  }
}
