// The Supabase Auth user's tools: `whoami`, `rpc`, `call_function`, `system` and `connect`, which reach Big Puffin's system
// connectors through its connector, and `master_load`, which starts a load of a master list there (system.mjs), `invite_person`, which calls the okb-invite
// hosted function, `upload_file`, `list_files`, `download_file` and `read_file`, under that user's own rights; `update_plugins`, which runs bigpuffin sync
// as that user; `embed_files`, which runs bigpuffin embed as that user; `check_plugins`, which compares the plugins installed from the bigpuffin marketplace with
// the newest release in the Plugins scope, with cli/releases.mjs, changes nothing, and gives what the
// session's folder holds, as session-folder.mjs reads it; and `copy_to_agent_folder`, which copies a file
// into the agent folder: the knowledge-base plugin's agent-tools hook keeps the agents' copies to the folders added to
// their session. The MCP server and the knowledge-base plugin's terminal command both make them with createTools, from
// the same settings. upload_file then makes the uploaded file's vectors on this computer, and a file-search call's
// question is turned into its vector here, with gte-small, as embedding.mjs loads it, once it is on this computer.
import { lstatSync, readFileSync, realpathSync } from "node:fs";
import { execFile } from "node:child_process";
import { homedir, tmpdir } from "node:os";
import { isAbsolute, join } from "node:path";
import { fileURLToPath } from "node:url";
import { READ_LIMIT, readAgentFile } from "./read.mjs";
import { createHash } from "node:crypto";
import { agentFiles, agentJson, callFunction, callRpc, currentUser, downloadObject, listObjects, placeAt, sessionAccess, signInLevel, uploadObject, uploadSource, writeAgentFile, PROJECT_REF, ROW_LIMIT } from "./session.mjs";
import { sessionFolderStatus } from "./session-folder.mjs";
import { posixQuote, powershellQuote, shellQuote } from "./shell-quote.mjs";
import { CONNECT_TOOL, callSystem, MASTER_LOAD_TOOL, openConnect, startMasterLoad, SYSTEM_TOOL } from "./system.mjs";
import { embeddingReady, ensureModel, ensureRuntime, loadModel } from "./embedding.mjs";

// The marketplace every client's plugins are installed from, as cli/releases.mjs names it.
const MARKETPLACE_NAME = "bigpuffin";
// check_plugins reads the releases with the knowledge-base plugin's cli/releases.mjs, loaded when it runs, so the other tools
// need nothing outside this folder.
const RELEASES = new URL("../../cli/releases.mjs", import.meta.url);
// upload_file makes the file's vectors with the bigpuffin command's own embed code, loaded when it runs.
const EMBED = new URL("../../cli/embed.mjs", import.meta.url);

const SIGN_IN = fileURLToPath(new URL("../sign-in.mjs", import.meta.url));
const OKB_COMMAND = fileURLToPath(new URL("../../cli/bigpuffin.mjs", import.meta.url));
// The agent folder with links and a trailing slash resolved, so two plugins' settings can be compared.
const folderPath = folder => { if (!folder) return null; try { return realpathSync.native(folder); } catch { return null; } };
// The largest file copy_to_agent_folder copies.
const MAX_COPY_BYTES = 50 * 1024 * 1024;


// Big Puffin's public marketplace, which the install one-liners in its README take.
export const PUBLIC_MARKETPLACE = "Big-Puffin-Tech/bigpuffin-marketplace";
const RAW = `https://raw.githubusercontent.com/${PUBLIC_MARKETPLACE}/main/install`;
// The SHA-256 of install/install.sh and install/install.ps1, which each install command checks before it runs the script.
// scripts/pin-install.mjs writes them.
const INSTALL_SH_SHA256 = "b23cfe6bce4a3e79d01c3dfe33c90250533fa4d1a68cfe64d514ff18b88d71eb";
const INSTALL_PS1_SHA256 = "d4e9688df26ae3f4dfac51bc03fa7684bb83b51fd66e49c515fa203d12a2159d";

/** The agent an invited person's folder works with: the business analyst for an administrator, and otherwise none named,
 * so bigpuffin setup gives the assistant. */
export const agentFor = template => template === "administrator" ? "business-analyst:business-analyst" : null;

/**
 * The commands a person runs to set up their folder and sign in, with the project's address and publishable key, which is
 * public: command, with Big Puffin installed, and the README's install one-liners for macOS, Linux and Windows when it is not,
 * each checking the install script's SHA-256 before it runs it.
 * With a code, --join makes the sign-in ask for it and a password they choose. With an agent, --agent names it.
 * Each value is quoted for the shell the line is pasted into: sh for command and the macOS and Linux lines, PowerShell for
 * the Windows one.
 */
export function personCommands(url, key, email, join, agent = null) {
  const optionsFor = q => `--email ${q(email)} --url ${q(url)} --key ${q(key)}${join ? " --join" : ""}${agent ? ` --agent ${q(agent)}` : ""}`;
  const options = optionsFor(posixQuote);
  return {
    command: `node ~/.claude/plugins/marketplaces/${MARKETPLACE_NAME}/plugins/knowledge-base/cli/bigpuffin.mjs setup ${options}`,
    install_command: `cd ~ && curl -fsSLO ${RAW}/install.sh && echo "${INSTALL_SH_SHA256}  install.sh" | shasum -a 256 -c && bash install.sh ${PUBLIC_MARKETPLACE} ${options}`,
    // Ubuntu and Debian don't come with curl, so the Linux line installs it first.
    install_command_linux: `sudo apt install -y curl && cd ~ && curl -fsSLO ${RAW}/install.sh && echo "${INSTALL_SH_SHA256}  install.sh" | shasum -a 256 -c && bash install.sh ${PUBLIC_MARKETPLACE} ${options}`,
    install_command_windows: `cd ~; Invoke-WebRequest -UseBasicParsing ${RAW}/install.ps1 -OutFile install.ps1; if ((Get-FileHash install.ps1 -Algorithm SHA256).Hash -eq '${INSTALL_PS1_SHA256}') { powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 ${PUBLIC_MARKETPLACE} ${optionsFor(powershellQuote)} } else { Write-Error 'install.ps1 does not match its checksum, and was not run.' }`,
  };
}

/** The command that signs the person in again, with the sign-in script's path and, for a saved sign-in, its project and
 * email, each quoted for the platform's shell. */
export const signInCommand = (script, saved = null, platform = process.platform) => {
  const q = shellQuote(platform);
  return ["node", q(script), ...(saved ? ["--project", q(saved.ref), "--email", q(saved.email)] : [])].join(" ");
};

export const TOOLS = [
  {
    name: "whoami",
    description: "The Supabase Auth user this agent is signed in as: its id and email address, the project's reference as projectRef, the agent folder, as set and as agentFolderPath, resolved, the files directly inside it, as agentFiles, the newest 50 names, newest first, with agentFileCount, how many there are, the schema rpc uses when a call names none, as defaultSchema, and secondFactor, true when the sign-in gave a code from an authenticator app. upload_file reads a file directly inside the agent folder, rpc reads and writes JSON there, and download_file writes there.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "rpc",
    description: `Call one database function through Supabase's REST API, as the signed-in user. Returns at most ${ROW_LIMIT} rows.`,
    inputSchema: {
      type: "object",
      properties: {
        function: { type: "string", description: "The function's name." },
        schema: { type: "string", description: "The exposed schema it is in. Omit for the default schema whoami shows." },
        args: { type: "object", description: "Named arguments.", additionalProperties: true },
        file_args: {
          type: "object",
          description: "JSON from files, placed into args before the call. Each key is a JSON pointer into args, such as /p_request/payload, and each value the full path of a JSON file directly inside the agent folder whoami shows. The empty pointer takes the whole of args from the file.",
          additionalProperties: { type: "string" },
        },
        result_file: { type: "string", description: "The full path of a new file directly inside the agent folder, which the result is written to as JSON. A file already there is never replaced. The reply then says where the result went, not what it is." },
      },
      required: ["function"],
      additionalProperties: false,
    },
  },
  {
    name: "call_function",
    description: "Call one of the project's hosted functions (Supabase Edge Functions) with a JSON body, as the signed-in user. The function decides what the user may do.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "The hosted function's name." },
        body: { type: "object", description: "The JSON body to send. Omit to send an empty object.", additionalProperties: true },
        result_file: { type: "string", description: "The full path of a new file directly inside the agent folder, which the reply is written to as JSON. A file already there is never replaced. The reply then says where the result went, not what it is." },
      },
      required: ["name"],
      additionalProperties: false,
    },
  },
  {
    name: "invite_person",
    description: "Add one person to the business's OKB in one call, as the signed-in administrator, through the okb-invite hosted function: it makes their actor, named \"<name> (Big Puffin)\" for the bigpuffin template, and a one-time invitation code for their email, valid for 7 days, or reuses the sign-in they already have; gives the access template's grants, or a workflow role's grants from its access.json with the basic template's; saves the access record in the Administration scope; and, for Big Puffin, completes setup's open \"Add Big Puffin\" tasks. It sends no email. Give template, or workflow and role. Only an administrator's call goes on. Returns the person's name, email, actor_id, sign_in (code or existing), the code and code_expires_at for code, the grants given by scope name, access_record_id, completed_tasks, and the person's commands: command, the one line they run when Big Puffin is installed, and install_command, install_command_linux and install_command_windows, the install one-liners for macOS, Ubuntu or Debian, and Windows when it is not; never a password or a link to sign in.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "The person's name, as the business calls them, such as Sam Lee, or Support for Big Puffin's staff." },
        email: { type: "string", description: "The person's work email address." },
        template: { type: "string", description: "An access template's code, such as basic or bigpuffin, as okb_get_access_templates lists them. Omit for a workflow role." },
        workflow: { type: "string", description: "A workflow plugin's name, such as orders, for a role in it. Give role with it." },
        role: { type: "string", description: "One role in the workflow's access.json, such as adviser." },
      },
      required: ["name", "email"],
      additionalProperties: false,
    },
  },
  {
    name: "upload_file",
    description: "Upload one local file, up to 6 MB, from this agent's agent folder into a Supabase Storage bucket, as the signed-in user. The project's storage policies decide where it may go. In a bucket file search indexes, it then waits up to 2 minutes for the file's text to be taken, and makes its parts' vectors on this computer for up to a minute more, once the gte-small model is here; bigpuffin embed makes the rest. search says how that went: the file is found by its words once its text is taken, and by its meaning once its vectors are made.",
    inputSchema: {
      type: "object",
      properties: {
        bucket: { type: "string", description: "The bucket's name." },
        path: { type: "string", description: "Where the file goes inside the bucket, such as name.pdf or a folder like reports/name.pdf. The project's policies decide which buckets the signed-in user may write to; in buckets set up by the storage-access skill, that is the user's permission in the bucket's scope, whatever the path." },
        file: { type: "string", description: "The file's full path, directly inside the agent folder whoami shows, not in a folder within it. A hidden file or a link is refused." },
        content_type: { type: "string", description: "The file's type. Omit to take it from the file's extension." },
        overwrite: { type: "boolean", description: "Replace a file already at that path. Off unless asked for." },
      },
      required: ["bucket", "path", "file"],
      additionalProperties: false,
    },
  },
  {
    name: "read_file",
    description: "Read one file inside the agent folder whoami shows, directly inside it or in a folder within it: text, a notebook, an image, a PDF, a Word document, spreadsheet or slide deck, a recording, or a video. Text comes back as text, up to 2,000 lines a call; an image as an image; a PDF as its pages' text, up to 20 pages a call; Office files as their text; a recording as a timed transcript; a video as frames and the speech at their times. Files up to 50 MB; videos up to 5 minutes. Given a folder, or the agent folder itself, it lists the files and folders in it. Hidden files and folders, and links, are not read.",
    inputSchema: {
      type: "object",
      properties: {
        file: { type: "string", description: "The full path of a file or folder inside the agent folder whoami shows, at any depth." },
        pages: { type: "string", description: "For a PDF, the pages to read, such as 3 or 1-5; at most 20. Omit for the first 20." },
        offset: { type: "integer", minimum: 1, description: "The line to start from, for text longer than one call returns. Omit to start at line 1." },
        limit: { type: "integer", minimum: 1, description: "The most lines to return. Omit for 2,000." },
        from: { type: "integer", minimum: 1, description: "The character of line offset to start from, for a line longer than one call returns. Omit to start at its first character." },
      },
      required: ["file"],
      additionalProperties: false,
    },
    _meta: { "anthropic/maxResultSizeChars": 200000 },
  },
  {
    name: "list_files",
    description: `List the files in one folder of a Supabase Storage bucket that the signed-in user may see. Returns at most ${ROW_LIMIT} entries.`,
    inputSchema: {
      type: "object",
      properties: {
        bucket: { type: "string", description: "The bucket's name." },
        prefix: { type: "string", description: "The folder inside the bucket. Omit for the top." },
      },
      required: ["bucket"],
      additionalProperties: false,
    },
  },
  {
    name: "download_file",
    description: "Download one file, up to 50 MB, from a Supabase Storage bucket into a new file directly inside the agent folder whoami shows, as the signed-in user. The project's storage policies decide what the user may download. Returns the file's full path, its size, its type and its SHA-256.",
    inputSchema: {
      type: "object",
      properties: {
        bucket: { type: "string", description: "The bucket's name." },
        path: { type: "string", description: "The file's path inside the bucket, such as name.pdf or reports/name.pdf." },
        file: { type: "string", description: "The full path of a new file directly inside the agent folder, which the download is written to. A file already there is never replaced." },
      },
      required: ["bucket", "path", "file"],
      additionalProperties: false,
    },
  },
  {
    name: "update_plugins",
    description: "Update this computer's plugins from the business's own OKB, only when the person asks to update. It runs bigpuffin sync signed in as the person: it downloads the newest release from the Plugins scope, checks every file against the release's MANIFEST, passes over a release that fails for the next older one, keeps the release as a Git copy, registers it in Claude Code as the bigpuffin marketplace, and runs claude plugin update for each plugin installed from it. Returns what bigpuffin sync printed: the release the copy is at, each plugin's old and new version, and each plugin of the release not installed. The new versions take effect in the next Code session.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "embed_files",
    description: "Make file search's vectors on this computer, for the parts of the business's files waiting for one in the scopes where the person may open files and add or change them, only after the person's yes. It runs bigpuffin embed signed in as the person: the first run downloads the gte-small model and the packages that run it, about 165 MB, once; then it claims 50 parts at a time, makes each one's vector, and keeps it in OKB. It stops when nothing waits, or after 10 minutes. Returns what bigpuffin embed printed: how many vectors it made, of parts, sentences and entities, and how many still wait, for them or for someone who may change files where they only read. Until a part has its vector, search finds it by its words.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "check_plugins",
    description: "Compare the plugins installed on this computer from the bigpuffin marketplace with the newest release in the business's Plugins scope in OKB, signed in as the person. It reads the newest release with a MANIFEST that carries Big Puffin's signature and whose plugin.json files match it, and changes nothing in OKB or on the computer. Returns the release, and behind: each installed plugin whose version is lower than the release's, with both versions. With behind empty, or no release in the scope, the reply says nothing about plugins. Also returns sessionFolder, the session's folder: its full path, hasActorFile, hasAgentSetting and agent, madeBySetup, isAgentFolder and connected. A disconnected folder setup made also gives earlier: the agent, the email and the project its earlier sessions had, and reconnect: the command that connects it again. uploadProblems holds the last lines of the folder's sessions/upload-problems.log written since its last upload.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "copy_to_agent_folder",
    description: "Copy a file from a folder added to this session into the agent folder, as a new file, for an upload or a tool that works on the agent folder's files. The knowledge-base plugin's hook allows the agents only a file in a folder added to the session when it started. The source is a file, not a link or a folder, of 50 MB at most. The new file is directly inside the agent folder; nothing is replaced. Returns the new file's path, size and SHA-256.",
    inputSchema: {
      type: "object",
      properties: {
        source_file: { type: "string", description: "The file to copy, as a full path in a folder added to the session." },
        new_file: { type: "string", description: "The new file, as a full path directly inside the agent folder." },
      },
      required: ["source_file", "new_file"],
      additionalProperties: false,
    },
  },
  SYSTEM_TOOL,
  CONNECT_TOOL,
  MASTER_LOAD_TOOL,
];

/** The plugins installed from the bigpuffin marketplace, as { name: version }, from installed_plugins.json in the
 * Claude config folder. A plugin installed at more than one scope gives its user scope's version. Null where the
 * file cannot be read. */
export function installedPlugins(configDir = process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude")) {
  let plugins;
  try { plugins = JSON.parse(readFileSync(join(configDir, "plugins", "installed_plugins.json"), "utf8"))?.plugins ?? {}; } catch { return null; }
  const installed = {};
  for (const [id, entries] of Object.entries(plugins)) {
    const [name, marketplace] = id.split("@");
    if (marketplace !== MARKETPLACE_NAME || !Array.isArray(entries) || !entries.length) continue;
    const entry = entries.find(e => e?.scope === "user") ?? entries[0];
    if (typeof entry?.version === "string") installed[name] = entry.version;
  }
  return installed;
}

/** -1, 0 or 1 as version a is lower than, the same as, or higher than b, by each dotted number in turn. */
export function compareVersions(a, b) {
  const one = String(a).split(/[.+-]/).map(Number), other = String(b).split(/[.+-]/).map(Number);
  for (let i = 0; i < Math.max(one.length, other.length); i++) {
    const x = Number.isFinite(one[i]) ? one[i] : 0, y = Number.isFinite(other[i]) ? other[i] : 0;
    if (x !== y) return x < y ? -1 : 1;
  }
  return 0;
}

/**
 * The plain values of a result written to a file, so the agent can report it without reading it.
 * Each object gives its strings, numbers, booleans and nulls, down to four objects deep. Each list
 * gives its length, and an object deeper than that gives how many fields it has. A string over 200
 * characters is left out.
 */
function summarise(body, depth = 0) {
  const plain = value => value === null || ["string", "number", "boolean"].includes(typeof value);
  if (plain(body)) return body;
  if (Array.isArray(body)) return { items: body.length };
  if (depth >= 4) return { fields: Object.keys(body).length };
  return Object.fromEntries(Object.entries(body)
    .filter(([, value]) => !(typeof value === "string" && value.length > 200))
    .map(([key, value]) => [key, summarise(value, depth + 1)]));
}

const asContent = payload => ({ content: [{ type: "text", text: JSON.stringify(payload, null, 2) }] });

/**
 * The tools for one Auth user of one project: `ref`, `email`, the agent folder, whisper.cpp's settings,
 * the session's folder and the agent folders the settings name, for check_plugins, and the Claude config
 * folder. Returns the tools' list and `callTool`, which answers as MCP content.
 */
export function createTools({ ref, email, agentFolder = null, defaultSchema = null, whisperSettings = {}, sessionFolder = null, agentFolders = [],
  configDir = process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude") }) {
  /** One argument, quoted for the user's shell. */
  const quote = shellQuote();
  const signedOut = (why, saved) =>
    `${why} The user signs in at a terminal with: ${signInCommand(SIGN_IN, saved ? { ref, email } : null)}. Never ask for the password in chat.`;

  let cached = null;
  let refreshing = null;

  /** A current access token, refreshed a minute before it expires. Concurrent calls share one refresh. */
  async function access() {
    if (cached && cached.expiresAt - 60_000 > Date.now()) return { ok: true, ...cached };
    refreshing ??= refresh().finally(() => { refreshing = null; });
    return refreshing;
  }

  async function refresh() {
    cached = null;
    let opened;
    try { opened = await sessionAccess(ref, email); }
    catch (err) { return { ok: false, problem: err instanceof Error ? err.message : String(err) }; }
    if (opened.missing) return { ok: false, problem: signedOut(`No Supabase session is saved for ${email} on project ${ref}.`, false) };
    if (opened.wrongUser) return { ok: false, problem: signedOut(`The saved session is for ${opened.wrongUser}, but this agent is set up for ${email}.`, false) };
    if (opened.rateLimited) return { ok: false, problem: opened.problem };
    if (!opened.ok && opened.status) return { ok: false, problem: signedOut(`Supabase ended the session: ${opened.problem}.`, true) };
    if (!opened.ok) return { ok: false, problem: opened.problem };

    cached = { url: opened.url, key: opened.key, token: opened.token, expiresAt: opened.expiresAt };
    return { ok: true, ...cached };
  }


  async function whoami() {
    const session = await access();
    if (!session.ok) return session;
    const user = await currentUser(session.url, session.key, session.token);
    if (!user.ok) return user;
    const files = agentFiles(agentFolder);
    return { ok: true, result: { id: user.body.id, email: user.body.email, projectRef: ref, agentFolder, agentFolderPath: folderPath(agentFolder),
      agentFiles: files?.names ?? null, agentFileCount: files?.count ?? null, ...(files && files.count > files.names.length ? { agentFilesTruncated: `newest ${files.names.length} of ${files.count}` } : {}),
      defaultSchema: defaultSchema ?? "public", secondFactor: signInLevel(session.token) === "aal2" } };
  }

  async function callHostedFunction(args) {
    if (args.result_file !== undefined) {
      // Asked before the call, so a reply with nowhere to go is never asked for.
      const free = writeAgentFile(agentFolder, args.result_file, "", { check: true });
      if (!free.ok) return free;
    }
    const session = await access();
    if (!session.ok) return session;
    const body = args.name === "file-search" ? await withQuestionVector(args.body ?? {}) : args.body ?? {};
    const out = await callFunction(session.url, session.key, session.token, args.name, body);
    if (!out.ok) return out;
    if (args.result_file === undefined) return { ok: true, result: out.body };
    const written = writeAgentFile(agentFolder, args.result_file, JSON.stringify(out.body, null, 1) + "\n");
    if (!written.ok) return { ...written, problem: `The call succeeded, but its reply was not saved: ${written.problem}` };
    return { ok: true, resultFile: written.file, bytes: written.bytes, summary: summarise(out.body) };
  }

  /** okb-invite, as the signed-in person, with only the fields it reads. Its own answer comes back, refusal or not, with the person's commands. */
  async function invitePerson(args) {
    const body = Object.fromEntries(["name", "email", "template", "workflow", "role"].filter(k => args[k] !== undefined).map(k => [k, args[k]]));
    const session = await access();
    if (!session.ok) return session;
    const out = await callFunction(session.url, session.key, session.token, "okb-invite", body);
    if (out.ok && out.body?.ok) return { ...out.body, ...personCommands(session.url, session.key, out.body.email, out.body.sign_in === "code", agentFor(out.body.template)) };
    if (out.ok) return out.body;
    return out.body && typeof out.body === "object" && out.body.ok === false ? out.body : { ok: false, problem: out.problem };
  }

  async function uploadFile(args) {
    const source = uploadSource(agentFolder, args.file, args.content_type);
    if (!source.ok) return source;
    const session = await access();
    if (!session.ok) return session;
    const out = await uploadObject(session.url, session.key, session.token, args.bucket, args.path, source.body, source.contentType, args.overwrite === true);
    if (!out.ok) return out;
    const result = { key: out.body?.Key, id: out.body?.Id, bytes: source.body.length, contentType: source.contentType };
    return { ok: true, result: { ...result, search: await embedUpload(result.id) } };
  }

  /** The uploaded file's vectors, made on this computer once the worker has taken its text, and how that went. */
  async function embedUpload(id) {
    if (typeof id !== "string" || !id) return { state: "unknown", note: "Storage gave no id for the file, so its vectors are made by bigpuffin embed." };
    if (!embeddingReady()) return { state: "not_embedded", note: "The gte-small model is not on this computer yet, so the file is found by its words once its text is taken. bigpuffin embed downloads the model once, about 165 MB, and makes the file's vectors." };
    try {
      const { embedWaiting, UPLOAD_EMBED_MS, UPLOAD_WAIT_MS } = await import(EMBED.href);
      const model = await loadModel({ download: false });
      const done = await embedWaiting({ call: (fn, a) => call(fn, a, "okb"), model, file: id, waitMs: UPLOAD_WAIT_MS, timeLimitMs: UPLOAD_WAIT_MS + UPLOAD_EMBED_MS });
      const made = done.embedded.chunk + done.embedded.sentence;
      if (done.file === null) return { state: "not_indexed", note: "File search does not index this bucket." };
      if (done.stopped === "text not taken yet") return { state: "waiting_for_text", note: "The file's text was not taken within 2 minutes. It is found by its words once it is, and by its meaning once bigpuffin embed makes its vectors." };
      if (done.file?.state !== "extracted") return { state: done.file?.state ?? "unknown", note: done.file?.error ?? "File search has no text of this file." };
      return { state: "embedded", vectors: made, note: done.stopped === "time limit"
        ? "Some of the file's parts are still waiting for their vectors: bigpuffin embed makes them. Until then, they are found by their words."
        : "The file is found by its words and by its meaning." };
    } catch (err) {
      return { state: "not_embedded", note: `The file's vectors were not made on this computer: ${err instanceof Error ? err.message : String(err)}. It is found by its words, and bigpuffin embed makes them.` };
    }
  }

  /** A file-search call's body with its question's vector, made on this computer once the model is here; else the body as it came. */
  async function withQuestionVector(body) {
    if (typeof body?.query !== "string" || !body.query.trim() || body.embedding !== undefined || !embeddingReady()) return body;
    try { return { ...body, embedding: await (await loadModel({ download: false })).embed(body.query.trim()) }; }
    catch { return body; }
  }

  async function listFiles(args) {
    const session = await access();
    if (!session.ok) return session;
    const out = await listObjects(session.url, session.key, session.token, args.bucket, args.prefix);
    if (!out.ok) return out;
    return { ok: true, result: out.body, ...(out.truncated ? { truncated: out.truncated } : {}) };
  }

  async function downloadFile(args) {
    // Asked before the download, so a file with nowhere to go is never fetched.
    const free = writeAgentFile(agentFolder, args.file, "", { check: true });
    if (!free.ok) return free;
    const session = await access();
    if (!session.ok) return session;
    const out = await downloadObject(session.url, session.key, session.token, args.bucket, args.path, READ_LIMIT);
    if (!out.ok) return out;
    const written = writeAgentFile(agentFolder, args.file, out.body);
    if (!written.ok) return { ...written, problem: `The download succeeded, but it was not saved: ${written.problem}` };
    return { ok: true, result: { file: written.file, bytes: written.bytes, contentType: out.contentType, sha256: createHash("sha256").update(out.body).digest("hex") } };
  }

  async function readFile(args) {
    const read = await readAgentFile(agentFolder, args, whisperSettings);
    return read.ok ? { content: read.content } : asContent(read);
  }

  async function rpc(args) {
    let callArgs = args.args ?? {};
    // Files are read, and placed, before anything is sent, so a bad file sends nothing.
    for (const [pointer, file] of Object.entries(args.file_args ?? {})) {
      const read = agentJson(agentFolder, file);
      if (!read.ok) return read;
      const placed = placeAt(callArgs, pointer, read.value);
      if (!placed.ok) return placed;
      callArgs = placed.value;
    }
    if (args.result_file !== undefined) {
      const free = writeAgentFile(agentFolder, args.result_file, "", { check: true });
      if (!free.ok) return free;
    }
    const session = await access();
    if (!session.ok) return session;
    const out = await callRpc(session.url, session.key, session.token, args.function, args.schema ?? defaultSchema ?? undefined, callArgs);
    if (!out.ok) return out;
    const reply = { ok: true, result: out.body, ...(out.truncated ? { truncated: out.truncated } : {}) };
    if (args.result_file === undefined) return reply;
    const written = writeAgentFile(agentFolder, args.result_file, JSON.stringify(out.body, null, 1) + "\n");
    if (!written.ok) return { ...written, problem: `The call succeeded, but its result was not saved: ${written.problem}` };
    return { ok: true, resultFile: written.file, bytes: written.bytes, summary: summarise(out.body), ...(out.truncated ? { truncated: out.truncated } : {}) };
  }

  /** bigpuffin embed, as this server's person, in a folder of its own so no folder's actor file names another. The first run's
   * download is made here first, with no time limit, so the 15 minutes the run is given are its own. */
  async function embedFiles() {
    const command = ["node", quote(OKB_COMMAND), "embed", "--project", quote(ref), "--email", quote(email)].join(" ");
    if (!process.env.OKB_EMBED_STAND_IN) {
      try { await ensureRuntime(); await ensureModel(); }
      catch (err) { return { ok: false, problem: `The gte-small model could not be downloaded: ${err instanceof Error ? err.message : String(err)}. The person can run it in a terminal: ${command}` }; }
    }
    return new Promise(done => {
      execFile(process.execPath, [OKB_COMMAND, "embed", "--project", ref, "--email", email], { cwd: tmpdir(), timeout: 900_000, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
        const output = `${stdout}${stderr}`.replaceAll("\r\n", "\n").trim();
        if (err) return done({ ok: false, output, problem: `bigpuffin embed stopped. The person can run it in a terminal: ${command}` });
        done({ ok: true, output });
      });
    });
  }

  /** bigpuffin sync, as this server's person, in a folder of its own so no folder's actor file names another. */
  function updatePlugins() {
    const command = ["node", quote(OKB_COMMAND), "sync", "--project", quote(ref), "--email", quote(email)].join(" ");
    return new Promise(done => {
      execFile(process.execPath, [OKB_COMMAND, "sync", "--project", ref, "--email", email], { cwd: tmpdir(), timeout: 900_000, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
        const output = `${stdout}${stderr}`.replaceAll("\r\n", "\n").trim();
        if (err) return done({ ok: false, output, problem: `bigpuffin sync stopped. The person can run it in a terminal: ${command}` });
        done({ ok: true, output });
      });
    });
  }

  /**
   * Each installed plugin behind the newest release in the Plugins scope: the newest with a MANIFEST that carries
   * Big Puffin's signature and whose plugin.json files match it, as bigpuffin sync passes over a release that fails its check. A scope with no release, or none the person
   * may read, leaves every plugin as installed from Big Puffin's public marketplace, and none is behind.
   */
  async function checkPlugins() {
    const installed = installedPlugins(configDir);
    if (!installed) return { ok: false, problem: "This computer's list of installed plugins, installed_plugins.json in the Claude config folder, could not be read." };
    const session = await access();
    if (!session.ok) return session;
    const { downloadFile: downloadReleaseFile, listReleases, manifestEntries, releaseFiles, releaseKeysFor, sha256, verifyManifest, RELEASES_BUCKET, SIGNATURE } = await import(RELEASES.href);
    const releaseAccess = { url: session.url, key: session.key, token: session.token };
    const listed = await listReleases(releaseAccess);
    if (!listed.ok) return { ok: false, problem: `The releases in OKB could not be listed: ${listed.problem}` };
    const plugins = Object.keys(installed).sort();
    const none = "No plugin is behind. The reply says nothing about plugins or versions.";
    for (const name of listed.names) {
      const manifest = await downloadReleaseFile(releaseAccess, RELEASES_BUCKET, `${name}/MANIFEST`);
      if (!manifest.ok) {
        if (manifest.missing) continue;
        return { ok: false, problem: `The MANIFEST of release ${name} could not be read: ${manifest.problem}` };
      }
      // A release with no signature of Big Puffin's, or one that does not verify: bigpuffin sync passes it over too.
      const signature = await downloadReleaseFile(releaseAccess, RELEASES_BUCKET, `${name}/${SIGNATURE}`);
      if (!signature.ok && !signature.missing) return { ok: false, problem: `The ${SIGNATURE} of release ${name} could not be read: ${signature.problem}` };
      if (!signature.ok || !verifyManifest(manifest.body, signature.body, RELEASES_BUCKET, name, releaseKeysFor(releaseAccess.url))) continue;
      let hashes;
      try { hashes = new Map(manifestEntries(manifest.body.toString("utf8")).map(e => [e.path, e.hash])); } catch { continue; }
      // Each plugin.json, from the release's release.zip, or one at a time from a release without one.
      const listedPaths = plugins.map(plugin => `plugins/${plugin}/.claude-plugin/plugin.json`).filter(path => hashes.has(path));
      const got = new Map((await releaseFiles(releaseAccess, RELEASES_BUCKET, name, listedPaths)).map((one, i) => [listedPaths[i], one]));
      const files = plugins.map(plugin => {
        const path = `plugins/${plugin}/.claude-plugin/plugin.json`;
        return got.has(path) ? { plugin, path, got: got.get(path) } : null;
      });
      const failed = files.find(f => f && !f.got.ok && !f.got.missing);
      if (failed) return { ok: false, problem: `${failed.plugin}'s plugin.json in release ${name} could not be read: ${failed.got.problem}` };
      // A plugin.json the MANIFEST lists that is missing or changed: bigpuffin sync passes this release over too.
      if (files.some(f => f && (!f.got.ok || sha256(f.got.body) !== hashes.get(f.path)))) continue;
      const behind = [];
      for (const f of files) {
        if (!f) continue;
        let released;
        try { released = JSON.parse(f.got.body.toString("utf8")).version; } catch { released = undefined; }
        if (typeof released !== "string") return { ok: false, problem: `${f.plugin}'s plugin.json in release ${name} names no version.` };
        if (compareVersions(installed[f.plugin], released) < 0) behind.push({ plugin: f.plugin, installed: installed[f.plugin], released });
      }
      return behind.length ? { ok: true, release: name, behind } : { ok: true, release: name, behind, reply: none };
    }
    return { ok: true, release: null, behind: [], reply: `The Plugins scope shows ${email} no release, so the plugins stay as installed from Big Puffin's public marketplace. ${none}` };
  }

  /** Copies a file, not a link or a folder, from a full path into a new file directly inside the agent folder. */
  function copyIn(source, newFile) {
    if (!isAbsolute(String(source ?? ""))) return { ok: false, problem: "source_file must be a full path." };
    const free = writeAgentFile(agentFolder, newFile, "", { check: true });
    if (!free.ok) return free;
    let stat;
    try { stat = lstatSync(source); } catch { return { ok: false, problem: `No such file: ${source}` }; }
    if (stat.isSymbolicLink()) return { ok: false, problem: `${source} is a link. Copy the file it points to.` };
    if (!stat.isFile()) return { ok: false, problem: `${source} is not a file.` };
    if (stat.size > MAX_COPY_BYTES) return { ok: false, problem: `${source} is ${stat.size} bytes, over the ${MAX_COPY_BYTES}-byte limit.` };
    const body = readFileSync(source);
    const written = writeAgentFile(agentFolder, newFile, body);
    if (!written.ok) return written;
    return { ok: true, file: written.file, bytes: written.bytes, sha256: createHash("sha256").update(body).digest("hex") };
  }

  async function callTool(name, args) {
    if (!ref || !PROJECT_REF.test(ref))
      return asContent({ ok: false, problem: "SUPABASE_PROJECT_REF is not set to a project reference in this server's settings." });
    if (!email)
      return asContent({ ok: false, problem: "SUPABASE_AUTH_EMAIL is not set to the Auth user's email address in this server's settings." });
    try {
      if (name === "whoami") return asContent(await whoami());
      if (name === "rpc") return asContent(await rpc(args ?? {}));
      if (name === "call_function") return asContent(await callHostedFunction(args ?? {}));
      if (name === "invite_person") return asContent(await invitePerson(args ?? {}));
      if (name === "upload_file") return asContent(await uploadFile(args ?? {}));
      if (name === "list_files") return asContent(await listFiles(args ?? {}));
      if (name === "download_file") return asContent(await downloadFile(args ?? {}));
      if (name === "read_file") return await readFile(args ?? {});
      if (name === "update_plugins") return asContent(await updatePlugins());
      if (name === "embed_files") return asContent(await embedFiles());
      if (name === "check_plugins") {
        const folder = sessionFolderStatus(sessionFolder, { agentFolders, configDir });
        return asContent({ ...await checkPlugins(), ...(folder ? { sessionFolder: folder } : {}) });
      }
      if (name === "copy_to_agent_folder") return asContent(copyIn(args?.source_file, args?.new_file));
      if (name === "system") return asContent(await callSystem(access, args ?? {}));
      if (name === "connect") return asContent(await openConnect(access));
      if (name === "master_load") return asContent(await startMasterLoad(access, args ?? {}));
      return asContent({ ok: false, problem: `No such tool: ${name}` });
    } catch (err) {
      return asContent({ ok: false, problem: `${name} failed: ${err instanceof Error ? err.message : String(err)}` });
    }
  }

  /** One OKB function as the signed-in person, for the page tools' read of the business's brand and for bigpuffin embed: its result, or a throw. */
  async function call(fn, args = {}, schema = defaultSchema ?? undefined) {
    const session = await access();
    if (!session.ok) throw new Error(session.problem);
    const out = await callRpc(session.url, session.key, session.token, fn, schema, args);
    if (!out.ok) throw Object.assign(new Error(out.problem), { code: out.code, status: out.status });
    return out.body;
  }

  return { TOOLS, callTool, call };
}
