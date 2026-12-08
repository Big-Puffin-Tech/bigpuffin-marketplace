// bigpuffin.mjs setup: sets up one person's folder from the Terminal. One folder works in one client's
// project as one person. It makes the folder, where the person puts files for their agent and the agent
// keeps its work, writes the folder's agent setting,
// installs the agent's plugin from the bigpuffin marketplace, and runs the sign-in with --folder, which
// writes the folder's actor file. Its last step, the first after a first sign-in, is bigpuffin sync in the
// folder, which installs the business's own release of its plugins from OKB in place of the public copy.
//
//   node bigpuffin.mjs setup [--folder <folder>] --email <email> [--url <project URL> --key <publishable key>] [--agent <plugin>:<agent>] [--new-password]
//   node bigpuffin.mjs setup [--folder <folder>] --email <email> --url <project URL> --key <publishable key> --join [--agent <plugin>:<agent>]
//   node bigpuffin.mjs setup --owner --folder <folder>
//   node bigpuffin.mjs setup --owner [--folder <folder>] --folder-only
//
// --join is the first sign-in of a person their administrator added with a one-time invitation code: the sign-in asks
// the code and the password they choose, twice, in place of a password someone gave them. Every other step is the same.
//
// The folder is ~/bigpuffin unless --folder names another, and the owner's setup folder ~/bigpuffin-admin. A folder set up
// before under another name, such as ~/okb, keeps working: run setup again with --folder naming it.
//
// --owner is the business's owner's setup of Big Puffin, and needs --folder: it makes the folder, names the assistant
// as its agent and installs its plugin, then sets Big Puffin up in one run through Supabase's Management API, as owner-setup.mjs describes,
// and ends with bigpuffin sync in the folder. With --folder-only, as the install script runs it before the owner has a Supabase
// account, it stops once the folder is made, and the owner then types "Set up Big Puffin" in a session on the folder.
//
// Each step prints what it did, or that it was already done, so running it again is safe. A failed step
// stops the run with Claude Code's or the sign-in's message, and every step before it stays done.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { accountEmail } from "../mcp/lib/session.mjs";
import { findBusiness, businessSlug } from "../mcp/lib/business.mjs";
import { readActor } from "../mcp/lib/actor-file.mjs";
import { nodeMismatch } from "./node-version.mjs";
import { osMismatch } from "./os-version.mjs";
import { ownerSetup } from "./owner-setup.mjs";
import { DEFAULT_AGENT, DEFAULT_FOLDER, MARKETPLACE_NAME, OWNER_AGENT, SETUP_FOLDER, StepFailed, installAgentPlugin, makeFolder, writeAgentSetting } from "./folders.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
/** The marketplace this command runs from, such as Claude Code's copy of the bigpuffin marketplace. */
export const MARKETPLACE = resolve(HERE, "../../..");
export { DEFAULT_AGENT, DEFAULT_FOLDER, MARKETPLACE_NAME, OWNER_AGENT, SETUP_FOLDER };
/** What the owner types in a session on their folder to start setup. */
export const OWNER_PHRASE = "Set up Big Puffin";

export const SETUP_USAGE = `Usage: node bigpuffin.mjs setup [--folder <folder>] --email <email> [--business <short name> | --url <project URL> --key <publishable key>] [--agent <plugin>:<agent>] [--new-password]
       node bigpuffin.mjs setup [--folder <folder>] --email <email> (--business <short name> | --url <project URL> --key <publishable key>) --join [--agent <plugin>:<agent>]
       node bigpuffin.mjs setup --owner --folder <folder>
       node bigpuffin.mjs setup --owner [--folder <folder>] --folder-only

setup sets up a folder for one person in their business's OKB: the folder, ~/${DEFAULT_FOLDER} unless --folder
names another, where you put files for your agent and your agent keeps its work, the agent the folder works with, ${DEFAULT_AGENT} unless --agent names another, that agent's plugin
from the ${MARKETPLACE_NAME} marketplace, and the person's sign-in as --email. A session opened on the
folder then works as that person. Last, it runs bigpuffin sync in the folder, which installs the business's own
release of its plugins from OKB's Plugins scope in place of the public copy. --url and --key give the project's address and publishable key,
from the Supabase dashboard's Connect button; without them the sign-in asks. --business gives your business's short name instead,
the last part of its Big Puffin address, https://mcp.bigpuffin.dev/<short name>, and setup reads the project's address
and publishable key from Big Puffin's connector. --new-password replaces the first password.

--join is for a person their administrator added with a one-time invitation code. The sign-in asks for the code
and a password you choose, twice, and needs --url and --key.

--owner is for the business's owner. It makes the folder, ~/${SETUP_FOLDER} with --folder-only unless --folder names another, names the assistant, ${OWNER_AGENT}, as the
folder's agent, and installs its plugin. Then it sets Big Puffin up in one run: it asks for a Supabase access token,
your business's name, your name, your email and the password you choose, builds your Big Puffin knowledge base in your
Supabase project, and makes the settings of Big Puffin's connector. Run it again after a stop, and it carries on.
--folder-only stops once the folder is made, with no sign-in and no bigpuffin sync. The owner then types
"${OWNER_PHRASE}" in a session opened on the folder.

The owner's folder works with the assistant, as every folder does. It does the owner's administrator work, such as
setup, staff, grants and approvals, as well as routines and records.`;

const VALUED = ["--email", "--folder", "--agent", "--url", "--key", "--business"];

/** The command line's options. */
export function parseSetup(argv) {
  const out = { newPassword: false, owner: false, join: false, folderOnly: false };
  for (let i = 0; i < argv.length; i++) {
    const word = argv[i];
    if (word === "--new-password") out.newPassword = true;
    else if (word === "--owner") out.owner = true;
    else if (word === "--join") out.join = true;
    else if (word === "--folder-only") out.folderOnly = true;
    else if (VALUED.includes(word)) {
      if (argv[i + 1] === undefined || argv[i + 1].startsWith("--")) throw new Error(`${word} needs a value.`);
      out[word.slice(2)] = argv[++i];
    } else throw new Error(`${word} is not an option of setup.`);
  }
  if (out.folderOnly && !out.owner) throw new Error("--folder-only goes with --owner.");
  if (out.owner) {
    const other = ["email", "url", "key", "agent", "business"].filter(name => out[name] !== undefined).map(name => `--${name}`);
    if (out.newPassword) other.push("--new-password");
    if (out.join) other.push("--join");
    if (other.length) throw new Error(`--owner takes only --folder, since there is no project to sign in to yet: leave out ${other.join(", ")}.`);
    if (!out.folderOnly && out.folder === undefined) throw new Error("--owner needs --folder, the folder setup keeps its files in.");
    out.agent = OWNER_AGENT;
    return out;
  }
  if (!out.email) throw new Error("--email is needed.");
  if (!accountEmail(out.email)) throw new Error(`${out.email} is not an email address.`);
  out.email = accountEmail(out.email);
  if ((out.url === undefined) !== (out.key === undefined)) throw new Error("--url and --key go together.");
  if (out.business !== undefined) {
    if (out.url !== undefined) throw new Error("--business finds the project's address and publishable key, so leave out --url and --key.");
    if (!businessSlug(out.business)) throw new Error(`${out.business} is not a business's short name. It is the last part of your business's Big Puffin address, https://mcp.bigpuffin.dev/<short name>.`);
    out.business = businessSlug(out.business);
  }
  if (out.join && out.url === undefined && out.business === undefined) throw new Error("--join needs --business, or --url and --key, the project's address and publishable key.");
  if (out.join && out.newPassword) throw new Error("--join and --new-password do not go together: with --join you choose your password.");
  out.agent ??= DEFAULT_AGENT;
  return out;
}

/** Each agent in a plugin of the marketplace, as <plugin>:<agent>, from the plugins' agents folders. */
export function marketplaceAgents(marketplace = MARKETPLACE) {
  const listed = JSON.parse(readFileSync(join(marketplace, ".claude-plugin", "marketplace.json"), "utf-8")).plugins ?? [];
  const agents = [];
  for (const plugin of listed) {
    if (typeof plugin.source !== "string") continue;
    const folder = join(marketplace, plugin.source, "agents");
    let files = [];
    try { files = readdirSync(folder).filter(f => f.endsWith(".md")).sort(); } catch { continue; }
    for (const file of files) {
      const text = readFileSync(join(folder, file), "utf-8");
      const name = /^---\r?\n[\s\S]*?^name:\s*(\S+)\s*$/m.exec(text)?.[1] ?? file.slice(0, -3);
      agents.push(`${plugin.name}:${name}`);
    }
  }
  return agents;
}

/** True when a saved sign-in for the email on the project is on this computer. */
const signedIn = (home, ref, email) => existsSync(join(home, ".config", "supabase-auth", ref, `${email}.json`));

function runSignIn(signInPath, args, say) {
  say("Signing in. Type each password into the sign-in's own prompt.");
  const ran = spawnSync(process.execPath, [signInPath, ...args], { stdio: "inherit" });
  if (ran.status !== 0) throw new StepFailed(`The sign-in stopped${ran.status === null ? "" : ` with exit code ${ran.status}`}. Run setup again to sign in.`);
}

function runSync(syncArgs, folder, say) {
  say("Installing your business's own release of its plugins, with bigpuffin sync.");
  const ran = spawnSync(process.execPath, syncArgs, { stdio: "inherit", cwd: folder });
  if (ran.status !== 0) throw new StepFailed(`bigpuffin sync stopped${ran.status === null ? "" : ` with exit code ${ran.status}`}. In ${folder}, run bigpuffin sync again.`);
}

/** The project's ref, from its address, such as https://<ref>.supabase.co, or undefined for another address. */
function projectRef(url) {
  try { return /^([a-z0-9]{20})\.supabase\.co$/.exec(new URL(url).hostname)?.[1]; } catch { return undefined; }
}

/**
 * Runs setup. `signInArgs` builds bigpuffin.mjs sign-in's arguments, and `signInPath` names the sign-in to run.
 * `syncArgs` is the node command line of bigpuffin sync, run in the folder once the folder is signed in.
 * Returns 0 when every step is done, 1 when a step failed, and 2 for a wrong command line. With --owner, and without
 * --folder-only, it returns a promise of owner-setup.mjs's exit code, which may also be 3, run again later.
 */
export function setup(argv, { home = homedir(), cwd = process.cwd(), signInArgs, signInPath, syncArgs = [resolve(HERE, "bigpuffin.mjs"), "sync"], marketplace = MARKETPLACE, say = line => process.stdout.write(`${line}\n`), fail = line => process.stderr.write(`${line}\n`) } = {}) {
  let o;
  try { o = parseSetup(argv); }
  catch (err) { fail(`${err.message}\n${SETUP_USAGE}`); return 2; }
  const mismatch = nodeMismatch() ?? osMismatch(process.platform, undefined, { owner: o.owner });
  if (mismatch) { fail(mismatch); return 1; }
  // --business reads the project's address and publishable key from Big Puffin's connector first, so the person gives only
  // their email and the business's short name.
  if (o.business !== undefined) {
    return findBusiness(o.business).then(business => {
      say(`Found ${business.name} on Big Puffin, at ${business.url}.`);
      return setup(argv.filter((w, i) => w !== "--business" && argv[i - 1] !== "--business").concat(["--url", business.url, "--key", business.key]),
        { home, cwd, signInArgs, signInPath, syncArgs, marketplace, say, fail });
    }, err => { fail(err.message); return 1; });
  }
  try {
    const agents = marketplaceAgents(marketplace);
    if (!agents.includes(o.agent)) throw new StepFailed(`${o.agent} is not an agent in the ${MARKETPLACE_NAME} marketplace. Its agents are: ${agents.join(", ")}.`);
    const folder = resolve(o.folder ?? join(home, o.owner ? SETUP_FOLDER : DEFAULT_FOLDER));
    // A folder works as one person in one business. Setup for another person or another business leaves a folder signed
    // in already untouched, and names the option that gives the new sign-in a folder of its own.
    if (!o.owner) {
      const held = readActor(folder);
      const ref = o.url === undefined ? undefined : projectRef(o.url);
      if (held?.ok && (held.value.auth_email !== o.email || (ref !== undefined && held.value.project_ref !== ref)))
        throw new StepFailed(`${folder} is already signed in as ${held.value.auth_email}, in the project ${held.value.project_ref}, so setup changed nothing. Run the same command again with --folder and a new folder's name added, such as --folder ${join(home, `${DEFAULT_FOLDER}-2`)}.`);
    }
    makeFolder(folder, say);
    writeAgentSetting(folder, o.agent, say);
    installAgentPlugin(o.agent, say);
    if (o.owner) {
      if (!o.folderOnly) {
        // Setup ends in the folder with bigpuffin sync, which installs the business's own release of its plugins.
        const endFolder = f => { runSync(syncArgs, f, say); };
        return ownerSetup(["--folder", folder], { say, endFolder });
      }
      say(`Done. Start a new Code session on ${folder}, and type: ${OWNER_PHRASE}`);
      return 0;
    }
    const actor = readActor(folder);
    // --new-password always runs the sign-in, so a reset first password is replaced.
    if (!o.newPassword && actor?.ok && actor.value.auth_email === o.email && signedIn(home, actor.value.project_ref, o.email)) {
      say(`${folder} is already signed in as ${o.email}.`);
    } else {
      const where = o.url === undefined ? [] : ["--url", o.url, "--key", o.key];
      runSignIn(signInPath, signInArgs([...(o.newPassword ? ["--new-password"] : []), ...(o.join ? ["--join"] : []), ...where, "--folder", folder, "--email", o.email], o.email).slice(1), say);
    }
    runSync(syncArgs, folder, say);
    say(`Done. Start a new Code session on ${folder}, and type: who am I?`);
    return 0;
  } catch (err) {
    if (!(err instanceof StepFailed)) throw err;
    fail(err.message);
    return 1;
  }
}
