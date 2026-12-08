#!/usr/bin/env node
// Setup's helper, on the owner's computer, from this folder's files. The setup command, bigpuffin setup --owner, imports
// it, and a person working by hand can run it. It needs Node alone, with no Supabase command-line tool. It needs no
// password, key or token beyond the project's publishable key, which is public.
//
//   node build.mjs approve --ref <project reference> --folder <setup folder> --firm <business's name> [--slug <slug>] [--reset]
//   node build.mjs run --url <project URL> [--key <publishable key>] [--ref <project reference>] <file> [<file> ...]
//   node build.mjs bigpuffin-code --folder <setup folder>
//
// approve prints one SQL statement, which the setup command runs through the Management API. It makes the okb_setup
// schema, which the okb-setup hosted function reads, and approves this folder's setup files by their SHA-256, each to run once:
// setup.sql, file-search.sql, file-search-scopes.sql, schedule.sql with the project reference filled in, and
// first-administrator.sql, with reset.sql too for --reset. It keeps the business's name, --firm, in okb_setup.firm, which
// okb-setup sends Big Puffin's connector with each code, so Big Puffin knows whose project it is. It also writes a new sign-in code to the setup folder's
// .okb-owner-code, readable by the owner alone, for the owner's first sign-in, and approves the code by its SHA-256
// for a day. The code itself is never printed.
//
// run sends each file, in order, to the okb-setup hosted function, which runs it as postgres. It prints one line
// per file, and stops at the first that fails, with the database's message. Exit code 1 then.
//
// FUNCTIONS names each hosted function the setup command deploys through the Management API, in order, with its
// verify_jwt setting and the files it is deployed with. The functions' files are not in this plugin: Big Puffin's
// connector serves them to a business's setup, and the setup command checks what it gets against this list.
//
// bigpuffin-code prints, one line each, the one-time invitation code okb-setup made for each of Big Puffin's staff at
// the owner's sign-in, which the sign-in saved to the setup folder's .okb-bigpuffin-code, readable by the owner alone:
// the actor's name, the email to send the code to, the code and the day it runs out. Then it deletes the file, so the
// code is kept nowhere on the computer. The setup summary gives the owner each line. It prints nothing when the file
// holds no code, and says so when there is no file.
import process from "node:process";
import { createHash, randomBytes } from "node:crypto";
import { chmodSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { approveStatement, BUILD_FILES, FIRM, runFile, SLUG } from "../../../../knowledge-base/cli/setup-steps.mjs";
export { BUILD_FILES, FIRM, runFile, SLUG };

export const HERE = dirname(fileURLToPath(import.meta.url));
export const PROJECT_REF = /^[a-z0-9]{20}$/;
/** The file in the setup folder that holds the owner's sign-in code. */
export const OWNER_CODE_FILE = ".okb-owner-code";
/** The file in the setup folder where the owner's sign-in saves Big Puffin's invitation codes, as the knowledge-base plugin's sign-in-flow.mjs names it. */
export const BIGPUFFIN_CODE_FILE = ".okb-bigpuffin-code";

/**
 * The hosted functions, in the order setup deploys them. okb-setup runs the setup files; the file search
 * functions follow, each with every file it imports; then okb-invite, which stays, for the assistant's invitations,
 * okb-join, where an invited person spends their code and chooses their password, password-reset, which gives an
 * administrator a person's reset code, okb-upgrade, which applies Big Puffin's
 * signed upgrades for Big Puffin's own actor, login-open, which opens a shared login for the Login card alone, as Big
 * Puffin's connector signs each request, slack-approve, which records an approval given in Slack, on Big Puffin's
 * connector's signature alone, slack-ask, which answers a person's question asked in Slack as that person, on Big
 * Puffin's connector's signature alone, graph-reader, which stays off until an administrator adds the business's own
 * Anthropic API key, source-pull, which copies a connected system's pages into the business's own Storage once an
 * administrator switches its hosted pulls on, source-query, which answers a question from those copies as the person
 * and takes a page of rows a person's session pulled,
 * source-watch, which copies each mailbox an administrator keeps current every 5 minutes and each calendar feed an
 * administrator keeps on the sources card every 15 minutes, on the
 * jobs secret or an administrator's sign-in, source-alert, which takes a system's change alert on its signature alone,
 * and okb-mail, which reads and sends from the business's mailboxes for an administrator, as the person, and sends or
 * changes a mailbox only on Big Puffin's connector's signature.
 *
 * shared names the files of functions/_shared a function imports, as ../_shared/<file>. Such a function is deployed as
 * the Supabase CLI deploys one: its own files under <name>/, the shared ones under _shared/, and its entrypoint
 * <name>/index.ts, so each import finds the same file deployed as on this computer.
 */
export const FUNCTIONS = [
  { name: "okb-setup", verify_jwt: false, files: ["index.ts", "bigpuffin.ts"] },
  { name: "file-search-worker", verify_jwt: false, files: ["index.ts", "text.ts", "vendor/sheetjs-0.20.3/xlsx.mjs", "vendor/sheetjs-0.20.3/types/index.d.ts"], shared: ["chunk.ts"] },
  { name: "file-search", verify_jwt: true, files: ["index.ts"] },
  { name: "file-search-purge", verify_jwt: true, files: ["index.ts"] },
  { name: "okb-invite", verify_jwt: true, files: ["index.ts"] },
  { name: "okb-join", verify_jwt: false, files: ["index.ts"] },
  { name: "password-reset", verify_jwt: true, files: ["index.ts"] },
  { name: "okb-upgrade", verify_jwt: true, files: ["index.ts", "upgrade-key.ts"] },
  { name: "login-open", verify_jwt: true, files: ["index.ts", "login-key.ts"] },
  { name: "slack-approve", verify_jwt: false, files: ["index.ts", "approve-key.ts"] },
  { name: "slack-ask", verify_jwt: false, files: ["index.ts", "ask-key.ts"] },
  { name: "graph-reader", verify_jwt: false, files: ["index.ts", "prompt.ts"] },
  { name: "source-pull", verify_jwt: false, files: ["index.ts"], shared: ["intake.ts", "suspect.ts", "kinds.ts", "chunk.ts", "parquet.ts"] },
  { name: "source-query", verify_jwt: true, files: ["index.ts", "query.ts", "take.ts"], shared: ["intake.ts", "suspect.ts", "kinds.ts", "chunk.ts", "parquet.ts"] },
  { name: "source-watch", verify_jwt: false, files: ["index.ts", "https.ts", "ical/feed.ts", "ical/parse.ts", "ical/recurrence.ts", "ical/instant.ts"], shared: ["intake.ts", "suspect.ts", "kinds.ts", "chunk.ts", "parquet.ts", "imap.ts"] },
  { name: "source-alert", verify_jwt: false, files: ["index.ts"] },
  { name: "okb-mail", verify_jwt: true, files: ["index.ts", "okb.ts", "read.ts", "send.ts", "signature.ts", "smtp.ts", "connector-key.ts"],
    shared: ["imap.ts", "extract.ts", "pdf-guard.ts", "pdf-crypt.ts", "kinds.ts", "vendor/sheetjs-0.20.3/xlsx.mjs", "vendor/sheetjs-0.20.3/types/index.d.ts"] },
];

export const USAGE = `Usage: node build.mjs approve --ref <project reference> --folder <setup folder> --firm <business's name> [--slug <slug>] [--reset]
       node build.mjs run --url <project URL> [--key <publishable key>] [--ref <project reference>] <file> [<file> ...]
       node build.mjs bigpuffin-code --folder <setup folder>`;

const sha256 = text => createHash("sha256").update(text, "utf8").digest("hex");

/** A setup file's text as okb-setup runs it: schedule.sql with the project reference filled in. */
export function fileText(name, ref, folder = HERE) {
  if (!BUILD_FILES.includes(name) && name !== "reset.sql") throw new Error(`${name} is not one of setup's files: ${[...BUILD_FILES, "reset.sql"].join(", ")}.`);
  const text = readFileSync(join(folder, name), "utf8");
  if (name !== "schedule.sql") return text;
  if (!PROJECT_REF.test(ref ?? "")) throw new Error("schedule.sql needs the project reference.");
  return text.replaceAll("<project reference>", ref);
}


/** The statement that makes okb_setup and approves the files and the owner's code, and the code file it wrote. */
export function approve({ ref, folder, firm, slug, reset = false }, { here = HERE, code = randomBytes(32).toString("hex") } = {}) {
  if (!PROJECT_REF.test(ref ?? "")) throw new Error(`${ref ?? "--ref"} is not a project reference.`);
  const name = (firm ?? "").trim();
  if (!FIRM.test(name)) throw new Error(`--firm needs the business's name, of 1 to 200 characters.`);
  if (slug !== undefined && slug !== null && !SLUG.test(slug)) throw new Error(`--slug needs lower-case words and numbers joined by hyphens, of 2 to 40 characters.`);
  if (!folder || !existsSync(folder)) throw new Error(`${folder ?? "--folder"} is not a folder.`);
  const codeFile = join(resolve(folder), OWNER_CODE_FILE);
  writeFileSync(codeFile, `${code}\n`, { mode: 0o600 });
  try { chmodSync(codeFile, 0o600); } catch {}
  const files = [...(reset ? ["reset.sql"] : []), ...BUILD_FILES];
  // The statement itself is setup-steps.mjs's, which Big Puffin's website setup sends too.
  const sql = approveStatement({ rows: files.map(name => ({ sha256: sha256(fileText(name, ref, here)), name })), firm: name, slug, codeSha256: sha256(code) });
  return { sql, codeFile };
}

/** The day a code runs out, in words, such as 1 November 2026. */
const day = iso => new Date(iso).toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" });

/** Big Puffin's codes from the setup folder, one line each, and the file deleted, unless keep is true. */
export function bigpuffinCodes(folder, { keep = false } = {}) {
  if (!folder || !existsSync(folder)) throw new Error(`${folder ?? "--folder"} is not a folder.`);
  const file = join(resolve(folder), BIGPUFFIN_CODE_FILE);
  if (!existsSync(file)) throw new Error(`${folder} holds no ${BIGPUFFIN_CODE_FILE}: the owner's sign-in saved no code for Big Puffin, or it was read already.`);
  let codes;
  try { codes = JSON.parse(readFileSync(file, "utf8")); } catch { codes = null; }
  if (!Array.isArray(codes)) throw new Error(`${file} is not the list the owner's sign-in saves.`);
  if (!keep) rmSync(file, { force: true });
  return codes.map(c => `${c.name}, ${c.email}: ${c.code}, until ${day(c.expires_at)}`);
}

function options(argv) {
  const out = { files: [] };
  for (let i = 0; i < argv.length; i++) {
    const word = argv[i];
    if (word === "--reset") out.reset = true;
    else if (["--ref", "--folder", "--url", "--key", "--firm", "--slug"].includes(word)) {
      if (argv[i + 1] === undefined) throw new Error(`${word} needs a value.`);
      out[word.slice(2)] = argv[++i];
    } else if (word.startsWith("--")) throw new Error(`${word} is not an option.`);
    else out.files.push(word);
  }
  return out;
}

export async function main(argv, { say = line => process.stdout.write(`${line}\n`), fail = line => process.stderr.write(`${line}\n`) } = {}) {
  const [command, ...rest] = argv;
  let o;
  try { o = options(rest); } catch (err) { fail(`${err.message}\n${USAGE}`); return 2; }
  try {
    if (command === "approve") {
      const { sql, codeFile } = approve(o);
      say(sql);
      fail(`The owner's sign-in code is in ${codeFile}.`);
      return 0;
    }
    if (command === "bigpuffin-code") { for (const line of bigpuffinCodes(o.folder)) say(line); return 0; }
    if (command === "run") {
      const ref = o.ref ?? /^https:\/\/([a-z0-9]{20})\.supabase\.co\/?$/.exec(o.url ?? "")?.[1];
      if (!o.url || !o.files.length) throw new Error(`run needs --url and at least one file.\n${USAGE}`);
      for (const name of o.files) {
        const ran = await runFile(o.url, o.key, name, fileText(name, ref));
        if (!ran.ok) { fail(`${name}: failed: ${ran.problem}`); return 1; }
        say(`${name}: done`);
      }
      return 0;
    }
    fail(USAGE);
    return 2;
  } catch (err) {
    fail(err instanceof Error ? err.message : String(err));
    return 1;
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exitCode = await main(process.argv.slice(2));
