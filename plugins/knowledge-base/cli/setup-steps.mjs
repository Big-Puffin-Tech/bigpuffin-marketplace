// Setup's steps, shared by the two ways a business is set up, so they never drift apart: bigpuffin setup --owner, on the
// owner's computer with a personal access token, and Big Puffin's website setup, the connector's setup Workflow
// (workers/connector/src/setup-workflow.ts), with the token of Big Puffin's setup OAuth app. Each run calls the same
// functions here, in the same order; only how the run asks its questions, and where it gets the setup files and the
// hosted functions, differ.
//
// This module uses fetch and Web Crypto alone, and imports no node: module, so the connector's Worker bundles it as it
// is. management.mjs, connector-settings.mjs and build.mjs re-export what they once held themselves.
//
// Supabase's Management API, https://api.supabase.com, as each call follows its own description,
// https://api.supabase.com/api/v1-json. The client holds a token for one run. The token goes in the Authorization header
// and nowhere else: a refusal's message has it taken out, even when Supabase's answer echoes the request.

export const API = "https://api.supabase.com";
export const LOOPBACK = /^http:\/\/(?:127\.0\.0\.1|localhost|\[::1\]):\d{1,5}$/;
/** The services a project needs before setup can build in it: the database, the Data API, sign-in and files. */
const SERVICES = "auth,db,rest,storage";
/** The most projects one page holds, as the v1-json allows. */
const PAGE = 100;

/** The Management API's address: the real one, or a loopback stand-in named by OKB_TEST_MANAGEMENT_API in env. */
export function apiBaseOf(env = {}) {
  const given = env.OKB_TEST_MANAGEMENT_API;
  return given && LOOPBACK.test(given) ? given : API;
}

/** A refused or failed call, with Supabase's own message. */
export class Refused extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

/** A step that stopped the run, with the line the owner reads. */
export class Stop extends Error {}

/** Supabase's own message from an answer's body. */
function message(text, status) {
  try {
    const body = JSON.parse(text);
    const said = body?.message ?? body?.error_description ?? body?.error ?? body?.msg;
    if (said) return typeof said === "string" ? said : JSON.stringify(said);
  } catch { /* not JSON */ }
  return text.trim() || `HTTP ${status}`;
}

/** text with every copy of secret taken out. */
const without = (text, secret) => secret ? text.split(secret).join("[token]") : text;
/** The longest refusal message kept, so an answer that echoes a whole request stays one readable line. */
const MESSAGE_MAX = 500;
/** A message cut to MESSAGE_MAX characters, after the token is taken out, so a cut never leaves part of it. */
const capped = text => text.length > MESSAGE_MAX ? `${text.slice(0, MESSAGE_MAX - 1)}…` : text;

/**
 * A client for the Management API. token is the token, or a function that gives it, called for each request, so the
 * Worker can give a renewed one. call(method, path, body, { allow404 }) calls path, such as /v1/organizations, and
 * returns the answer's JSON, or null for a 404 when allowed. A FormData body goes as multipart, any other body as JSON.
 * A refusal throws Refused with Supabase's message, the token taken out.
 */
export function managementClient(token, base = API) {
  const tokenNow = typeof token === "function" ? token : async () => token;
  return {
    async call(method, path, body, { allow404 = false } = {}) {
      const form = body instanceof FormData;
      const now = await tokenNow();
      const res = await fetch(`${base}${path}`, {
        method,
        headers: { authorization: `Bearer ${now}`, accept: "application/json", ...(body && !form ? { "content-type": "application/json" } : {}) },
        ...(body ? { body: form ? body : JSON.stringify(body) } : {}),
        redirect: "manual",
      });
      const text = await res.text();
      if (res.status === 404 && allow404) return null;
      if (!res.ok) throw new Refused(res.status, capped(without(message(text, res.status), now)));
      if (!text) return {};
      try { return JSON.parse(text); }
      catch { throw new Refused(res.status, "Supabase's answer was not JSON."); }
    },
  };
}

/** The organisations the token reaches: [{ slug, name }]. GET /v1/organizations. */
export async function organizations(c) {
  return (await c.call("GET", "/v1/organizations")).map(o => ({ slug: o.slug, name: o.name }));
}

/** One organisation with its plan: free, pro, team, enterprise or platform. GET /v1/organizations/{slug}. */
export async function organization(c, slug) {
  const o = await c.call("GET", `/v1/organizations/${encodeURIComponent(slug)}`);
  return { slug, name: o.name, plan: o.plan };
}

/** Every project in the organisation, page by page: [{ ref, name, status, created_at }], created_at from the answer's inserted_at. GET /v1/organizations/{slug}/projects. */
export async function projects(c, orgSlug) {
  const all = [];
  for (let offset = 0; ; ) {
    const { projects: page = [], pagination } = await c.call("GET", `/v1/organizations/${encodeURIComponent(orgSlug)}/projects?offset=${offset}&limit=${PAGE}`);
    all.push(...page.map(p => ({ ref: p.ref, name: p.name, status: p.status, created_at: p.inserted_at ?? p.created_at ?? null })));
    offset += page.length;
    if (!page.length || offset >= (pagination?.count ?? 0)) return all;
  }
}

/** A project reference: 20 lower-case letters and digits. */
export const PROJECT_REF = /^[a-z0-9]{20}$/;

/**
 * Creates a project, and returns { ref }, or { ref: null } when Supabase's answer holds no project reference, in ref
 * or, as older answers have it, in id. POST /v1/projects. dbPass goes in the body alone, and is taken out of a
 * refusal's message, as the token is.
 */
export async function createProject(c, { orgSlug, name, region, dbPass }) {
  let made;
  try { made = await c.call("POST", "/v1/projects", { name, organization_slug: orgSlug, db_pass: dbPass, region_selection: { type: "specific", code: region } }); }
  catch (err) {
    if (err instanceof Refused && dbPass) throw new Refused(err.status, err.message.split(dbPass).join("[password]"));
    throw err;
  }
  const ref = made?.ref ?? made?.id;
  return { ref: typeof ref === "string" && PROJECT_REF.test(ref) ? ref : null };
}

/** A new project's database password: 24 random bytes, base64url. It is sent once, with the project, and kept nowhere. */
export function newDatabasePassword() {
  const bytes = crypto.getRandomValues(new Uint8Array(24));
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

/** Answers that no later poll can change: a bad request, a refused token, a project the token cannot see. */
const FINAL = [400, 401, 403, 404, 422];

/**
 * One poll of the project's health: true when every service the project needs answers healthy, false when not yet.
 * GET /v1/projects/{ref}/health. A poll Supabase turns down while the project comes up counts as not healthy yet, and so
 * does a poll that cannot reach Supabase at all. It throws Supabase's message on 400 or 422, a refused token, 401 or
 * 403, and a project the token cannot see, 404.
 */
export async function isHealthy(c, ref) {
  try {
    const services = await c.call("GET", `/v1/projects/${encodeURIComponent(ref)}/health?services=${encodeURIComponent(SERVICES)}`);
    return Array.isArray(services) && services.length > 0 && services.every(s => s.healthy === true);
  } catch (err) {
    // fetch throws a TypeError when the request never got an answer.
    if (err instanceof TypeError) return false;
    if (!(err instanceof Refused) || FINAL.includes(err.status)) throw err;
    return false;
  }
}

/** Polls isHealthy every everyMs until it is healthy, and returns true, or false once timeoutMs has passed. */
export async function waitHealthy(c, ref, { timeoutMs = 600000, everyMs = 10000, now = Date.now, sleep = ms => new Promise(r => setTimeout(r, ms)) } = {}) {
  const until = now() + timeoutMs;
  for (;;) {
    if (await isHealthy(c, ref)) return true;
    if (now() >= until) return false;
    await sleep(everyMs);
  }
}

// ---- Compute size ----
//
// A project's compute size, from its billing add-ons, as https://supabase.com/docs/guides/platform/compute-and-disk gives
// them. Nano has 0.5 GB of memory, too little for file search's vector indexes: an upgrade that builds one stops part way
// with "No space left on device". On a paid plan Supabase bills Nano at Micro's price, and the plan's $10 compute credit
// covers one Micro project, so setup moves a paid project to Micro once the owner agrees. Each later check, the
// maintenance access's health and each upgrade, stops on Nano with the open task COMPUTE_TASK.

export const NANO = "ci_nano";
export const MICRO = "ci_micro";
export const COMPUTE_TASK_TITLE = "Move the database to Micro compute";
/** The task's steps, which a person follows in Supabase's dashboard. */
export const COMPUTE_TASK_STEPS = "In Supabase, open the project, then Project Settings, then Compute and Disk. Choose Micro, and confirm. "
  + "The database restarts, and is offline for a few minutes. On Supabase's Free plan, first move the organisation to Pro, whose compute credit covers Micro.";
/** The line a check that stops on Nano gives. */
export const COMPUTE_STOP = `The project's database is on Nano compute, which has too little memory for the upgrades. ${COMPUTE_TASK_TITLE}: ${COMPUTE_TASK_STEPS} Then run this again.`;
/** What setup tells the owner before it asks to move a paid project to Micro. */
export const COMPUTE_ASK = "Your project's database is on Nano compute, with 0.5 GB of memory, too little for file search. "
  + "On a paid plan, Supabase charges Nano at Micro's price, and the plan's compute credit covers one Micro project. "
  + "Moving it to Micro restarts the database, which is offline for a few minutes.";

/** Why the open task is there, as its record gives it. */
export const COMPUTE_REASON = "The project's database is on Nano compute, which has too little memory for Big Puffin's upgrades.";

/** Whether a plan is a paid one: any plan Supabase gives but free. An organisation whose plan is not given counts as paid. */
export const paidPlan = plan => plan !== "free";

/**
 * The project's compute size: the variant id of its compute_instance add-on, such as ci_micro, or ci_nano when it has none,
 * as a project on Nano has. GET /v1/projects/{ref}/billing/addons.
 */
export async function computeSize(c, ref) {
  const addons = await c.call("GET", `/v1/projects/${encodeURIComponent(ref)}/billing/addons`);
  const compute = (addons?.selected_addons ?? []).find(a => a?.type === "compute_instance");
  return typeof compute?.variant?.id === "string" ? compute.variant.id : NANO;
}

/**
 * The compute size as a check reads it: { size, nano }, or { size: null, nano: false, problem } when Supabase refuses the
 * read, so a token without the right never stops the check, and the check says why it could not tell.
 */
export async function computeCheck(c, ref) {
  try {
    const size = await computeSize(c, ref);
    return { size, nano: size === NANO };
  } catch (err) {
    if (!(err instanceof Refused)) throw err;
    return { size: null, nano: false, problem: `Supabase did not give the project's compute size: ${said(err)}` };
  }
}

/** Moves the project to Micro compute. PATCH /v1/projects/{ref}/billing/addons. The database restarts. */
export async function moveToMicro(c, ref) {
  await c.call("PATCH", `/v1/projects/${encodeURIComponent(ref)}/billing/addons`, { addon_type: "compute_instance", addon_variant: MICRO });
}

/** The open task COMPUTE_TASK_TITLE in Administration, saved once, as the person whose sign-in runs the statement. */
export const computeTaskStatement = assignee => `select case when exists(select 1 from okb.record_version v join okb.record r using (record_id)
 join okb.scope sc on sc.scope_id = r.scope_id where sc.code = 'administration' and v.title = ${literal(COMPUTE_TASK_TITLE)})
 then 'kept' else okb.okb_add_record('administration', 'activity', ${literal(COMPUTE_TASK_TITLE)},
  ${literal(COMPUTE_REASON)},
  jsonb_build_object('activity_kind', 'task', 'description', ${literal(COMPUTE_TASK_STEPS)},
   'completion_requirements', 'Supabase shows the project on Micro compute or larger.'${assignee ? `, 'assignee_actor_id', ${assignee}` : ""}))->>'record_id' end as task`;

/** Runs sql in the project's database, and returns its rows. POST /v1/projects/{ref}/database/query. */
export async function query(c, ref, sql) {
  const rows = await c.call("POST", `/v1/projects/${encodeURIComponent(ref)}/database/query`, { query: sql });
  return Array.isArray(rows) ? rows : [];
}

/**
 * Deploys a hosted function from its files, creating it when it does not exist. POST /v1/projects/{ref}/functions/deploy,
 * multipart: one "file" part per file, under its name, and a "metadata" part with entrypoint_path, name and verify_jwt.
 */
export async function deployFunction(c, ref, { name, entrypoint, verifyJwt, files }) {
  const form = new FormData();
  form.append("metadata", JSON.stringify({ entrypoint_path: entrypoint, name, verify_jwt: verifyJwt }));
  for (const f of files) form.append("file", new Blob([f.text], { type: "application/typescript" }), f.name);
  await c.call("POST", `/v1/projects/${encodeURIComponent(ref)}/functions/deploy?slug=${encodeURIComponent(name)}`, form);
}

/** Deletes a hosted function. DELETE /v1/projects/{ref}/functions/{function_slug}. A function already gone is not an error. */
export async function deleteFunction(c, ref, slug) {
  await c.call("DELETE", `/v1/projects/${encodeURIComponent(ref)}/functions/${encodeURIComponent(slug)}`, undefined, { allow404: true });
}

/** The project's hosted functions: [{ slug, verify_jwt }]. GET /v1/projects/{ref}/functions. */
export async function functionsList(c, ref) {
  return (await c.call("GET", `/v1/projects/${encodeURIComponent(ref)}/functions`)).map(f => ({ slug: f.slug, verify_jwt: f.verify_jwt }));
}

/** The project's publishable key. GET /v1/projects/{ref}/api-keys, never asking Supabase to reveal a secret key. */
export async function publishableKey(c, ref) {
  const key = (await c.call("GET", `/v1/projects/${encodeURIComponent(ref)}/api-keys`)).find(k => k.type === "publishable" && k.api_key);
  if (!key) throw new Refused(404, "Supabase shows no publishable key for this project.");
  return key.api_key;
}

/** The Data API serves okb, beside public and graphql_public, and reloads its schema. PATCH /v1/projects/{ref}/postgrest. */
export async function exposeOkb(c, ref) {
  await c.call("PATCH", `/v1/projects/${encodeURIComponent(ref)}/postgrest`, { db_schema: "public, graphql_public, okb" });
  await query(c, ref, "notify pgrst, 'reload schema'");
}

// ---- The business's short name, its slug ----

/** A slug: lower-case words and numbers joined by hyphens, 2 to 40 characters. */
export const SLUG = /^(?=.{2,40}$)[a-z0-9]+(-[a-z0-9]+)*$/;
/** The first path segments the connector serves itself, which no business can take as its slug. */
export const RESERVED = ["api", "start", "chat", "slack"];
/** The highest number a slug is tried with, after the slug itself: <slug>-2 up to <slug>-9. */
export const LAST_TRY = 9;

/** text cut to at most max characters, at a hyphen when there is one. */
function cutAt(text, max) {
  if (text.length <= max) return text;
  const at = text.slice(0, max + 1).lastIndexOf("-");
  return (at > 0 ? text.slice(0, at) : text.slice(0, max)).replace(/-+$/, "");
}

/**
 * The slug proposed for a business's name: its Latin letters and digits, lower case, accents taken off, every run of
 * anything else one hyphen, cut at a hyphen to 40 characters at most. Empty when fewer than 2 characters are left.
 */
export function slugFor(name) {
  const words = String(name ?? "").normalize("NFKD").replace(/[̀-ͯ]/g, "").toLowerCase()
    .replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
  const slug = cutAt(words, 40);
  return SLUG.test(slug) ? slug : "";
}

/** The n-th slug tried: the slug itself, then <slug>-2 up to <slug>-9, each within 40 characters. */
export const slugTry = (slug, n) => n === 1 ? slug : `${cutAt(slug, 38)}-${n}`;

/**
 * The slug kept for the project: the one already held after a stop, or the first free try. hold(slug) asks Big Puffin's
 * connector to keep it, and gives "held" or "taken". Throws Stop when none is free.
 */
export async function keepSlug({ slug, held }, hold, support) {
  const tries = held ? [slug] : Array.from({ length: LAST_TRY }, (_, i) => slugTry(slug, i + 1));
  for (const one of tries) if (!RESERVED.includes(one) && await hold(one) === "held") return one;
  throw new Stop(held
    ? `Big Puffin's connector says your short name, ${slug}, is no longer yours. Please email ${support}.`
    : `Big Puffin's connector says ${slug} and each number after it up to ${slugTry(slug, LAST_TRY)} are taken. Please email ${support}.`);
}

// ---- The five settings of Big Puffin's connector ----

const ASYMMETRIC = ["ES256", "RS256"];
export const AUTHORIZATION_PATH = "/oauth/consent";
export const siteUrl = slug => `https://mcp.bigpuffin.dev/${slug}/sign-in/`;
/** The exit code, and the Workflow's answer, that means the signing key needs another run later. */
export const AGAIN = 3;

const inUseAsymmetric = keys => keys.find(k => k.status === "in_use" && ASYMMETRIC.includes(k.algorithm));
const standbyAsymmetric = keys => keys.find(k => k.status === "standby" && ASYMMETRIC.includes(k.algorithm));
// Only Supabase's documented throttling answer, 429, means wait. Any other refusal is a failure.
const throttled = err => err instanceof Refused && err.status === 429;

/**
 * One step of the switch to an asymmetric signing key, as Supabase's guide "JWT Signing Keys" gives a safe rotation.
 * Returns { state, before }: "already" when one is in use, "created" when a standby key was made this run, "switched"
 * when a standby key was put in use, and "throttled" when Supabase asks to wait.
 */
async function signingKey(call) {
  let { keys = [] } = await call("GET", "/config/auth/signing-keys");
  if (inUseAsymmetric(keys)) return { state: "already", before: keys };
  try {
    // The dashboard's first step: the legacy JWT secret becomes a signing key in use, so it is kept, and trusted, when
    // another key is rotated in. Supabase says this endpoint will go, so a 404 means there is nothing to import.
    if (!keys.some(k => k.status === "in_use")) {
      const legacy = await call("GET", "/config/auth/signing-keys/legacy", undefined, { allow404: true });
      if (!legacy) await call("POST", "/config/auth/signing-keys/legacy", undefined, { allow404: true });
      keys = (await call("GET", "/config/auth/signing-keys")).keys ?? [];
    }
    // A standby key, made by an earlier run or the dashboard, is put in use. Otherwise one is made on standby, and put in
    // use by the next run, once Supabase's caches hold it.
    const standby = standbyAsymmetric(keys);
    if (standby) {
      await call("PATCH", `/config/auth/signing-keys/${standby.id}`, { status: "in_use" });
      return { state: "switched", before: keys };
    }
    await call("POST", "/config/auth/signing-keys", { algorithm: "ES256", status: "standby" });
    return { state: "created", before: keys };
  } catch (err) {
    if (throttled(err)) return { state: "throttled", before: keys };
    throw err;
  }
}

/** The settings each line names, as Supabase's auth config holds them. */
const LINES = slug => [
  { name: "OAuth server, with dynamic OAuth apps", holds: c => c.oauth_server_enabled === true && c.oauth_server_allow_dynamic_registration === true,
    change: { oauth_server_enabled: true, oauth_server_allow_dynamic_registration: true } },
  { name: `Authorization path ${AUTHORIZATION_PATH}`, holds: c => c.oauth_server_authorization_path === AUTHORIZATION_PATH,
    change: { oauth_server_authorization_path: AUTHORIZATION_PATH } },
  { name: `Site URL ${siteUrl(slug)}`, holds: c => c.site_url === siteUrl(slug), change: { site_url: siteUrl(slug) } },
  // Supabase leaves sign-up open, and the sign-in page publishes the key a stranger needs to sign up. The owner's account
  // is made through the admin API, which works with it off.
  { name: "Public sign-up off", holds: c => c.disable_signup === true, change: { disable_signup: true } },
];
const KEY_LINE = "Asymmetric signing key";
const shown = value => value === undefined ? "nothing" : JSON.stringify(value);
/** What Supabase held of a setting's fields: in its answer to the change, when one was sent, and when read back. */
const heldLine = (setting, answer, after, seconds) => Object.keys(setting.change).map(field =>
  `${field}: ${answer ? `its answer to the change held ${shown(answer?.[field])}, and ` : ""}read back${seconds ? ` for ${seconds} seconds` : ""} it holds ${shown(after?.[field])}.`).join(" ");
/** How long the auth settings are read back for, once changed. Supabase answers a change with the new settings, but its
 * GET /config/auth gives the old ones for a while after: a real run read them back unchanged at once, and the dashboard
 * showed every one of them kept a minute later. */
export const READ_BACK = { tries: 24, pauseMs: 5000 };

/**
 * Makes the five settings with the client api, and returns { code, lines }: one line per setting, or the line of the
 * call that failed. Code 0 only when all five hold when read back, AGAIN when the signing key needs another run, 1
 * otherwise. refusedLine(message) gives the line for a refused token. Once it changes the auth settings, it reads them back
 * until each holds, readBack.tries times at most, readBack.pauseMs apart.
 */
export async function connectorSettings(api, { ref, slug }, refusedLine = said => `Supabase refused the token: ${said}.`, readBack = READ_BACK) {
  const call = (method, path, body, options) => api.call(method, `/v1/projects/${encodeURIComponent(ref)}${path}`, body, options);
  const lines = [];
  let doing = KEY_LINE;
  try {
    const key = await signingKey(call);
    doing = "OAuth server and Site URL";
    const config = await call("GET", "/config/auth");
    const settings = LINES(slug);
    const missing = settings.filter(s => !s.holds(config));
    const answer = missing.length ? await call("PATCH", "/config/auth", Object.assign({}, ...missing.map(s => s.change))) : null;
    // Each setting read back, as Supabase now holds it.
    doing = "Reading the settings back";
    const { keys = [] } = await call("GET", "/config/auth/signing-keys");
    let after = await call("GET", "/config/auth");
    let waited = 0;
    for (let i = 1; answer && i < readBack.tries && !settings.every(s => s.holds(after)); i++) {
      await new Promise(done => setTimeout(done, readBack.pauseMs));
      waited += readBack.pauseMs;
      after = await call("GET", "/config/auth");
    }
    let ok = true;
    if (key.state === "throttled") lines.push(`${KEY_LINE}: Supabase asks to wait. Run this command again in 5 minutes.`);
    else if (key.state === "created") {
      if (standbyAsymmetric(keys) || inUseAsymmetric(keys)) lines.push(`${KEY_LINE}: created. Run this command again in 20 minutes to start using it.`);
      else { ok = false; lines.push(`${KEY_LINE}: failed. Supabase shows no ES256 or RS256 key on standby.`); }
    } else {
      const previous = key.before.find(k => k.status === "in_use");
      const kept = key.state === "already" || !previous || keys.some(k => k.id === previous.id && k.status === "previously_used");
      const signing = inUseAsymmetric(keys);
      if (signing && kept) lines.push(`${KEY_LINE}: ${key.state === "switched" ? "done" : "already done"}.`);
      else {
        ok = false;
        lines.push(signing
          ? `${KEY_LINE}: failed. The old key was not kept as previously used, so tokens it signed may be refused.`
          : `${KEY_LINE}: failed. Supabase still shows no ES256 or RS256 key in use.`);
      }
    }
    for (const s of settings) {
      if (s.holds(after)) lines.push(`${s.name}: ${missing.includes(s) ? "done" : "already done"}.`);
      else { ok = false; lines.push(`${s.name}: failed. Supabase did not keep it. ${heldLine(s, answer, after, Math.round(waited / 1000))}`); }
    }
    const later = key.state === "created" || key.state === "throttled";
    return { code: ok ? (later ? AGAIN : 0) : 1, lines };
  } catch (err) {
    if (err instanceof Refused && (err.status === 401 || err.status === 403)) lines.push(refusedLine(err.message));
    else lines.push(`${doing}: failed. Supabase said: ${err instanceof Error ? err.message : String(err)}`);
    return { code: 1, lines };
  }
}

// ---- Building the knowledge base ----

/** The files setup runs through okb-setup, in order. */
export const BUILD_FILES = ["setup.sql", "file-search.sql", "file-search-scopes.sql", "schedule.sql", "first-administrator.sql"];
/** Every setup file a run reads: the ones okb-setup runs, reset.sql, and the ones run through the Management API. */
export const SETUP_FILES = [...BUILD_FILES, "reset.sql", "state.sql", "health.sql", "data-api.sql"];
/** A business's name as Big Puffin's connector takes it: 1 to 200 characters, with no control character. */
export const FIRM = /^[^\p{Cc}]{1,200}$/u;
/** The four scopes whose presence says setup has finished. */
export const SCOPES = ["general", "routines", "reference", "plugins"];
export const TASK_TITLE = "Connect Big Puffin's connector";

/** text as an SQL string literal. */
export const literal = text => `'${String(text).replaceAll("'", "''")}'`;

/** The SHA-256 of text, in hex. */
export async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map(b => b.toString(16).padStart(2, "0")).join("");
}

/** A setup file's text as okb-setup runs it, from files, the setup files by name: schedule.sql with the project reference filled in. */
export function setupFileText(files, name, ref) {
  if (!BUILD_FILES.includes(name) && name !== "reset.sql") throw new Error(`${name} is not one of setup's files: ${[...BUILD_FILES, "reset.sql"].join(", ")}.`);
  const text = files[name];
  if (typeof text !== "string") throw new Error(`${name} is missing from the setup files.`);
  if (name !== "schedule.sql") return text;
  if (!PROJECT_REF.test(ref ?? "")) throw new Error("schedule.sql needs the project reference.");
  return text.replaceAll("<project reference>", ref);
}

/**
 * The statement that makes the okb_setup schema, which okb-setup reads, approves each file by its SHA-256 to run once,
 * keeps the business's name and slug, and approves the owner's sign-in code, by its SHA-256, for a day. rows is
 * [{ sha256, name }], one per file approved. build.mjs approve and the setup Workflow both send this statement.
 */
export function approveStatement({ rows, firm, slug, codeSha256 }) {
  const values = rows.map(r => `(${literal(r.sha256)}, ${literal(r.name)})`).join(",\n ");
  return `create schema if not exists okb_setup;
revoke all on schema okb_setup from public, anon, authenticated;
create table if not exists okb_setup.approved (sha256 text primary key, name text not null, approved_at timestamptz not null default now());
create table if not exists okb_setup.owner_code (sha256 text primary key, expires_at timestamptz not null);
create table if not exists okb_setup.person (auth_user_id uuid primary key, name text not null, email text not null, role text not null check (role in ('owner', 'bigpuffin')));
create table if not exists okb_setup.open_task (position int primary key, title text not null, description text not null, completion_requirements text not null);
create table if not exists okb_setup.staff_code (email text primary key, name text not null, code_sha256 text not null, expires_at timestamptz not null);
create table if not exists okb_setup.firm (one_row boolean primary key default true check (one_row), name text not null);
alter table okb_setup.firm add column if not exists slug text;
revoke all on all tables in schema okb_setup from public, anon, authenticated;
delete from okb_setup.approved;
insert into okb_setup.approved (sha256, name) values
 ${values};
delete from okb_setup.firm;
insert into okb_setup.firm (name, slug) values (${literal(firm)}, ${slug ? literal(slug) : "null"});
delete from okb_setup.owner_code;
insert into okb_setup.owner_code (sha256, expires_at) values (${literal(codeSha256)}, now() + interval '1 day');
select name from okb_setup.approved order by approved_at, name;`;
}

/** Sends one file to okb-setup. Returns { ok, problem }. */
export async function runFile(url, key, name, text) {
  const headers = { "Content-Type": "text/plain; charset=utf-8", ...(key ? { apikey: key } : {}) };
  let res;
  try { res = await fetch(`${url.replace(/\/+$/, "")}/functions/v1/okb-setup/sql`, { method: "POST", headers, body: text }); }
  catch (err) { return { ok: false, problem: `the project could not be reached: ${err?.cause?.code ?? err?.message ?? err}` }; }
  const body = await res.json().catch(() => null);
  if (res.ok && body?.ok) return { ok: true };
  return { ok: false, problem: body?.problem ?? `okb-setup answered HTTP ${res.status}` };
}

/** Supabase's own message for a failed call, as one line. */
export const said = err => (err instanceof Error ? err.message : String(err)).replace(/\s+/g, " ").trim().replace(/([^.!?…])$/, "$1.");

// A run, s, holds: c, the Management API client; ref, the project's reference; url, its address; key, its publishable
// key; files, the setup files' text by name; and functions, the hosted functions in the order setup deploys them, each
// { name, verify_jwt, entrypoint_path, files: [{ name, text }] }.

/** Where the project stands, read with state.sql. */
export async function readState(s) {
  const [state] = await query(s.c, s.ref, s.files["state.sql"]);
  return state;
}

/**
 * What a project's state means for the build: "new", "finished", "reset" for an earlier attempt with nothing in it, which
 * the run clears once the owner agrees, or a Stop for one that holds records or files.
 */
export function buildPlan(state, project, support) {
  if (!state.okb_built) return "new";
  if (state.setup_finished) return "finished";
  if (state.records || state.files)
    throw new Stop(`${project} already holds Big Puffin records from an earlier setup, so setup stopped. Big Puffin needs to look at it. Please email ${support}.`);
  return "reset";
}

/** Deploys one hosted function as the bundle gives it. */
export const deployHosted = (s, f) => deployFunction(s.c, s.ref, { name: f.name, entrypoint: f.entrypoint_path, verifyJwt: f.verify_jwt,
  files: f.files.map(x => ({ name: x.name, text: x.text })) });

/** Runs each file through okb-setup, in order. Throws Stop at the first that fails. */
export async function runFiles(s, names, doing) {
  for (const name of names) {
    const ran = await runFile(s.url, s.key, name, setupFileText(s.files, name, s.ref));
    if (!ran.ok) throw new Stop(`${doing}: failed. ${name}: ${said(ran.problem)}`);
  }
}

/**
 * Building the knowledge base: okb-setup deployed, the setup files and the owner's sign-in code approved, then reset.sql
 * when asked, setup.sql, file-search.sql and file-search-scopes.sql run. codeSha256 is the owner's sign-in code's SHA-256.
 */
export async function buildKnowledgeBase(s, { firm, slug, reset, codeSha256 }) {
  const doing = "Building your Big Puffin knowledge base";
  await deployHosted(s, s.functions[0]);
  const names = [...(reset ? ["reset.sql"] : []), ...BUILD_FILES];
  const rows = [];
  for (const name of names) rows.push({ sha256: await sha256Hex(setupFileText(s.files, name, s.ref)), name });
  await query(s.c, s.ref, approveStatement({ rows, firm, slug, codeSha256 }));
  await runFiles(s, [...(reset ? ["reset.sql"] : []), "setup.sql", "file-search.sql", "file-search-scopes.sql"], doing);
}

/** File search: the rest of the hosted functions deployed, and schedule.sql run. */
export async function setupFileSearch(s) {
  for (const f of s.functions.slice(1)) await deployHosted(s, f);
  await runFiles(s, ["schedule.sql"], "Setting up file search");
}

/** The Data API serving okb, with the role's setting health.sql reads, as data-api.sql gives it. */
export async function turnOnDataApi(s) {
  await exposeOkb(s.c, s.ref);
  await query(s.c, s.ref, s.files["data-api.sql"]);
}

/** The first administrator, Big Puffin's staff actors and the scopes, made by first-administrator.sql, once the owner has signed in. */
export const firstAdministrator = s => runFiles(s, ["first-administrator.sql"], "Making you the administrator");

/**
 * The checks at the end of setup: health.sql passes, and each hosted function is deployed with its JWT setting, and the
 * owner, as OKB sees them, lists the four scopes. Throws Stop naming what failed.
 */
export async function checkEverything(s) {
  const doing = "Checking everything works";
  const [health] = await query(s.c, s.ref, s.files["health.sql"]);
  if (health?.ok !== true) throw new Stop(`${doing}: failed. The health check found: ${Object.entries(health ?? {}).filter(([k, v]) => k !== "ok" && v === false).map(([k]) => k).join(", ") || "nothing"}.`);
  const deployed = await functionsList(s.c, s.ref);
  const wrong = s.functions.filter(f => !deployed.some(d => d.slug === f.name && d.verify_jwt === f.verify_jwt)).map(f => f.name);
  if (wrong.length) throw new Stop(`${doing}: failed. These hosted functions are missing or have the wrong JWT setting: ${wrong.join(", ")}.`);
  const [seen] = await query(s.c, s.ref, `${AS_OWNER}
select coalesce((select jsonb_agg(x->>'code') from jsonb_array_elements(okb.okb_get_scopes()->'items') x), '[]'::jsonb) as codes;`);
  const missing = SCOPES.filter(code => !(seen?.codes ?? []).includes(code));
  if (missing.length) throw new Stop(`${doing}: failed. Your knowledge base does not list ${missing.join(", ")}.`);
}

/** The statement that makes the next statements in the same request run as the owner, as okb_setup.person names them. */
const AS_OWNER = `select set_config('request.jwt.claims', json_build_object('sub', p.auth_user_id, 'role', 'authenticated')::text, true)
from okb_setup.person p where p.role = 'owner';`;

/**
 * The setup record and the open task "Connect Big Puffin's connector" in Administration, each saved once, as the owner,
 * then okb_setup dropped, which ends setup. via names the run in the record, such as bigpuffin setup --owner. computeTask
 * also saves the open task COMPUTE_TASK_TITLE, for a project setup left on Nano compute.
 */
export async function saveSetupRecords(s, { firm, slug, via, computeTask = false, now = new Date() }) {
  const today = now.toISOString().slice(0, 10);
  const due = new Date(now.getTime() + 7 * 86_400_000).toISOString().replace(/\.\d{3}Z$/, "Z").replace(/:\d{2}Z$/, ":00Z");
  const titled = title => `exists(select 1 from okb.record_version v join okb.record r using (record_id) join okb.scope sc on sc.scope_id = r.scope_id where sc.code = 'administration' and v.title = ${literal(title)})`;
  const owner = "(select %s from okb_setup.person p join okb.actor a using (auth_user_id) where p.role = 'owner')";
  const [saved] = await query(s.c, s.ref, `${AS_OWNER}
select
 case when ${titled("Big Puffin setup")} then 'kept' else okb.okb_add_record('administration', 'evidence', 'Big Puffin setup',
  'The setup command''s record of who set the project up, and how.',
  jsonb_build_object('summary', ${owner.replace("%s", "p.email")} || ${literal(` set Big Puffin up for ${firm}, whose short name is ${slug}. OKB and file search were built, the hosted functions deployed and the Data API set, and the health check passed.`)},
   'source_reference', ${literal(via)}, 'source_date', ${literal(today)}, 'standing', 'observed', 'limitations', 'Written down by the setup command.'))->>'record_id' end as record,
 case when ${titled(TASK_TITLE)} then 'kept' else okb.okb_add_record('administration', 'activity', ${literal(TASK_TITLE)},
  'An open task setup left for the administrator.',
  jsonb_build_object('activity_kind', 'task', 'description', 'Add Big Puffin''s connector to Claude, once Big Puffin confirms your business.',
   'completion_requirements', 'The owner''s home card shows in Claude.', 'assignee_actor_id', ${owner.replace("%s", "a.actor_id")},
   'baseline_finish_at', ${literal(due)}))->>'record_id' end as task;`);
  if (!saved?.record || !saved?.task) throw new Stop(`Saving the setup record: failed. ${JSON.stringify(saved ?? null).slice(0, 200)}`);
  if (computeTask) {
    const [kept] = await query(s.c, s.ref, `${AS_OWNER}\n${computeTaskStatement(owner.replace("%s", "a.actor_id"))};`);
    if (!kept?.task) throw new Stop(`Saving the setup record: failed. ${JSON.stringify(kept ?? null).slice(0, 200)}`);
  }
  await query(s.c, s.ref, "drop schema if exists okb_setup cascade;");
}

/** The owner as OKB holds them: their actor id and email, or null before first-administrator.sql. */
export async function ownerActor(s) {
  const [row] = await query(s.c, s.ref, "select a.actor_id, p.email from okb_setup.person p join okb.actor a using (auth_user_id) where p.role = 'owner'");
  return row ?? null;
}

/** Supabase's own schemas and OKB's, whose tables a project Big Puffin may set up in can hold. */
export const OWN_SCHEMAS = ["pg_catalog", "information_schema", "auth", "storage", "realtime", "extensions", "graphql", "graphql_public", "vault", "net",
  "cron", "pgsodium", "pgsodium_masks", "supabase_functions", "supabase_migrations", "pgbouncer", "_realtime", "_analytics", "pgmq", "pgtle",
  "okb", "okb_private", "okb_storage", "okb_task", "okb_tests", "okb_setup", "file_search"];

/**
 * The tables a project holds outside Supabase's own schemas and OKB's, such as an app's: their count, and up to three of
 * their names. A project an app already uses is never set up in, since the connector's settings would change its sign-in.
 */
export async function otherTables(c, ref) {
  const [row] = await query(c, ref, `select count(*)::int as n, coalesce(jsonb_agg(t.name) filter (where t.k <= 3), '[]'::jsonb) as names from (
 select format('%I.%I', n.nspname, c.relname) as name, row_number() over (order by n.nspname, c.relname) as k
 from pg_class c join pg_namespace n on n.oid = c.relnamespace
 where c.relkind in ('r', 'p') and n.nspname not like 'pg\\_%' and n.nspname not in (${OWN_SCHEMAS.map(literal).join(", ")})) t;`);
  return { count: row?.n ?? 0, names: row?.names ?? [] };
}
