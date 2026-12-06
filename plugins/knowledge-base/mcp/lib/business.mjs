// A business's project address and publishable key, found by its short name, its slug, from Big Puffin's connector. The
// connector's sign-in page for the business, https://mcp.bigpuffin.dev/<slug>/sign-in/, already publishes both, with the
// business's name, in its config.js, for the page's own sign-in form: they are public values, and the publishable key opens
// nothing without a person's password. So a person signing in on a new computer gives only their email and the business's
// short name, and types their password at the sign-in's hidden prompt.
import process from "node:process";
import { projectUrl } from "./session.mjs";
import { connectorOrigin } from "./system.mjs";

/** Big Puffin's connector. OKB_CONNECTOR_URL may name another on this computer alone, such as a stand-in, for a test. */
export const connectorBase = (env = process.env) => connectorOrigin(env);

// The connector's rule for a slug, as workers/connector/src/slug.ts holds it.
const SLUG = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
const RESERVED = ["api", "start", "chat", "slack"];

/**
 * The slug a person typed, which may be the short name alone, or the connector's address for the business with it, such as
 * https://mcp.bigpuffin.dev/acme or that address's sign-in page. Null when it is neither.
 */
export function businessSlug(typed) {
  let text = String(typed ?? "").trim();
  const address = /^(?:https?:\/\/)?mcp\.bigpuffin\.dev\/([^/?#]+)/i.exec(text);
  if (address) text = address[1];
  text = text.toLowerCase();
  return text.length >= 2 && text.length <= 40 && SLUG.test(text) && !RESERVED.includes(text) ? text : null;
}

/** The business's details from the sign-in page's config.js, as the connector writes it: window.BIGPUFFIN = {...}; */
export function parseConfig(text) {
  const found = /^window\.BIGPUFFIN = (\{.*\});\s*$/s.exec(String(text));
  if (!found) return null;
  let config;
  try { config = JSON.parse(found[1]); } catch { return null; }
  const url = projectUrl(config?.url);
  if (!url || typeof config.key !== "string" || !config.key || typeof config.name !== "string") return null;
  return { url, key: config.key, name: config.name };
}

/**
 * The business's project address, publishable key and name, read from the connector. Throws one sentence the person can act
 * on: no business with that short name, or the connector could not be reached.
 */
export async function findBusiness(typed, { env = process.env, fetchImpl = fetch } = {}) {
  const slug = businessSlug(typed);
  if (!slug) throw new Error(`${typed} is not a business's short name. It is the last part of your business's Big Puffin address, https://mcp.bigpuffin.dev/<short name>. An administrator can tell you it.`);
  const address = `${connectorBase(env)}/${slug}/sign-in/config.js`;
  let res;
  try { res = await fetchImpl(address, { redirect: "error", signal: AbortSignal.timeout(15_000) }); }
  catch (err) { throw new Error(`Big Puffin's connector could not be reached at ${connectorBase(env)}: ${err?.cause?.code ?? err?.message ?? err}. Check this computer is online, and run it again.`); }
  if (res.status === 404) throw new Error(`No business uses Big Puffin under the short name ${slug}. Check it with an administrator.`);
  if (!res.ok) throw new Error(`Big Puffin's connector answered ${res.status} for ${slug}. Run it again in a minute, or email support@bigpuffin.dev.`);
  const business = parseConfig(await res.text());
  if (!business) throw new Error(`Big Puffin's connector gave no project for ${slug}. Email support@bigpuffin.dev.`);
  return { slug, ...business };
}
