// The steps that make a person's folder, shared by bigpuffin setup and the sign-in: the folder, its agent setting and the
// agent's plugin from the bigpuffin marketplace.
//
// Every folder's agent is the assistant, the owner's and an administrator's included: it does an administrator's work
// for an administrator, and OKB refuses that work to anyone else. The owner's folder is ~/bigpuffin-admin, made before the
// owner has a Supabase account, and every member of staff's is ~/bigpuffin. An owner set up before kept a second folder,
// the work folder, which sync now moves to the assistant too.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

/** The marketplace's name in Claude Code, which each plugin's id ends with. */
export const MARKETPLACE_NAME = "bigpuffin";
/** The agent of every folder: a member of staff's, and the owner's. */
export const DEFAULT_AGENT = "assistant:assistant";
/** The agent of the owner's folder: the assistant, as every folder's. */
export const OWNER_AGENT = DEFAULT_AGENT;
/** The folder's name in the home folder when --folder is left out: every member of staff's. */
export const DEFAULT_FOLDER = "bigpuffin";
/** The owner's folder's name in the home folder, made by the install script before setup. */
export const SETUP_FOLDER = "bigpuffin-admin";

export class StepFailed extends Error {}

// On Windows, claude may be a .cmd that only a shell runs, and a shell takes one command line.
const shellWord = word => /[\s"&|<>^]/.test(word) ? `"${word.replaceAll('"', '\\"')}"` : word;
const claude = args => process.platform === "win32"
  ? spawnSync(`claude ${args.map(shellWord).join(" ")}`, { encoding: "utf8", shell: true, stdio: ["ignore", "pipe", "pipe"] })
  : spawnSync("claude", args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });

/** Runs one claude command, prints its message, and stops the run when it fails. */
export function runClaude(args, say) {
  const ran = claude(args);
  const text = `${ran.stdout ?? ""}${ran.stderr ?? ""}`.trim();
  if (ran.error || ran.status !== 0) {
    const why = ran.error?.code === "ENOENT" || process.platform === "win32" && /is not recognized/.test(text)
      ? "The claude command was not found. Install Claude Code's command-line tool, then run setup again."
      : text || `claude ${args.join(" ")} stopped with exit code ${ran.status}.`;
    throw new StepFailed(why);
  }
  // A folder signed in with --folder needs none of the plugin's own settings.
  const shown = text.replace(/^Installing plugin "[^"]+"\.\.\./, "").split(/\r?\n/).filter(line => !/userConfig options? not yet set/.test(line)).join("\n");
  if (shown) say(shown);
  return ran.stdout ?? "";
}

/** The JSON a claude list command prints, or [] when it prints none. */
export function claudeList(args) {
  const ran = claude([...args, "--json"]);
  if (ran.error || ran.status !== 0) return [];
  try { return JSON.parse(ran.stdout); } catch { return []; }
}

export function makeFolder(folder, say) {
  if (existsSync(folder)) { say(`${folder} is already there.`); return; }
  mkdirSync(folder, { recursive: true });
  say(`Made ${folder}.`);
}

/** The agent a folder's .claude/settings.json names, or null. */
export function folderAgent(folder) {
  try {
    const agent = JSON.parse(readFileSync(join(folder, ".claude", "settings.json"), "utf-8"))?.agent;
    return typeof agent === "string" ? agent.trim() : null;
  } catch { return null; }
}

/** Writes the folder's .claude/settings.json with the agent, keeping every other setting in it. */
export function writeAgentSetting(folder, agent, say) {
  const file = join(folder, ".claude", "settings.json");
  let settings = {};
  if (existsSync(file)) {
    try { settings = JSON.parse(readFileSync(file, "utf-8")); }
    catch { throw new StepFailed(`${file} is not JSON. Correct it or delete it, and run setup again.`); }
    if (!settings || typeof settings !== "object" || Array.isArray(settings)) throw new StepFailed(`${file} is not a settings file. Correct it or delete it, and run setup again.`);
    if (settings.agent === agent) { say(`${file} already names the ${agent} agent.`); return; }
  }
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, `${JSON.stringify({ ...settings, agent }, null, 2)}\n`);
  say(`${file} names the ${agent} agent.`);
}

/** Installs the agent's plugin from the bigpuffin marketplace, unless Claude Code already lists it. */
export function installAgentPlugin(agent, say) {
  const plugin = agent.split(":")[0];
  if (claudeList(["plugin", "list"]).some(p => p.id === `${plugin}@${MARKETPLACE_NAME}`)) say(`The ${plugin} plugin is already installed.`);
  else {
    say(`Installing ${plugin}@${MARKETPLACE_NAME}.`);
    runClaude(["plugin", "install", `${plugin}@${MARKETPLACE_NAME}`], say);
  }
}
