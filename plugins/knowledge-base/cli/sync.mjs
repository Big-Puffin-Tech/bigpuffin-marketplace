// bigpuffin.mjs sync: keeps a person's plugins up to date from their client's own OKB.
//
//   node bigpuffin.mjs sync [--project <ref> --email <email>] [--into <local folder>]
//
// Big Puffin publishes each release of the client's plugins to the Plugins scope's bucket. sync lists
// and downloads them signed in as the person: the sign-in --project and --email name, else the one the
// current folder's actor file names, else the only one saved. It downloads the newest release newer than
// the local copy's RELEASE, checks the release's MANIFEST.sig against Big Puffin's keys and every file against the
// release's MANIFEST, and swaps the copy in only when both hold. It unpacks a release's files from its release.zip, or
// downloads each one for a release without one. A folder with no MANIFEST, or no MANIFEST.sig yet,
// is a publish under way and is passed over; a release that fails its check, its signature included, is reported and
// passed over, and the next older one is taken. It then reads every
// workflow plugin scope, plugins_<workflow>, the person's grants reach, as okb_get_scopes lists them, and puts
// the newest release of each into the copy at plugins/<name>, listed in the copy's marketplace.json. A release whose
// plugin.json names another plugin is passed over, with its own line. A workflow plugin whose scope the person no
// longer reaches is taken out of the copy. The copy, by default
// okb-marketplace/<project reference> in the home folder, is a Git repository, and each release is
// committed to it. sync then registers the copy as the bigpuffin marketplace in Claude Code's settings,
// as a git source with a file:// URL, in place of Big Puffin's public copy. It runs
// `claude plugin marketplace update bigpuffin`, and `claude plugin update` for each plugin installed
// from it, and prints each one's old and new version, and each plugin of the release not installed.
// It then prints, once, each old upload folder holding files, with the folder to move them into. A folder whose agent
// setting names the business analyst, or the database admin before it, is moved to the assistant, whose plugin is
// installed when it is not, and the business-analyst plugin is uninstalled once no folder names it. Once the marketplace lists the plugins under their new names, knowledge-base and
// assistant, it moves each install of okb and bigpuffin to them, with their settings, data folder and folders' agent.
// It exits 0 when every step worked, or when the Plugins scope shows the person no release yet, and 1
// when a step failed. Once the copy is known, it writes the run's result beside it, <copy>.sync.json: when the run
// started and ended, its exit code, the release it started from and the one it ended at or stopped on, the notes of
// each release it installed, from the release's NOTES.md, and the line that says what stopped it. The knowledge-base plugin's
// plugin-updates hook, which starts it in the background, reads that file to tell the person how the run ended.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, cpSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { pathToFileURL } from "node:url";
import { check, downloadRelease, isPluginScope, listReleases, MARKETPLACE_NAME, OWN_PLUGIN_NAMES, pluginScope, RELEASE_NAME, unfinished, workflowPlugin } from "./releases.mjs";
import { callRpc } from "../mcp/lib/session.mjs";
import { openAccess } from "./okb-session.mjs";
import { ACTOR_FILE, FOLDER_MARK, readActorFile, writeFolderMark } from "../mcp/lib/actor-file.mjs";
import { madeBySetup } from "../mcp/lib/session-folder.mjs";
import { shellQuote } from "../mcp/lib/shell-quote.mjs";

export { check, MARKETPLACE_NAME, RELEASE_NAME };

export const SYNC_USAGE = `Usage: node bigpuffin.mjs sync [--project <ref> --email <email>] [--into <local folder>]

sync installs the newest release of your business's plugins from the Plugins scope of your business's OKB,
signed in as you: in your folder, as the folder's person, or as --project and --email. It checks
every file against the release's MANIFEST, keeps the release as a Git copy in --into, by default
okb-marketplace/<project reference> in your home folder, registers that copy in Claude Code as the
${MARKETPLACE_NAME} marketplace, and updates each plugin installed from it.`;

/** The command line's options. Throws with SYNC_USAGE when they are unreadable. */
export function parseSync(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const word = argv[i];
    if (["--project", "--email", "--into"].includes(word) && argv[i + 1] !== undefined && !argv[i + 1].startsWith("--")) out[word.slice(2)] = argv[++i];
    else throw new Error(`${word} is not an option of sync.\n${SYNC_USAGE}`);
  }
  if ((out.project === undefined) !== (out.email === undefined)) throw new Error(`--project and --email go together.\n${SYNC_USAGE}`);
  return out;
}

/** The local copy for a project: --into, or okb-marketplace/<ref> in the home folder. */
export const localCopy = (ref, into, home = homedir()) => resolve(into ?? join(home, "okb-marketplace", ref));

/** The release folders in the Plugins scope, newest first. Throws with Storage's words when they cannot be listed. */
export async function releases(access) {
  const listed = await listReleases(access);
  if (!listed.ok) throw new Error(`The releases in OKB could not be listed: ${listed.problem}`);
  return listed.names;
}

/** A folder this command cannot remove, with the command that removes it. */
export class StuckFolder extends Error {
  constructor(folder, err, platform = process.platform) {
    // The folder is quoted for the person's shell, so nothing in its name can run as a command.
    const command = platform === "win32" ? `Remove-Item -Recurse -Force -LiteralPath ${shellQuote(platform)(folder)}` : `rm -rf ${shellQuote(platform)(folder)}`;
    super(`The folder ${folder} could not be removed (${err.code ?? err.message}). Close any program with a file open in it, then remove it with:\n  ${command}`);
    this.folder = folder;
  }
}

/** Gives the owner write on a folder and all it holds, so a read-only copy can be replaced. */
export function makeWritable(folder) {
  let stat;
  try { stat = lstatSync(folder); } catch { return; }
  if (stat.isSymbolicLink()) return;
  if (stat.isDirectory()) {
    if ((stat.mode & 0o700) !== 0o700) chmodSync(folder, stat.mode | 0o700);
    for (const name of readdirSync(folder)) makeWritable(join(folder, name));
  } else if ((stat.mode & 0o600) !== 0o600) chmodSync(folder, stat.mode | 0o600);
}

/** Removes a folder and all it holds, with Node's own retries. Throws StuckFolder when the folder stays. */
export function removeFolder(folder, remove = rmSync) {
  try { makeWritable(folder); remove(folder, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }); }
  catch (err) { throw new StuckFolder(folder, err); }
}

/** Another sync, still going, holds the lock beside the copy. */
export class SyncRunning extends Error {}

/** Takes the lock beside the copy, `<local>.lock`, holding this run's process id, and frees it when the
 * run ends. A lock whose process has ended is taken over, and one that names this run already, as the knowledge-base plugin's
 * plugin-updates hook writes it for a run it starts, is kept. Throws SyncRunning while another run holds it. */
/** How long a lock with no process id yet counts as a run starting, as the plugin-updates hook takes it. */
export const CLAIMING_MS = 10_000;
export function takeLock(local, pid = process.pid) {
  const lock = `${local}.lock`;
  mkdirSync(dirname(lock), { recursive: true });
  const free = () => process.on("exit", () => { try { if (Number(readFileSync(lock, "utf8").trim()) === pid) rmSync(lock, { force: true }); } catch {} });
  for (let tries = 0; tries < 2; tries++) {
    try {
      writeFileSync(lock, `${pid}\n`, { flag: "wx" });
      free();
      return lock;
    } catch (err) {
      if (err.code !== "EEXIST") throw err;
      const held = readFileSync(lock, "utf8").trim();
      if (Number(held) === pid) { free(); return lock; }
      // A lock with no process id yet, made in the last CLAIMING_MS, is the plugin-updates hook starting a run: it takes
      // the lock empty and writes the run's process id once it has started it.
      let age = Infinity;
      try { age = Date.now() - statSync(lock).mtimeMs; } catch {}
      if (!/^[1-9][0-9]*$/.test(held) && age < CLAIMING_MS) throw new SyncRunning("Another bigpuffin sync is starting. Wait for it to finish, then run bigpuffin sync again if you need to.");
      const other = Number(held);
      let running = false;
      try { process.kill(other, 0); running = Number.isInteger(other) && other > 0; } catch (e) { running = e.code === "EPERM"; }
      if (running) throw new SyncRunning(`Another bigpuffin sync is still copying, as process ${other}. Wait for it to finish, then run bigpuffin sync again if you need to.`);
      rmSync(lock, { force: true });
    }
  }
  throw new SyncRunning(`The lock ${lock} could not be taken. Run bigpuffin sync again.`);
}

/** Where this process runs inside local, as a path relative to it, or null when it runs elsewhere. */
function placeIn(local) {
  let here;
  try { here = realpathSync(process.cwd()); } catch { return null; }
  let base;
  try { base = realpathSync(local); } catch { return null; }
  const place = relative(base, here);
  return place === "" || (!place.startsWith("..") && !isAbsolute(place)) ? place : null;
}

/** For a run inside the copy at local, moves this process out to the folder holding the copy before the swap, and
 * returns the step that moves it back to the same place in the new copy, or to the copy itself where the new copy has
 * no such folder. Returns null for a run elsewhere. A run left in the folder the swap deletes fails each command it
 * starts. */
export function stepOutOf(local) {
  const place = placeIn(local);
  if (place === null) return null;
  try { process.chdir(dirname(local)); } catch { return null; }
  return () => { try { process.chdir(existsSync(join(local, place)) ? join(local, place) : local); } catch { /* it stays beside the copy */ } };
}

/** The line that ends a run started inside the copy: the terminal that started it is still in the replaced copy. */
export const backInto = (local, platform = process.platform) => `This terminal was in the copy that was replaced. Run: cd ${shellQuote(platform)(local)}`;

/** Thrown on Windows by a run inside the copy, before anything is downloaded: the terminal that started it holds the
 * folder, and Windows renames no folder a terminal is in. */
export class InsideCopy extends Error {
  constructor() { super("This terminal is in your copy, which the update replaces. Run cd ~, then run bigpuffin sync again."); }
}

/** Throws InsideCopy on Windows for a run inside the copy at local. */
export function refuseInside(local, platform = process.platform) {
  if (platform === "win32" && placeIn(local) !== null) throw new InsideCopy();
}

/** Downloads the newest release that checks into local. Returns { from, to, failed, warning, steppedOut } with failed
 * as [name, problems] for each release with a MANIFEST that was passed over, and steppedOut true when the run started
 * inside the copy and was moved into the new one. On Windows, a run inside the copy throws InsideCopy first. */
export async function sync(access, local, { remove = folder => removeFolder(folder), platform = process.platform } = {}) {
  refuseInside(local, platform);
  const from = existsSync(join(local, "RELEASE")) ? readFileSync(join(local, "RELEASE"), "utf8").trim() : "";
  const failed = [];
  const incoming = `${local}.incoming`;
  for (const name of (await releases(access)).filter(name => name > from)) {
    try {
      remove(incoming);
      let problems;
      try { problems = await downloadRelease(access, name, incoming); }
      catch (err) { problems = [`downloading failed: ${err instanceof Error ? err.message : err}`]; }
      if (problems.length) {
        remove(incoming);
        // A folder with no MANIFEST or no signature yet is a publish under way, and is not a release.
        if (!unfinished(problems)) failed.push([name, problems]);
        continue;
      }
      writeFileSync(join(incoming, "RELEASE"), `${name}\n`);
      if (existsSync(join(local, ".git"))) renameSync(join(local, ".git"), join(incoming, ".git"));
      // The workflow plugins the copy held, so the next step puts each back, or says it is gone.
      if (existsSync(join(local, WORKFLOWS_FILE))) cpSync(join(local, WORKFLOWS_FILE), join(incoming, WORKFLOWS_FILE));
      const old = `${local}.old`;
      remove(old);
      const back = stepOutOf(local);
      if (existsSync(local)) renameSync(local, old);
      renameSync(incoming, local);
      back?.();
      let warning = null;
      try { remove(old); } catch (err) { warning = err.message; }
      return { from, to: name, failed, warning, steppedOut: Boolean(back) };
    } catch (err) {
      // The release the run stopped on goes into the run's result, so the plugin-updates hook starts no run for it again.
      if (err && typeof err === "object" && !err.release) err.release = name;
      throw err;
    }
  }
  return { from, to: null, failed };
}

/**
 * Why the plugin at folder/plugins/<name> may not be installed as name: its plugin.json is missing or unreadable, or
 * names another plugin. null when its plugin.json names it name.
 */
export function misnamed(folder, name) {
  let named;
  try { ({ name: named } = JSON.parse(readFileSync(join(folder, "plugins", name, ".claude-plugin", "plugin.json"), "utf8"))); }
  catch { return `it has no readable plugins/${name}/.claude-plugin/plugin.json`; }
  return named === name ? null : `its plugin.json names the plugin ${JSON.stringify(named)}, not ${name}`;
}

/** The file in the copy naming each workflow plugin it holds, with its scope and release. */
export const WORKFLOWS_FILE = "WORKFLOWS.json";

/** The code of each workflow plugin scope, plugins_<workflow>, that okb_get_scopes shows the person, every page of them. */
export async function pluginScopes(access) {
  const codes = [];
  for (let cursor = null, page = 0; page < 100; page++) {
    const got = await callRpc(access.url, access.key, access.token, "okb_get_scopes", "okb", { p_limit: 100, ...(cursor ? { p_cursor: cursor } : {}) });
    if (!got.ok) throw new Error(`Your scopes in OKB could not be listed: ${got.problem}`);
    for (const s of got.body?.items ?? []) if (isPluginScope(s.code) && s.enabled !== false) codes.push(s.code);
    cursor = got.body?.next_cursor ?? null;
    if (!cursor) break;
  }
  return codes.sort();
}

const readHeld = local => { try { const held = JSON.parse(readFileSync(join(local, WORKFLOWS_FILE), "utf8")); return held && typeof held === "object" && !Array.isArray(held) ? held : {}; } catch { return {}; } };

/** Sets the copy's marketplace.json entry for a workflow plugin, or takes it out when entry is null. */
function listWorkflow(local, name, entry) {
  const file = join(local, ".claude-plugin", "marketplace.json");
  if (!existsSync(file)) return;
  const market = JSON.parse(readFileSync(file, "utf8"));
  market.plugins = [...(market.plugins ?? []).filter(p => p.name !== name), ...(entry ? [entry] : [])];
  writeFileSync(file, `${JSON.stringify(market, null, 2)}\n`);
}

/**
 * Puts the newest release of each workflow plugin whose scope, plugins_<workflow>, the person's grants reach into the
 * copy at local: its folder at plugins/<name>, its entry in the copy's marketplace.json, and its scope and release in
 * WORKFLOWS.json. A release the copy holds already is not downloaded again. A release with no MANIFEST, or one whose
 * files do not match it, is passed over for the next older one, and so is one whose plugin.json names another plugin.
 * Each workflow plugin the copy holds whose scope the person no longer reaches is taken out of it. Returns
 * { added, removed, failed, passed }: added as [name, release, scope], removed as [name, scope], failed as
 * [scope, release, problems], and passed as [scope, release, reason], each release whose plugin.json names another plugin.
 */
export async function syncWorkflows(access, local, { remove = folder => removeFolder(folder), scopes = pluginScopes } = {}) {
  const reached = await scopes(access);
  const held = readHeld(local);
  // The plugins the Plugins scope's release lists, which no workflow plugin's scope may replace.
  const fromPlugins = new Set(listedPlugins(local).filter(name => !Object.hasOwn(held, name)));
  const added = [], removed = [], failed = [], passed = [];
  const stage = `${local}.workflows`;
  remove(stage);
  try {
    for (const scope of reached) {
      const listed = await listReleases(access, scope);
      if (!listed.ok) { failed.push([scope, "", [`its releases could not be listed: ${listed.problem}`]]); continue; }
      for (const release of listed.names) {
        const kept = Object.entries(held).find(([, h]) => h?.scope === scope && h?.release === release);
        if (kept && existsSync(join(local, "plugins", kept[0], ".claude-plugin", "plugin.json"))) break;
        const into = join(stage, scope, release);
        const problems = await downloadRelease(access, release, into, scope);
        if (problems.length) {
          remove(into);
          if (!unfinished(problems)) failed.push([scope, release, problems]);
          continue;
        }
        const name = workflowPlugin(readFileSync(join(into, "MANIFEST"), "utf8"));
        // A workflow plugin's scope never replaces one of Big Puffin's own plugins, nor one the Plugins scope lists.
        const refused = OWN_PLUGIN_NAMES.includes(name) ? `it holds ${name}, one of Big Puffin's own plugins, which come only from the Plugins scope`
          : fromPlugins.has(name) ? `it holds ${name}, which the Plugins scope's release already gives`
          : pluginScope(name) !== scope ? `it holds ${name}, and the ${scope} scope keeps only the plugin it is named for` : null;
        if (refused) { remove(into); failed.push([scope, release, [refused]]); continue; }
        // A workflow plugin keeps its own name: a release whose plugin.json names another plugin is passed over.
        const other = misnamed(into, name);
        if (other) { remove(into); passed.push([scope, release, other]); continue; }
        const target = join(local, "plugins", name);
        remove(target);
        mkdirSync(dirname(target), { recursive: true });
        cpSync(join(into, "plugins", name), target, { recursive: true });
        const { description } = JSON.parse(readFileSync(join(target, ".claude-plugin", "plugin.json"), "utf8"));
        listWorkflow(local, name, { name, source: `./plugins/${name}`, description });
        for (const [other, h] of Object.entries(held)) if (h?.scope === scope && other !== name) delete held[other];
        held[name] = { scope, release };
        added.push([name, release, scope]);
        break;
      }
    }
  } finally { remove(stage); }
  for (const [name, h] of Object.entries(held)) {
    if (reached.includes(h?.scope)) continue;
    remove(join(local, "plugins", name));
    listWorkflow(local, name, null);
    delete held[name];
    removed.push([name, h?.scope]);
  }
  if (added.length || removed.length) writeFileSync(join(local, WORKFLOWS_FILE), `${JSON.stringify(held, null, 2)}\n`);
  return { added, removed, failed, passed };
}

const GIT = ["-c", "core.autocrlf=false", "-c", "user.name=okb-sync", "-c", "user.email=okb-sync@localhost"];
const git = (folder, ...args) => spawnSync("git", ["-C", folder, ...GIT, ...args], { encoding: "utf8" });
export const GIT_MISSING = "Git was not found. Install it, open a new terminal, and run this again:\n"
  + "  macOS: brew install git\n  Windows: winget install Git.Git\n  Debian and Ubuntu: sudo apt install git\n";

/** True when the git command runs. */
export const hasGit = () => spawnSync("git", ["--version"], { encoding: "utf8" }).status === 0;

/** Makes local a Git repository if it is not one, and commits any change as "release <RELEASE>".
 * Returns true when it made a commit. Throws with git's words when a git command fails. */
export function commit(local) {
  const must = (...args) => {
    const ran = git(local, ...args);
    if (ran.status !== 0) throw new Error(`git ${args[0]} failed in ${local}: ${`${ran.stdout}${ran.stderr}`.trim()}`);
    return ran.stdout;
  };
  if (!existsSync(join(local, ".git"))) must("init", "-q");
  if (!must("status", "--porcelain").trim()) return false;
  const release = readFileSync(join(local, "RELEASE"), "utf8").trim();
  must("add", "-A");
  must("commit", "-q", "-m", `release ${release}`);
  return true;
}

/** The folder Claude Code clones the marketplace into. */
export const cloneFolder = configDir => join(configDir, "plugins", "marketplaces", MARKETPLACE_NAME);

/** The git source URL of a local folder: file:// and its absolute path, with forward slashes. */
export function sourceUrl(local) {
  const path = resolve(local).split(sep).join("/");
  return `file://${path.startsWith("/") ? "" : "/"}${path}`;
}

/** Sets the bigpuffin marketplace's source to local's git source, in known_marketplaces.json and in
 * extraKnownMarketplaces in settings.json, in place of Big Puffin's public copy. Keeps each entry's other
 * keys and every other entry. Returns true when it wrote a file. Throws when a file is there but is not
 * JSON, and leaves it as it is. */
export function registerSource(configDir, local) {
  const source = { source: "git", url: sourceUrl(local) };
  const same = entry => entry?.source?.source === "git" && entry.source.url === source.url;
  const read = file => {
    if (!existsSync(file)) return {};
    try { return JSON.parse(readFileSync(file, "utf8")); } catch { throw new Error(`${file} is not readable JSON. Fix it, and run this again.`); }
  };
  let wrote = false;
  const knownFile = join(configDir, "plugins", "known_marketplaces.json");
  const known = read(knownFile);
  if (!same(known[MARKETPLACE_NAME]) || known[MARKETPLACE_NAME].installLocation !== cloneFolder(configDir)) {
    // Claude Code refuses an entry without lastUpdated.
    known[MARKETPLACE_NAME] = { lastUpdated: new Date().toISOString(), ...known[MARKETPLACE_NAME], source, installLocation: cloneFolder(configDir) };
    mkdirSync(dirname(knownFile), { recursive: true });
    writeFileSync(knownFile, `${JSON.stringify(known, null, 2)}\n`);
    wrote = true;
  }
  const settingsFile = join(configDir, "settings.json");
  const settings = read(settingsFile);
  const extra = settings.extraKnownMarketplaces ?? {};
  if (!same(extra[MARKETPLACE_NAME])) {
    settings.extraKnownMarketplaces = { ...extra, [MARKETPLACE_NAME]: { ...extra[MARKETPLACE_NAME], source } };
    mkdirSync(configDir, { recursive: true });
    writeFileSync(settingsFile, `${JSON.stringify(settings, null, 2)}\n`);
    wrote = true;
  }
  return wrote;
}

// On Windows, claude may be a .cmd that only a shell runs, and a shell takes one command line.
export const claude = (args, cwd) => process.platform === "win32"
  ? spawnSync(`claude ${args.join(" ")}`, { encoding: "utf8", shell: true, cwd })
  : spawnSync("claude", args, { encoding: "utf8", cwd });

/** True when a claude run found no claude command. */
const noClaude = ran => ran.error?.code === "ENOENT"
  || /is not recognized as an internal or external command/i.test(`${ran.stdout ?? ""}${ran.stderr ?? ""}`);

/** The last line a claude run printed. */
const lastLine = ran => `${ran.stdout ?? ""}${ran.stderr ?? ""}`.trim().split("\n").pop() ?? "";

/** The plugins the copy's marketplace.json lists. */
export function listedPlugins(local) {
  try { return JSON.parse(readFileSync(join(local, ".claude-plugin", "marketplace.json"), "utf8")).plugins.map(p => p.name); }
  catch { return []; }
}

/** Runs `claude plugin update` for each plugin installed from the bigpuffin marketplace, and names each plugin
 * the copy lists that is not installed. Returns { lines, failed, missing }: one line per plugin, the number
 * that failed, and true when there is no claude command. Each plugin's old and new version come from
 * `claude plugin list --json`, before and after, which every Claude Code build gives; some builds have no --json on
 * the update itself. Without a terminal, the update gets -y, which accepts a marketplace's changed install command in
 * place of a prompt nobody answers; a build that does not know -y is asked again without it. */
export function updatePlugins(local, run = claude, interactive = Boolean(process.stdin.isTTY), gone = new Set()) {
  const listed = run(["plugin", "list", "--json"]);
  if (noClaude(listed)) return { lines: [], failed: 0, missing: true };
  let plugins;
  try { plugins = JSON.parse(listed.stdout); } catch {
    return { lines: [`The installed plugins could not be listed. Claude Code said: ${lastLine(listed)}`], failed: 1, missing: false };
  }
  const suffix = `@${MARKETPLACE_NAME}`;
  const key = p => `${p?.id} ${p?.scope} ${p?.projectPath ?? ""}`;
  const done = [];
  let failed = 0;
  const seen = new Set();
  const installed = new Set();
  for (const plugin of Array.isArray(plugins) ? plugins : []) {
    const { id, scope, projectPath } = plugin;
    if (typeof id !== "string" || !id.endsWith(suffix) || seen.has(key(plugin)) || gone.has(id.slice(0, -suffix.length))) continue;
    seen.add(key(plugin));
    installed.add(id.slice(0, -suffix.length));
    const name = id.slice(0, -suffix.length) + (typeof projectPath === "string" ? ` in ${projectPath}` : "");
    // Claude Code finds a project or local install in the folder the update runs in.
    const cwd = typeof projectPath === "string" && existsSync(projectPath) ? projectPath : undefined;
    const update = ["plugin", "update", id, ...(scope ? ["--scope", scope] : [])];
    let ran = run(interactive ? update : [...update, "-y"], cwd);
    if (!interactive && ran.status !== 0 && /unknown option '(-y|--yes)'/.test(`${ran.stdout ?? ""}${ran.stderr ?? ""}`)) ran = run(update, cwd);
    if (ran.error || ran.status !== 0) {
      failed += 1;
      done.push({ plugin, line: `${name}: the update failed. Claude Code said: ${lastLine(ran).replace(/^✘\s*/, "")}` });
    } else done.push({ plugin, name });
  }
  let after = [];
  if (done.some(d => !d.line)) {
    try { after = JSON.parse(run(["plugin", "list", "--json"]).stdout); } catch { after = []; }
  }
  const lines = done.map(({ plugin, name, line }) => {
    if (line) return line;
    const old = plugin.version, now = (Array.isArray(after) ? after : []).find(p => key(p) === key(plugin))?.version;
    if (!now) return `${name}: the update ran, and its version could not be read.`;
    if (old === now) return `${name}: already up to date, at ${now}.`;
    return `${name}: updated from ${old ?? "an unknown version"} to ${now}.`;
  });
  for (const plugin of listedPlugins(local).filter(p => !installed.has(p)))
    lines.push(`${plugin}: in the release, and not installed. Install it with: claude plugin install ${plugin}${suffix}`);
  return { lines, failed, missing: false };
}

/** The copy's line about this computer's Node.js, when it is not the version the plugins need, or null. */
export async function nodeLine(local) {
  const file = join(local, "plugins", "knowledge-base", "cli", "node-version.mjs");
  if (!existsSync(file)) return null;
  try { return (await import(pathToFileURL(file).href)).nodeMismatch() || null; }
  catch { return null; }
}

// The one-time notice for a computer set up when each person's agent also had an upload folder. The knowledge-base
// plugin's old upload_folder setting may still name one, and so may the actor file of each folder an
// earlier `bigpuffin setup` made, in the home folder or a folder in it. That setup also made an `uploads`
// folder inside each folder it made. The agent no longer reads any of them. For each such folder holding a
// file, sync prints once which folder to move the files into. Each folder told about is recorded in the
// knowledge-base plugin's data folder, and is never named again. The folder and its files stay.
export const NOTICE_FILE = "upload-folder-notice.json";

/** The knowledge-base plugin's data folder, where Claude Code keeps the plugin's own files. */
export const dataFolder = configDir => join(configDir, "plugins", "data", `knowledge-base-${MARKETPLACE_NAME}`);

/** Whether the folder holds a file that is not hidden, directly inside it. */
function holdsFiles(folder) {
  try { return readdirSync(folder, { withFileTypes: true }).some(entry => entry.isFile() && !entry.name.startsWith(".")); }
  catch { return false; }
}

/** Each folder in the home folder, and in a folder in it. */
function homeFolders(home) {
  const folders = under => { try { return readdirSync(under, { withFileTypes: true }).filter(e => e.isDirectory() && !e.name.startsWith(".")).map(e => join(under, e.name)); } catch { return []; } };
  return folders(home).flatMap(one => [one, ...folders(one)]);
}

/** The notice's lines, one for each old upload folder holding files that no run has named yet. Records each one named. */
export function uploadFolderNotices(configDir, home = homedir()) {
  const read = file => { try { return JSON.parse(readFileSync(file, "utf8")); } catch { return null; } };
  const options = read(join(configDir, "settings.json"))?.pluginConfigs?.[`knowledge-base@${MARKETPLACE_NAME}`]?.options ?? {};
  // Each old upload folder, with the agent folder its files go into: the setting's first, then each actor file's,
  // then the uploads folder in the agent folder, in each folder holding an actor file, and in each other folder setup made.
  const agentSetting = String(options.agent_folder ?? "").trim();
  const pairs = [[options.upload_folder, agentSetting || "your folder"]];
  const made = homeFolders(home).filter(folder => existsSync(join(folder, ACTOR_FILE)) || madeBySetup(folder, home));
  for (const folder of made) pairs.push([read(join(folder, ACTOR_FILE))?.upload_folder, folder]);
  for (const folder of [...(agentSetting ? [agentSetting] : []), ...made]) pairs.push([join(folder, "uploads"), folder]);
  const record = join(dataFolder(configDir), NOTICE_FILE);
  const told = read(record)?.told;
  const named = Array.isArray(told) ? told : [];
  const lines = [];
  for (const [upload, agentFolder] of pairs) {
    const folder = typeof upload === "string" && upload.trim() ? resolve(upload.trim()) : "";
    if (!folder || named.includes(folder) || !holdsFiles(folder)) continue;
    lines.push(`Your agent no longer reads ${folder}. Move any file you want uploaded into ${agentFolder}.`);
    named.push(folder);
  }
  if (lines.length) {
    mkdirSync(dataFolder(configDir), { recursive: true });
    writeFileSync(record, `${JSON.stringify({ told: named }, null, 1)}\n`);
  }
  return lines;
}

// The agents the assistant replaced for an owner or administrator, as a folder may still name them: the business
// analyst, and the agent it replaced in turn. That older agent is kept as the SHA-256 digest of its "<plugin>:<agent>"
// name, so this file names no other product, and only that one agent matches: a folder set to another plugin's agent of
// the same name stays as it is. OKB_STAND_IN_OLD_ADMIN_AGENT names one more old agent, for the tests.
const OLD_ADMIN_AGENT_DIGEST = "fa2358dde33c0bd41b7d7b014e55cf57e2dc5a07068c3e7cfae0243dae0ac11b";
export const ANALYST_AGENT = "business-analyst:business-analyst";
export const ANALYST_PLUGIN = "business-analyst";
export const isOldAdminAgent = (agent, env = process.env) => typeof agent === "string"
  && (agent === ANALYST_AGENT || createHash("sha256").update(agent).digest("hex") === OLD_ADMIN_AGENT_DIGEST
    || (!!env.OKB_STAND_IN_OLD_ADMIN_AGENT && agent === env.OKB_STAND_IN_OLD_ADMIN_AGENT));

/**
 * Writes the folder mark into the home folder, and each folder in it or in a folder in it, whose actor file names `ref`
 * and that has no mark naming it yet. sync calls it once a signed Big Puffin release has come from `ref`'s Plugins
 * scope, which shows `ref` is a Big Puffin project. A folder signed in before the mark existed gets it so. Returns the
 * folders marked.
 */
export function markFolders(ref, home = homedir()) {
  const marked = [];
  for (const folder of [home, ...homeFolders(home)]) {
    if (readActorFile(folder)?.value?.project_ref !== ref) continue;
    try { if (JSON.parse(readFileSync(join(folder, FOLDER_MARK), "utf8"))?.project_ref === ref) continue; } catch {}
    try { if (writeFolderMark(folder, ref)) marked.push(folder); } catch { /* the folder keeps no mark, and no button */ }
  }
  return marked;
}

/**
 * Moves each folder in the home folder, or in a folder in it, whose .claude/settings.json names the business analyst, or
 * the agent it replaced, to the assistant, keeping every other setting. Installs the assistant plugin when it is not
 * installed. Once no folder names the business analyst and the assistant is installed, uninstalls the business-analyst
 * plugin from each scope it is installed in, since the marketplace no longer lists it. A computer with neither is left as it
 * is, so a second run changes nothing. With `look` false, as a sync with no release runs it, it asks Claude Code nothing
 * unless a folder moved. Returns one line for each folder moved, each uninstall, and each step that failed.
 */
export function moveAnalystFolders(home = homedir(), run = claude, look = true) {
  const lines = [];
  let left = 0;
  for (const folder of [home, ...homeFolders(home)]) {
    const file = join(folder, ".claude", "settings.json");
    let settings;
    try { settings = JSON.parse(readFileSync(file, "utf8")); } catch { continue; }
    if (!settings || typeof settings !== "object" || Array.isArray(settings) || !isOldAdminAgent(settings.agent)) continue;
    try {
      writeFileSync(file, `${JSON.stringify({ ...settings, agent: STAFF_AGENT }, null, 2)}\n`);
      lines.push(`${folder} now works with your assistant, ${STAFF_AGENT}, which does all the business analyst did.`);
    } catch (err) { left += 1; lines.push(`${file} could not be changed to the assistant: ${err?.message ?? err}. The business analyst stays installed.`); }
  }
  if (!look && !lines.length) return lines;
  let installed;
  try { installed = JSON.parse(run(["plugin", "list", "--json"]).stdout); } catch { return lines; }
  installed = Array.isArray(installed) ? installed : [];
  const analyst = `${ANALYST_PLUGIN}@${MARKETPLACE_NAME}`, assistant = `${STAFF_AGENT.split(":")[0]}@${MARKETPLACE_NAME}`;
  const analysts = installed.filter(p => p?.id === analyst);
  if (!lines.length && !analysts.length) return lines;
  if (!installed.some(p => p?.id === assistant)) {
    const ran = run(["plugin", "install", assistant]);
    if (ran.error || ran.status !== 0) {
      lines.push(`${assistant} could not be installed. Claude Code said: ${lastLine(ran)}. Install it with: claude plugin install ${assistant}`);
      return lines;
    }
  }
  if (left) return lines;
  for (const at of analysts) {
    // Claude Code finds a project or local install in the folder the command runs in, so one whose folder is gone stays.
    const project = at.scope === "project" || at.scope === "local";
    if (project && (typeof at.projectPath !== "string" || !existsSync(at.projectPath))) continue;
    const cwd = project ? at.projectPath : undefined;
    const ran = run(["plugin", "uninstall", analyst, ...(at.scope ? ["--scope", at.scope] : [])], cwd);
    if (ran.error || ran.status !== 0) lines.push(`${ANALYST_PLUGIN} could not be uninstalled. Claude Code said: ${lastLine(ran)}. Uninstall it with: claude plugin uninstall ${analyst}`);
    else lines.push(`${ANALYST_PLUGIN} is uninstalled, and your assistant does all it did.`);
  }
  return lines;
}

// okb and bigpuffin are renamed knowledge-base and assistant, and the database operator becomes the assistant's own
// agent. Once the marketplace lists the new names, each sync moves the computer to them, one scope at a time: it installs
// knowledge-base, then assistant, where the old plugins are installed, carries over okb's settings and data folder, points
// each folder's agent at the assistant, and uninstalls the old plugins only once every step they need has worked. A step
// that fails leaves the old plugins installed, is counted, and the next sync tries again. A computer already moved is left
// as it is.
export const RENAMED_PLUGINS = { okb: "knowledge-base", bigpuffin: "assistant" };
export const OLD_STAFF_AGENT = "bigpuffin:database-operator";
export const STAFF_AGENT = "assistant:assistant";

/** The plugins the marketplace.json in folder lists, or [] when it cannot be read. */
export function marketplacePlugins(folder) {
  try { return JSON.parse(readFileSync(join(folder, ".claude-plugin", "marketplace.json"), "utf8")).plugins.map(p => p?.name); }
  catch { return []; }
}

/** True when the marketplace lists every renamed plugin under its new name. */
export const listsNewNames = listed => Object.values(RENAMED_PLUGINS).every(name => listed.includes(name));

/** Each file under folder, as a path relative to it. */
function filesUnder(folder, at = "") {
  return readdirSync(join(folder, at), { withFileTypes: true }).flatMap(entry => {
    const path = at ? join(at, entry.name) : entry.name;
    return entry.isDirectory() ? filesUnder(folder, path) : [path];
  });
}

/**
 * Moves the computer from okb and bigpuffin to knowledge-base and assistant, when `listed`, the plugins the marketplace
 * lists, holds the new names. Returns { lines, failed }: one line for each step it took or that failed, and the number
 * that failed.
 *
 * Each scope an old plugin is installed in is moved on its own: a project or local install whose folder is gone is named
 * and left. In each scope it installs knowledge-base, then assistant when bigpuffin is there, since assistant needs
 * knowledge-base, and lists the plugins again after each install. Before any uninstall it copies okb's pluginConfigs entry
 * to knowledge-base's where that has none, merges okb's data folder into knowledge-base's without overwriting a file, and
 * checks every file of okb's is there. Once assistant and knowledge-base are installed, it rewrites each known folder whose
 * .claude/settings.json agent is the database operator to the assistant, keeping every other setting: the home folder and
 * two levels below it, the folder each plugin's agent_folder setting names, and each project install's folder. A scope's
 * okb is uninstalled only once its new plugins are installed and okb's settings and data are carried over; its bigpuffin,
 * only once every known folder has been rewritten too.
 */
export function moveRenamedPlugins({ home = homedir(), configDir = join(home, ".claude"), listed = [], run = claude } = {}) {
  const lines = [];
  let failed = 0;
  const fail = line => { lines.push(line); failed += 1; };
  if (!listsNewNames(listed)) return { lines, failed };
  const suffix = `@${MARKETPLACE_NAME}`;
  const KB = `${RENAMED_PLUGINS.okb}${suffix}`, ASSISTANT = `${RENAMED_PLUGINS.bigpuffin}${suffix}`;
  const said = ran => lastLine(ran).replace(/^✘\s*/, "");
  const list = () => { try { const all = JSON.parse(run(["plugin", "list", "--json"]).stdout); return Array.isArray(all) ? all : null; } catch { return null; } };
  let installed = list();
  if (!installed) {
    fail(`The installed plugins could not be listed, so okb and bigpuffin stay under their old names. Run bigpuffin sync again.`);
    return { lines, failed };
  }
  const key = p => `${p.scope ?? ""} ${p.projectPath ?? ""}`;
  const isOld = p => typeof p?.id === "string" && p.id.endsWith(suffix) && Object.hasOwn(RENAMED_PLUGINS, p.id.slice(0, -suffix.length));
  const has = (id, at) => installed.some(p => p?.id === id && key(p) === key(at));
  const where = at => typeof at.projectPath === "string" ? ` in ${at.projectPath}` : "";
  // The old plugins of a scope, okb first, as "okb and bigpuffin stay" or "okb stays".
  const olds = at => ["okb", "bigpuffin"].filter(name => at.old.has(name));
  const stay = (at, them = "they are", it = "it is") => `${olds(at).join(" and ")} stay${olds(at).length === 1 ? "s" : ""}${them ? ` as ${olds(at).length === 1 ? it : them}` : ""}`;
  // Each scope an old plugin is installed in, with the old plugins there.
  const scopes = new Map();
  for (const plugin of installed.filter(isOld)) {
    const at = scopes.get(key(plugin)) ?? { scope: plugin.scope, projectPath: plugin.projectPath, old: new Set() };
    at.old.add(plugin.id.slice(0, -suffix.length));
    scopes.set(key(plugin), at);
  }
  const ready = [];
  for (const at of scopes.values()) {
    const project = at.scope === "project" || at.scope === "local";
    // Claude Code finds a project or local install in the folder the command runs in, so one whose folder is gone stays.
    if (project && (typeof at.projectPath !== "string" || !existsSync(at.projectPath))) {
      lines.push(`${stay(at, "")} installed for ${at.projectPath ?? "a project"}, whose folder is gone. Uninstall ${olds(at).length === 1 ? "it" : "them"} there with claude plugin uninstall, if you still need that project.`);
      continue;
    }
    const cwd = project ? at.projectPath : undefined;
    const needed = [KB, ...(at.old.has("bigpuffin") ? [ASSISTANT] : [])];
    let complete = true;
    for (const id of needed) {
      if (has(id, at)) continue;
      const ran = run(["plugin", "install", id, ...(at.scope ? ["--scope", at.scope] : [])], cwd);
      installed = list() ?? installed;
      const name = id.slice(0, -suffix.length);
      if (ran.error || ran.status !== 0 || !has(id, at)) {
        fail(`${name}${where(at)} could not be installed, so ${stay(at)}. Claude Code said: ${said(ran)}`);
        complete = false;
        break;
      }
      lines.push(`${name} is installed${where(at)}, in place of ${name === "knowledge-base" ? "okb" : "bigpuffin"}.`);
    }
    if (complete) ready.push({ ...at, cwd });
  }
  if (!ready.length) return { lines, failed };

  // okb's settings and data folder, under the new name, where Claude Code's own rename has not put them.
  let okbCarried = true;
  if (ready.some(at => at.old.has("okb"))) {
    const settingsFile = join(configDir, "settings.json");
    let settings = null;
    try { settings = JSON.parse(readFileSync(settingsFile, "utf8")); } catch { settings = null; }
    const configs = settings && typeof settings === "object" && !Array.isArray(settings) ? settings.pluginConfigs : null;
    if (configs && typeof configs === "object" && configs[`okb${suffix}`] !== undefined && configs[KB] === undefined) {
      configs[KB] = structuredClone(configs[`okb${suffix}`]);
      try { writeFileSync(settingsFile, `${JSON.stringify(settings, null, 2)}\n`); lines.push("knowledge-base has okb's settings."); }
      catch (err) { okbCarried = false; fail(`okb's settings could not be copied to knowledge-base in ${settingsFile}: ${err?.message ?? err}. okb stays installed.`); }
    }
    const source = join(configDir, "plugins", "data", `okb-${MARKETPLACE_NAME}`), target = join(configDir, "plugins", "data", `${RENAMED_PLUGINS.okb}-${MARKETPLACE_NAME}`);
    if (existsSync(source)) {
      try {
        const files = filesUnder(source);
        const missing = existsSync(target) ? files.filter(path => !existsSync(join(target, path))) : files;
        // A merge: a file knowledge-base already has is kept, and each one it lacks is copied.
        for (const path of missing) cpSync(join(source, path), join(target, path), { force: false, errorOnExist: false });
        const left = files.filter(path => !existsSync(join(target, path)));
        if (left.length) throw new Error(`${left.length} of its files are not in ${target}`);
        if (missing.length) lines.push("knowledge-base has okb's data folder.");
      } catch (err) { okbCarried = false; fail(`okb's data folder could not be copied to ${target}: ${err?.message ?? err}. okb stays installed.`); }
    }
  }

  // Each known folder set to the database operator works with the assistant, once the assistant and knowledge-base are
  // installed in some scope.
  let foldersMoved = true;
  if (installed.some(p => p?.id === ASSISTANT) && installed.some(p => p?.id === KB)) {
    let settings = null;
    try { settings = JSON.parse(readFileSync(join(configDir, "settings.json"), "utf8")); } catch { settings = null; }
    const named = [`okb${suffix}`, KB].map(id => settings?.pluginConfigs?.[id]?.options?.agent_folder).filter(f => typeof f === "string" && f.trim());
    const projects = installed.map(p => p?.projectPath).filter(f => typeof f === "string");
    const folders = [...new Set([home, ...homeFolders(home), ...named, ...projects].map(f => resolve(f.trim())))];
    for (const folder of folders) {
      const file = join(folder, ".claude", "settings.json");
      let folderSettings;
      try { folderSettings = JSON.parse(readFileSync(file, "utf8")); } catch { continue; }
      if (!folderSettings || typeof folderSettings !== "object" || Array.isArray(folderSettings) || folderSettings.agent !== OLD_STAFF_AGENT) continue;
      try {
        writeFileSync(file, `${JSON.stringify({ ...folderSettings, agent: STAFF_AGENT }, null, 2)}\n`);
        lines.push(`${folder} now works with your assistant, ${STAFF_AGENT}.`);
      } catch (err) { foldersMoved = false; fail(`${file} could not be changed to the assistant: ${err?.message ?? err}. bigpuffin stays installed.`); }
    }
  } else foldersMoved = !ready.some(at => at.old.has("bigpuffin"));

  for (const at of ready) {
    for (const from of ["bigpuffin", "okb"]) {
      if (!at.old.has(from) || (from === "okb" ? !okbCarried : !foldersMoved)) continue;
      // okb goes only once nothing left in this scope needs it.
      if (from === "okb" && at.old.has("bigpuffin") && !foldersMoved) continue;
      const id = `${from}${suffix}`, to = RENAMED_PLUGINS[from];
      const ran = run(["plugin", "uninstall", id, ...(at.scope ? ["--scope", at.scope] : [])], at.cwd);
      if (ran.error || ran.status !== 0) fail(`${from}${where(at)} could not be uninstalled. Claude Code said: ${said(ran)}. Uninstall it with: claude plugin uninstall ${id}`);
      else lines.push(`${from}${where(at)} is uninstalled, and ${to} does all it did.`);
    }
  }
  return { lines, failed };
}

/** The notes in folder's NOTES.md, as [{ release, lines }], or [] when it has none. A workflow plugin's release holds
 * its NOTES.md in its own folder, plugins/<name>. */
export function releaseNotes(folder, release) {
  let text;
  try { text = readFileSync(join(folder, "NOTES.md"), "utf8"); } catch { return []; }
  const lines = text.split(/\r?\n/).map(line => line.replace(/^\s*[-*]\s+/, "").trim()).filter(Boolean);
  return lines.length ? [{ release, lines }] : [];
}

/** The file beside the copy that holds the last run's result, which the knowledge-base plugin's plugin-updates hook reads. */
export const resultFile = local => `${local}.sync.json`;

/** Writes the run's result beside the copy: when it started and ended, its exit code, the release it started from and
 * the one it ended at or stopped on, the notes of each release it installed, and the line that says what stopped it,
 * with any command printed under it. */
export function writeSyncResult(local, { started, code, from, release, notes = [], lines = [], ended = new Date().toISOString() }) {
  // The line that says what stopped the run: the last one printed, passing over a command and "Then run bigpuffin sync
  // again.", with each command printed under it.
  const all = lines.map(String);
  let at = all.length - 1;
  while (at >= 0 && (!all[at].trim() || /^\s/.test(all[at]) || /^Then run bigpuffin sync again\.$/.test(all[at]))) at--;
  let last = at >= 0 ? all[at] : "";
  for (let i = at + 1; at >= 0 && i < all.length && /^\s+\S/.test(all[i]); i++) last += ` ${all[i].trim()}`;
  writeFileSync(resultFile(local), `${JSON.stringify({ started, ended, code, from, release, notes, last }, null, 2)}\n`);
}

/**
 * The whole of bigpuffin sync. `say` prints a line. `run` runs a claude command, `open` opens the sign-in.
 * Returns the exit code: 0 when every step worked or no release is there yet, 1 when a step failed. Once the copy is
 * known, the run's result is written beside it, `<local>.sync.json`, for the knowledge-base plugin's plugin-updates hook.
 */
export async function runSync(argv, { say = line => process.stdout.write(`${line}\n`), ...options } = {}) {
  const started = new Date().toISOString();
  const printed = [];
  const state = { local: null, from: "", release: "", notes: [] };
  const record = code => {
    // A run the lock stopped changed nothing: the run holding the lock writes its own result.
    if (state.locked) return;
    if (!state.local || !existsSync(dirname(state.local))) return;
    try { writeSyncResult(state.local, { started, code, from: state.from, release: state.release || state.from, notes: state.notes, lines: printed }); }
    catch { /* the hook then tells nothing of this run */ }
  };
  let code;
  try { code = await syncSteps(argv, { ...options, say: line => { printed.push(...String(line).split("\n")); say(line); } }, state); }
  catch (err) { printed.push(...String(err instanceof Error ? err.message : err).split("\n")); record(1); throw err; }
  record(code);
  return code;
}

async function syncSteps(argv, { cwd = process.cwd(), home = homedir(), say, run = claude, open = openAccess,
  configDir = process.env.CLAUDE_CONFIG_DIR || join(home, ".claude") }, state) {
  let options;
  try { options = parseSync(argv); } catch (err) { say(err.message); return 1; }
  const known = local => { state.local = local; try { state.from = readFileSync(join(local, "RELEASE"), "utf8").trim(); } catch { state.from = ""; } };
  if (options.project !== undefined) known(localCopy(options.project, options.into, home));
  if (!hasGit()) { say(GIT_MISSING.trimEnd()); return 1; }
  const session = await open({ project: options.project, email: options.email, cwd, home });
  if (!session.ok) { say(`${session.problem}\nThen run bigpuffin sync again.`); return 1; }
  const local = localCopy(session.ref, options.into, home);
  known(local);
  let synced;
  try { takeLock(local); synced = await sync(session.access, local); }
  catch (err) {
    if (!(err instanceof StuckFolder || err instanceof SyncRunning || err instanceof InsideCopy) && !/^The releases in OKB could not be listed/.test(err?.message)) throw err;
    if (err instanceof SyncRunning) state.locked = true;
    if (err.release) state.release = err.release;
    say(`${err.message}${err instanceof SyncRunning || err instanceof InsideCopy ? "" : "\nThen run bigpuffin sync again."}`);
    return 1;
  }
  const { from, to, failed, warning } = synced;
  state.release = to || from;
  if (to) state.notes.push(...releaseNotes(local, to));
  if (warning) say(`The copy is updated, but its earlier version stays behind. ${warning}`);
  for (const [name, problems] of failed) say(`Release ${name} is incomplete in OKB, and was passed over:\n${problems.map(p => `  ${p}`).join("\n")}`);
  if (!to && !from && failed.length) {
    say("No release in OKB's Plugins scope has all its files in place. Ask Big Puffin to publish again, with the support skill.");
    return 1;
  }
  if (!to && !from) {
    say(`OKB's Plugins scope shows ${session.email} no release yet, so your plugins stay as installed from Big Puffin's public marketplace. If Big Puffin has published your business's plugins, ask your administrator for read in the Plugins scope.`);
    // With no release, a folder still set to the business analyst moves to the assistant all the same.
    for (const line of moveAnalystFolders(home, run, false)) say(line);
    const moved = moveRenamedPlugins({ home, configDir, listed: marketplacePlugins(cloneFolder(configDir)), run });
    for (const line of moved.lines) say(line);
    return moved.failed ? 1 : 0;
  }
  say(to ? `Your copy in ${local} is now release ${to}${from ? `, from ${from}` : ""}.` : `Your copy in ${local} is up to date, at release ${from}.`);
  // The project holds Big Puffin's signed releases, so each folder signed in to it is Big Puffin's.
  markFolders(session.ref, home);
  // Each workflow plugin whose own scope the person's grants reach.
  let workflows = { added: [], removed: [], failed: [], passed: [] };
  try { workflows = await syncWorkflows(session.access, local); }
  catch (err) { say(`${err instanceof Error ? err.message : err}\nYour workflow plugins stay as they are.`); }
  for (const [scope, release, problems] of workflows.failed)
    say(`Release ${release ? `${release} ` : ""}in the ${scope} scope is incomplete, and was passed over:\n${problems.map(p => `  ${p}`).join("\n")}`);
  for (const [scope, release, reason] of workflows.passed)
    say(`Release ${release} in the ${scope} scope is passed over: ${reason}. Nothing from it is installed.`);
  for (const [name, release, scope] of workflows.added) {
    say(`Your copy holds ${name} from release ${release}, in the ${scope} scope.`);
    state.notes.push(...releaseNotes(join(local, "plugins", name), release));
  }
  for (const [name, scope] of workflows.removed)
    say(`${name}: your grants no longer reach the ${scope} scope, so it is gone from your copy. Remove it with: claude plugin uninstall ${name}@${MARKETPLACE_NAME}`);
  try {
    commit(local);
    registerSource(configDir, local);
  } catch (err) { say(err instanceof Error ? err.message : String(err)); return 1; }
  say(`Claude Code's ${MARKETPLACE_NAME} marketplace is your copy, at ${sourceUrl(local)}.`);
  // The marketplace update runs on every run that reaches a copy, so a run after a failed one still refreshes it.
  const update = run(["plugin", "marketplace", "update", MARKETPLACE_NAME]);
  if (noClaude(update)) { say("The claude command was not found. Open a new terminal, and run bigpuffin sync again."); return 1; }
  say(lastLine(update));
  if (update.status !== 0) return 1;
  // A plugin under its old name is no longer in a marketplace that lists the new names, and has no update. The update
  // runs first, so a plugin that needed okb, such as business-analyst, needs knowledge-base before okb goes.
  const renamed = listsNewNames(listedPlugins(local)) ? Object.keys(RENAMED_PLUGINS) : [];
  // The business-analyst plugin is no longer in the marketplace, so it has no update: moveAnalystFolders uninstalls it.
  const plugins = updatePlugins(local, run, undefined, new Set([...workflows.removed.map(([name]) => name), ...renamed, ANALYST_PLUGIN]));
  if (plugins.missing) { say("The claude command was not found. Open a new terminal, and run bigpuffin sync again."); return 1; }
  const moved = moveRenamedPlugins({ home, configDir, listed: listedPlugins(local), run });
  // A new name the move installs, or tried to, is not named as missing from the release's installs.
  const moving = moved.lines.length ? Object.values(RENAMED_PLUGINS) : [];
  for (const line of plugins.lines) if (!moving.some(name => line.startsWith(`${name}: in the release, and not installed.`))) say(line);
  for (const line of moved.lines) say(line);
  if (plugins.lines.length || moved.lines.length) say("Start a new Code session to use the new versions.");
  for (const line of uploadFolderNotices(configDir, home)) say(line);
  for (const line of moveAnalystFolders(home, run)) say(line);
  const mismatch = await nodeLine(local);
  if (mismatch) say(mismatch);
  if (synced.steppedOut) say(backInto(local));
  return plugins.failed || moved.failed ? 1 : 0;
}
