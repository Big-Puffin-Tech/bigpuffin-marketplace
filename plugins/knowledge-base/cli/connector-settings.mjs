// Makes the five settings Big Puffin's connector needs in a business's Supabase project, through Supabase's
// Management API, with a personal access token the owner pastes at a hidden prompt. The token is used for
// this run only: it never goes on a command line, into an environment variable, a file or a log, and is
// never printed.
//
//   node bigpuffin.mjs connector-settings --url <project URL> --slug <slug>
//
// The five settings: the project signs its tokens with an asymmetric key, ES256 or RS256. The OAuth server is
// on, with dynamic OAuth apps. Its authorization path is /oauth/consent. The Site URL is
// https://mcp.bigpuffin.dev/<slug>/sign-in/. Public sign-up is off.
//
// The signing key is switched in two runs, as Supabase's guide "JWT Signing Keys" gives a safe rotation.
// Supabase throttles a key's state changes for about 5 minutes, and caches a project's published keys for up
// to about 20 minutes. So the first run imports the legacy JWT secret as the key in use, if it is not yet,
// and creates an ES256 key on standby. It exits 3, "run again later". A run 20 minutes later puts the standby
// key in use. The legacy secret becomes a previously used key, so tokens it signed stay valid until they
// expire. When Supabase answers that the change is throttled, the run exits 3 too. Exit 0 means all five
// settings hold, and 1 that one failed.
//
// It calls Supabase through management.mjs, which also says when OKB_TEST_MANAGEMENT_API names a stand-in.
import { stdout, stderr } from "node:process";
import { API, apiBase, askHidden, managementClient } from "./management.mjs";
import { AGAIN, AUTHORIZATION_PATH, connectorSettings as fiveSettings, siteUrl } from "./setup-steps.mjs";
export { AGAIN, AUTHORIZATION_PATH, siteUrl };

export { API, apiBase };

export const CONNECTOR_SETTINGS_USAGE = `Usage: node bigpuffin.mjs connector-settings --url <project URL> --slug <slug>

connector-settings makes the five settings Big Puffin's connector needs in your business's Supabase project.
It asks for a Supabase access token, which you make at https://supabase.com/dashboard/account/tokens.
Name it, choose the shortest expiry, choose Organization under Resource access, and keep Full access. Delete it
on that page once every line says done.

The signing key takes two runs, 20 minutes apart. The first run says when to run it again, and exits 3.

--url is your project's address, https://<project reference>.supabase.co.
--slug is your business's short name in Big Puffin's connector's address, https://mcp.bigpuffin.dev/<slug>.`;

export const TOKEN_PAGE = "https://supabase.com/dashboard/account/tokens";
/** The options every prompt for the token gives: the token is made for one run, in the organisation that holds the project. */
export const TOKEN_OPTIONS = "Name it, choose the shortest expiry, choose Organization under Resource access, and keep Full access.";
const PROJECT_URL = /^https:\/\/([a-z]{20})\.supabase\.co\/?$/;
const SLUG = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;

/** The command line's --url and --slug, checked. Throws a plain sentence for anything else. */
export function options(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const word = argv[i];
    if (word !== "--url" && word !== "--slug") throw new Error(`${word} is not an option of connector-settings.`);
    if (argv[i + 1] === undefined) throw new Error(`${word} needs a value.`);
    out[word.slice(2)] = argv[++i];
  }
  if (out.url === undefined || out.slug === undefined) throw new Error("connector-settings needs --url and --slug.");
  const ref = PROJECT_URL.exec(out.url)?.[1];
  if (!ref) throw new Error(`${out.url} is not a Supabase project's address, such as https://abcdefghijklmnopqrst.supabase.co.`);
  if (!SLUG.test(out.slug) || out.slug.length < 2 || out.slug.length > 40)
    throw new Error(`${out.slug} is not a short name. It is lower-case words and numbers joined by hyphens, from 2 to 40 characters.`);
  return { ref, slug: out.slug };
}

/**
 * Makes the five settings with token, and returns { code, lines }, as setup-steps.mjs's connectorSettings does. bigpuffin setup
 * --owner passes its own client as api, which already holds the token.
 */
export async function makeSettings({ ref, slug }, token, base = apiBase(), api = managementClient(token, base)) {
  return await fiveSettings(api, { ref, slug }, message => `Supabase refused the token: ${message}. Make a new one at ${TOKEN_PAGE}, and run this again.`);
}

/** The command: checks its options, asks for the token, makes the settings and prints a line for each. Returns the exit code. */
export async function connectorSettings(argv) {
  let given;
  try { given = options(argv); }
  catch (err) { stderr.write(`${err instanceof Error ? err.message : err}\n${CONNECTOR_SETTINGS_USAGE}\n`); return 2; }
  // A stand-in named by OKB_TEST_MANAGEMENT_API is said before the prompt, so a token is never pasted for it unseen.
  const base = apiBase();
  if (base !== API) stdout.write(`This run talks to a test stand-in at ${base}, not to Supabase. Paste no real token.\n`);
  stdout.write(`Make a Supabase access token at ${TOKEN_PAGE}. ${TOKEN_OPTIONS} Paste it here, and delete it on that page once every line says done.\n`);
  let token;
  try { token = await askHidden("Supabase access token: "); }
  catch (err) { stderr.write(`Stopped: ${err instanceof Error ? err.message : err}\n`); return 1; }
  if (!token) { stderr.write("No token was pasted. Run this again, and paste the token at the prompt.\n"); return 1; }
  const { code, lines } = await makeSettings(given, token, base);
  token = undefined;
  stdout.write(lines.map(line => `${line}\n`).join(""));
  return code;
}
