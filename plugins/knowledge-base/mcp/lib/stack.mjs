// The knowledge-base plugin's stack tools, on records read with okb_get_record into the agent folder:
//
// - fitStack(profile, catalogue): the catalogue's options that fit a brand's business profile, part by part, ranked by
//   their estimated monthly cost at the profile's volume, each with the reasons it fits, and each option left out with
//   why. The assistant plugin's stack skill recommends from it alone.
// - fillRoutine(model, profile, answers): a payload of one of Big Puffin's routines with each setting that names a profile
//   value filled in from the profile, and each setting that asks a question filled from the creator's answer, for the
//   brand's own copy, which the creator approves.
// - fillMasterLists(lists, profile, catalogue, chosen): Big Puffin's starter master lists for the brand's chosen systems, each
//   as okb_propose_master's arguments, for the creator to approve.
//
// The profile is a model record whose graph holds one `business` node, as the business analyst's brand interview saves
// it. The catalogue is the model record "Stack catalogue" in the Guides scope, whose graph holds one `stack_part` node for
// each part of the stack and one `stack_option` node for each option, with a `part_of` edge to its part, as
// scripts/load-catalogue.mjs saves it from the assistant plugin's catalogue/stack.json.

/** The profile values an option is fitted against, as the brand interview saves them on the business node. */
export const PROFILE_FIELDS = ["brand", "regions", "monthly_orders", "average_price", "currency", "product_kinds", "monthly_budget"];
/** Each region's currency. An option's costs are in its region's currency. */
export const CURRENCY = { UK: "GBP", US: "USD" };
/** The units an option's cost may have. */
export const COST_UNITS = ["month", "year", "order", "percent_of_sale", "quote"];

const nodesOf = record => record?.version?.payload?.graph?.nodes ?? record?.payload?.graph?.nodes ?? record?.graph?.nodes;
const edgesOf = record => record?.version?.payload?.graph?.edges ?? record?.payload?.graph?.edges ?? record?.graph?.edges ?? [];
const isNumber = v => typeof v === "number" && Number.isFinite(v);
const money = (n, currency) => `${currency === "GBP" ? "£" : currency === "USD" ? "$" : `${currency} `}${(Math.round(n * 100) / 100).toFixed(2)}`;

/** The business node's values the fit reads, or a refusal naming each one missing or unreadable. */
export function profileValues(record, region = null) {
  const nodes = nodesOf(record);
  if (!Array.isArray(nodes)) return { ok: false, problem: "The profile file does not hold a model record's graph. Read the business profile with okb_get_record and result_file." };
  const business = nodes.filter(n => n?.type === "business");
  if (business.length !== 1) return { ok: false, problem: `The profile's graph holds ${business.length} business nodes, and needs one.` };
  const a = business[0].attributes ?? {};
  const problems = [];
  const regions = Array.isArray(a.regions) ? a.regions.map(String) : [];
  if (!regions.length || regions.some(r => !CURRENCY[r])) problems.push(`regions must list UK, US or both, and holds ${JSON.stringify(a.regions ?? null)}`);
  if (!Number.isInteger(a.monthly_orders) || a.monthly_orders < 0) problems.push(`monthly_orders must be a whole number of orders a month, and is ${JSON.stringify(a.monthly_orders ?? null)}`);
  if (!isNumber(a.average_price) || a.average_price <= 0) problems.push(`average_price must be a price above 0, and is ${JSON.stringify(a.average_price ?? null)}`);
  if (a.product_kinds !== undefined && !Array.isArray(a.product_kinds)) problems.push("product_kinds must be a list");
  if (a.monthly_budget !== undefined && a.monthly_budget !== null && !isNumber(a.monthly_budget)) problems.push("monthly_budget must be a number or null");
  if (region !== null && !regions.includes(region)) problems.push(`the profile sells in ${regions.join(" and ") || "no region"}, not ${region}`);
  if (region === null && regions.length > 1) problems.push(`the profile sells in ${regions.join(" and ")}: name one region, and fit each region in turn`);
  if (problems.length) return { ok: false, problem: `The business profile cannot be fitted: ${problems.join("; ")}.` };
  const chosen = region ?? regions[0];
  const currency = CURRENCY[chosen];
  if (regions.length === 1 && a.currency !== undefined && a.currency !== currency) return { ok: false, problem: `The profile's currency is ${a.currency}, and ${chosen}'s is ${currency}. Correct the profile first.` };
  return { ok: true, values: { brand: String(a.brand ?? business[0].label ?? ""), region: chosen, currency, monthly_orders: a.monthly_orders, average_price: a.average_price,
    product_kinds: (a.product_kinds ?? []).map(k => String(k).toLowerCase()), monthly_budget: a.monthly_budget ?? null } };
}

/** The catalogue's parts and options, or a refusal. */
export function catalogueOf(record) {
  const nodes = nodesOf(record);
  if (!Array.isArray(nodes)) return { ok: false, problem: "The catalogue file does not hold a model record's graph. Read \"Stack catalogue\" in the Guides scope with okb_get_record and result_file." };
  const parts = nodes.filter(n => n?.type === "stack_part");
  const byId = new Map(nodes.map(n => [n.id, n]));
  const partOf = new Map(edgesOf(record).filter(e => e?.type === "part_of" && byId.get(e.target)?.type === "stack_part").map(e => [e.source, e.target]));
  const options = nodes.filter(n => n?.type === "stack_option").map(n => ({ id: n.id, label: n.label, part: partOf.get(n.id) ?? null, ...(n.attributes ?? {}) }));
  if (!parts.length || !options.length) return { ok: false, problem: "The catalogue holds no parts or no options." };
  const loose = options.filter(o => !o.part);
  if (loose.length) return { ok: false, problem: `The catalogue's options ${loose.map(o => o.id).join(", ")} are part of no part.` };
  return { ok: true, parts: parts.map(p => ({ code: p.id, name: p.label, ...(p.attributes ?? {}) })), options };
}

/** An option's estimated monthly cost at the profile's volume, in its currency, and how it was worked out. Null for a
 * cost only given on request. */
export function monthlyCost(option, values) {
  let total = 0, fixed = 0, from = false;
  const workings = [];
  for (const c of option.costs ?? []) {
    if (c.unit === "quote") return { amount: null, fixed: null, from: false, workings: ["priced on request"] };
    if (!COST_UNITS.includes(c.unit)) return { amount: null, fixed: null, from: false, workings: [`a cost per ${c.unit}, which the fit cannot read`] };
    if (c.from) from = true;
    if (c.unit === "month") { total += c.amount; fixed += c.amount; workings.push(`${c.from ? "from " : ""}${money(c.amount, option.currency)} a month`); }
    if (c.unit === "year") { total += c.amount / 12; fixed += c.amount / 12; workings.push(`${money(c.amount, option.currency)} a year, ${money(c.amount / 12, option.currency)} a month`); }
    if (c.unit === "order") { total += c.amount * values.monthly_orders; workings.push(`${c.from ? "from " : ""}${money(c.amount, option.currency)} an order × ${values.monthly_orders}`); }
    if (c.unit === "percent_of_sale") {
      const each = values.average_price * c.percent / 100 + (c.fixed ?? 0);
      total += each * values.monthly_orders;
      workings.push(`${c.percent}%${c.fixed ? ` + ${money(c.fixed, option.currency)}` : ""} of a ${money(values.average_price, option.currency)} sale × ${values.monthly_orders}`);
    }
  }
  return { amount: Math.round(total * 100) / 100, fixed: Math.round(fixed * 100) / 100, from, workings };
}

/** Why an option fits the profile, or why it is left out. */
export function judge(option, values) {
  const why = [], out = [];
  const regions = option.regions ?? [];
  if (regions.includes(values.region)) why.push(`serves ${values.region}`); else out.push(`serves ${regions.join(" and ") || "no region"}, not ${values.region}`);
  if (option.currency && option.currency !== values.currency) out.push(`is priced in ${option.currency}, not ${values.currency}`);
  const orders = option.monthly_orders ?? {};
  const fitsOrders = (orders.min ?? 0) <= values.monthly_orders && (orders.max === undefined || orders.max === null || values.monthly_orders <= orders.max);
  const range = `${orders.min ?? 0} to ${orders.max ?? "any number of"} orders a month`;
  if (fitsOrders) why.push(`suits ${range}, and the brand expects ${values.monthly_orders}`); else out.push(`suits ${range}, and the brand expects ${values.monthly_orders}`);
  const price = option.price_range ?? {};
  const fitsPrice = (price.min ?? 0) <= values.average_price && (price.max === undefined || price.max === null || values.average_price <= price.max);
  const priceRange = `${money(price.min ?? 0, values.currency)} to ${price.max === undefined || price.max === null ? "any price" : money(price.max, values.currency)}`;
  if (fitsPrice) why.push(`suits an average sale of ${priceRange}, and the brand's is ${money(values.average_price, values.currency)}`);
  else out.push(`suits an average sale of ${priceRange}, and the brand's is ${money(values.average_price, values.currency)}`);
  const kinds = (option.product_kinds ?? []).map(k => String(k).toLowerCase());
  if (kinds.length) {
    const shared = kinds.filter(k => values.product_kinds.includes(k));
    if (shared.length) why.push(`takes ${shared.join(", ")}`);
    else out.push(`takes ${kinds.join(", ")}, and the brand sells ${values.product_kinds.join(", ") || "no kind named"}`);
  } else why.push("takes any kind of product");
  return out.length ? { fits: false, why: out } : { fits: true, why };
}

/**
 * The options that fit the profile, part by part, ranked: those a Big Puffin connector covers first, since Big Puffin's
 * starter routines run on them, then by estimated monthly cost, with those priced on request last, then by id. Each part
 * lists the options left out, with why. The first option of each part is the recommendation. With a budget, the first
 * options' fixed monthly costs, their plans, are set against it, and so is the whole, with the costs that grow with each
 * sale, card fees and postage. chosen, { "<part>": "<option id>" }, holds the creator's choices so far: an option that
 * needs another part's vendor, such as a payment service that works only with one storefront, is left out when the brand
 * chose another, and goes after the rest until it chooses. An option a connector covers that comes before a cheaper one
 * says so in its why. A cost the vendor gives as "from" is cost_is_from.
 */
export function fitStack(profileRecord, catalogueRecord, region = null, chosen = {}) {
  const profile = profileValues(profileRecord, region);
  if (!profile.ok) return profile;
  const catalogue = catalogueOf(catalogueRecord);
  if (!catalogue.ok) return catalogue;
  const values = profile.values;
  const byId = new Map(catalogue.options.map(o => [o.id, o]));
  for (const [part, id] of Object.entries(chosen ?? {})) {
    if (byId.get(id)?.part !== part) return { ok: false, problem: `chosen names ${id} for ${part}, which is not one of the catalogue's options for that part.` };
  }
  // The vendor each part's choice is from: the creator's, or else the first that fits, as each part is fitted in turn.
  const vendorOf = {};
  const parts = catalogue.parts.map(part => {
    const fits = [], left_out = [];
    for (const option of catalogue.options.filter(o => o.part === part.code)) {
      const verdict = judge(option, values);
      const need = option.needs;
      if (verdict.fits && need?.part && chosen?.[need.part] && byId.get(chosen[need.part])?.vendor !== need.vendor) {
        verdict.fits = false;
        verdict.why = [`needs a ${need.vendor} ${need.part}, and the brand chose ${byId.get(chosen[need.part]).vendor}`];
      }
      if (!verdict.fits) { left_out.push({ id: option.id, vendor: option.vendor, product: option.product, why: verdict.why }); continue; }
      if (need?.part) verdict.why.push(`needs a ${need.vendor} ${need.part}`);
      const cost = monthlyCost(option, values);
      fits.push({ id: option.id, vendor: option.vendor, product: option.product, why: verdict.why, monthly_cost: cost.amount, fixed_monthly_cost: cost.fixed, cost_is_from: cost.from === true, currency: values.currency,
        workings: cost.workings, connector: option.connector ?? null, sign_up: option.sign_up ?? null, referral_fee: option.referral_fee === true,
        needs: need ?? null, read_on: option.read_on ?? null, source: option.source ?? null, ...(option.note ? { note: option.note } : {}) });
    }
    // An option whose need the part it names does not meet so far goes after the rest.
    const unmet = f => f.needs?.part ? (vendorOf[f.needs.part] === f.needs.vendor ? 0 : 1) : 0;
    fits.sort((a, b) => unmet(a) - unmet(b) || (a.connector === null) - (b.connector === null) || (a.monthly_cost === null) - (b.monthly_cost === null)
      || (a.monthly_cost ?? 0) - (b.monthly_cost ?? 0) || a.id.localeCompare(b.id));
    // Say why an option a connector covers comes before a cheaper one.
    for (const f of fits) {
      const cheaper = fits.find(o => o !== f && !o.connector && o.monthly_cost !== null && (f.monthly_cost === null || o.monthly_cost < f.monthly_cost));
      if (f.connector && cheaper) f.why.push(`comes before ${cheaper.vendor} ${cheaper.product}, which costs less, because Big Puffin's connector covers it and the starter routines run on it`);
    }
    vendorOf[part.code] = byId.get(chosen?.[part.code])?.vendor ?? fits[0]?.vendor ?? null;
    return { part: part.code, name: part.name, required: part.required !== false, fits, left_out };
  });
  const firsts = parts.map(p => byId.has(chosen?.[p.part]) ? p.fits.find(f => f.id === chosen[p.part]) : p.fits[0]).filter(Boolean);
  const sum = key => Math.round(firsts.reduce((s, f) => s + (f[key] ?? 0), 0) * 100) / 100;
  const total = sum("monthly_cost"), fixed = sum("fixed_monthly_cost");
  const priced = firsts.every(f => f.monthly_cost !== null);
  return { ok: true, profile: values, parts, unfilled: parts.filter(p => p.required && !p.fits.length).map(p => p.part),
    first_choices: { monthly_cost: total, fixed_monthly_cost: fixed, per_sale_cost: Math.round((total - fixed) * 100) / 100, currency: values.currency, all_priced: priced,
      any_from: firsts.some(f => f.cost_is_from),
      ...(values.monthly_budget === null ? {} : { monthly_budget: values.monthly_budget, over_budget: fixed > values.monthly_budget, over_budget_with_sales: total > values.monthly_budget }) } };
}

/** One setting's value from the profile: `{"profile": "<field>"}`, with an optional `per`, a number the value is divided
 * by, `times`, `round` (up, down or near) and `min`. A value the profile holds empty, a skipped question, is refused.
 * Returns { ok, value } or a refusal. */
export function settingFrom(spec, business) {
  const field = spec.profile;
  if (!Object.hasOwn(business, field)) return { ok: false, problem: `the profile has no ${field}` };
  let value = business[field];
  // A question the creator skipped in the brand interview stays empty in the profile, and is never copied as a value.
  if (value === null || value === undefined || (typeof value === "string" && !value.trim()) || (Array.isArray(value) && !value.length))
    return { ok: false, problem: `the profile's ${field} is empty, since the brand interview skipped it` };
  if (spec.per !== undefined || spec.times !== undefined || spec.round !== undefined || spec.min !== undefined) {
    if (!isNumber(value)) return { ok: false, problem: `the profile's ${field} is not a number` };
    if (spec.per !== undefined) value /= spec.per;
    if (spec.times !== undefined) value *= spec.times;
    if (spec.round === "up") value = Math.ceil(value);
    if (spec.round === "down") value = Math.floor(value);
    if (spec.round === "near") value = Math.round(value);
    if (spec.min !== undefined) value = Math.max(spec.min, value);
  }
  return { ok: true, value };
}

/** A value at a dotted path of an object, such as "sign_up.urls", or undefined. */
const atPath = (object, path) => String(path).split(".").reduce((v, k) => (v && typeof v === "object" ? v[k] : undefined), object);

/** Whether a step's `when` holds for the option: `{"option": "<path>"}` holds where the option's value there is set, with
 * `is`, where it equals it, and with `not`, where it differs. A list holds where each of its conditions holds. A step with
 * no `when` always holds. */
const holds = (when, option) => {
  if (Array.isArray(when)) return when.every(w => holds(w, option));
  if (!when || typeof when !== "object") return true;
  const value = atPath(option, when.option);
  if (Object.hasOwn(when, "is")) return value === when.is;
  if (Object.hasOwn(when, "not")) return value !== when.not;
  return value !== undefined && value !== null && value !== "";
};

/** An option's name for people: its vendor and product, or the product alone where it already starts with the vendor's
 * name, such as "Shopify Payments on Basic". */
export const systemName = o => String(o.product ?? "").toLowerCase().startsWith(String(o.vendor ?? "").toLowerCase()) ? o.product : `${o.vendor} ${o.product}`;

/**
 * A routine payload for the brand's own copy: the model's payload with each activity's settings that name a profile
 * value filled in, each that asks a question, `{"ask": "<question>"}`, filled from answers under "<step>.<setting>", and
 * every other attribute as the model holds it. A routine node's `fills` are recorded on the routine
 * node as `filled_from`, the profile's record and version.
 *
 * Big Puffin's one sign-up routine is filled once for each chosen system, from its catalogue option: each setting
 * `{"option": "<path>"}` takes the option's value there, such as `sign_up.urls`, and `system` is its name, as systemName gives it.
 * A step whose `when` does not hold for the option, such as connecting an account where no Big Puffin connector covers the
 * system, is left out, and the steps either side of it are joined. The routine node is named "Signing up for <system>",
 * the copy's title. Returns { ok, payload, filled, title } or a refusal naming each setting that cannot be filled.
 */
export function fillRoutine(modelRecord, profileRecord, answers = {}, region = null, option = null) {
  const payload = modelRecord?.version?.payload ?? modelRecord?.payload ?? null;
  if (!payload?.graph?.nodes) return { ok: false, problem: "The routine file does not hold a model record's graph. Read the routine with okb_get_record and result_file." };
  const business = (nodesOf(profileRecord) ?? []).filter(n => n?.type === "business");
  if (business.length !== 1) return { ok: false, problem: "The profile file holds no single business node." };
  const attrs = business[0].attributes ?? {};
  const filled = [], problems = [], asked = new Set();
  const isSpec = v => v && typeof v === "object" && !Array.isArray(v);
  // A setting's value, with each profile value and each answer filled in, at any depth.
  // A catalogue loaded before the sign-up routine named each option's routine by its title, and holds no pages.
  if (option && (!option.sign_up || typeof option.sign_up !== "object")) return { ok: false, problem: `The stack catalogue in the Guides scope is older than this routine: its option ${option.id} has no sign-up page. Big Puffin loads the new catalogue once its owner approves it. Until then the creator signs up by hand.` };
  const opt = option ? { ...option, system: systemName(option) } : null;
  const fill = (value, node, step, key) => {
    // A value from the catalogue option the copy is for.
    if (isSpec(value) && typeof value.option === "string" && Object.keys(value).length === 1) {
      if (!opt) { problems.push(`step ${step} ${node.label}: ${key}: the routine is filled from a catalogue option, so give the catalogue and the option's id`); return null; }
      const got = atPath(opt, value.option);
      if (got === undefined || got === null || got === "") { problems.push(`step ${step} ${node.label}: ${key}: the option ${opt.id} has no ${value.option}`); return null; }
      filled.push({ step, label: node.label, setting: key, from: `option.${value.option}`, value: got });
      return got;
    }
    // The region the copy is for: the one the recommendation was fitted for, or the profile's only one.
    if (isSpec(value) && value.region === true) {
      const listed = Array.isArray(attrs.regions) ? attrs.regions.map(String) : [];
      const chosen = region ?? (listed.length === 1 ? listed[0] : null);
      if (!chosen) { problems.push(`step ${step} ${node.label}: ${key}: the profile sells in ${listed.join(" and ") || "no region"}, so name the region this copy is for`); return null; }
      if (!listed.includes(chosen)) { problems.push(`step ${step} ${node.label}: ${key}: the profile does not sell in ${chosen}`); return null; }
      filled.push({ step, label: node.label, setting: key, from: "region", value: chosen });
      return chosen;
    }
    if (isSpec(value) && typeof value.profile === "string") {
      const got = settingFrom(value, attrs);
      if (!got.ok) { problems.push(`step ${step} ${node.label}: ${key}: ${got.problem}`); return null; }
      filled.push({ step, label: node.label, setting: key, from: value.profile, value: got.value });
      return got.value;
    }
    if (isSpec(value) && typeof value.ask === "string") {
      const answer = answers?.[`${step}.${key}`] ?? answers?.[value.ask];
      if (answer === undefined || answer === null || answer === "") { asked.add(value.ask); return null; }
      filled.push({ step, label: node.label, setting: key, from: "answer", value: answer });
      return answer;
    }
    if (Array.isArray(value)) return value.map((v, i) => fill(v, node, step, `${key}.${i}`));
    if (isSpec(value)) return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, fill(v, node, step, `${key}.${k}`)]));
    return value;
  };
  // Each step whose `when` does not hold for the option is left out, with its edges; a flow into it is joined to each flow
  // out of it that has no label, so the steps either side follow one another.
  const conditional = payload.graph.nodes.filter(n => n?.attributes?.when);
  if (conditional.length && !opt) return { ok: false, problem: "The routine is filled from a catalogue option: give catalogue_file, the stack catalogue, and option_id, the chosen option's id." };
  const dropped = new Set(conditional.filter(n => !holds(n.attributes.when, opt)).map(n => n.id));
  let edges = payload.graph.edges ?? [];
  for (const id of dropped) {
    const into = edges.filter(e => e.type === "flow" && e.target === id), out = edges.filter(e => e.type === "flow" && e.source === id && !e.attributes?.label);
    const joined = into.flatMap(a => out.filter(b => !edges.some(e => e.type === "flow" && e.source === a.source && e.target === b.target))
      .map(b => ({ id: `${a.id}-${b.id}`, source: a.source, target: b.target, type: "flow", attributes: { ...(a.attributes ?? {}) } })));
    edges = [...edges.filter(e => e.source !== id && e.target !== id), ...joined];
  }
  const nodes = payload.graph.nodes.filter(n => !dropped.has(n.id)).map(node => {
    const settings = node?.attributes?.settings;
    const { when, ...attributes } = node.attributes ?? {};
    if (node.type !== "activity" || !isSpec(settings)) return when ? { ...node, attributes } : node;
    const step = attributes.reference ?? node.id;
    const next = Object.fromEntries(Object.entries(settings).map(([key, value]) => [key, fill(value, node, step, key)]));
    // The page opened is the one for the copy's region: an option with no page for it is refused.
    if (opt && isSpec(next.urls) && typeof next.region === "string" && !next.urls[next.region]) problems.push(`step ${step} ${node.label}: urls: the option ${opt.id} has no sign-up page for ${next.region}`);
    return { ...node, attributes: { ...attributes, settings: next } };
  });
  if (problems.length || asked.size) {
    const parts = [...problems, ...[...asked].map(q => `the creator has not answered "${q}"`)];
    return { ok: false, problem: `These settings cannot be filled: ${parts.join("; ")}. Ask each question once, and give each answer in answers under the question's own words.`, questions: [...asked] };
  }
  const source = profileRecord?.version ? { record_id: profileRecord.record_id ?? profileRecord.version.record_id, version_id: profileRecord.version.version_id } : null;
  const title = opt ? `Signing up for ${opt.system}` : null;
  const named = n => (opt ? { ...n, label: title, attributes: { ...n.attributes, name: `sign-up-${opt.id}`, option: opt.id } } : n);
  const out = { ...payload, model_kind: "proposed_target", graph: { ...payload.graph, edges, nodes: nodes.map(n => n.type === "routine" ? named(source ? { ...n, attributes: { ...n.attributes, filled_from: source } } : n) : n) } };
  return { ok: true, payload: out, filled, ...(title ? { title } : {}) };
}

/** The channels a brand may sell through, as the brand interview saves them on the business node. */
export const CHANNELS = ["direct", "wholesale", "marketplaces"];

/**
 * Big Puffin's starter master lists for a brand, each as the arguments of okb_propose_master: the record "Starter master
 * lists", read from the Guides scope, whose graph holds one `master_list` node for each list, filled for the brand's
 * profile and the options it chose from the catalogue. A list whose `when` names channels is the brand's only when its
 * profile's channels hold one of them; otherwise it is left out, with why. Each part the list keeps a code for gives a
 * source, read through the chosen option's Big Puffin connector, where the list has one for it, or a text field for the
 * code, kept by hand. A source names the account the business connected, from accounts, keyed by connector. add holds
 * fields the creator adds to a list, keyed by its table. Returns { ok, proposals, left_out } or a refusal with questions.
 */
export function fillMasterLists(listsRecord, profileRecord, catalogueRecord, chosen = {}, accounts = {}, add = {}) {
  const lists = (nodesOf(listsRecord) ?? []).filter(n => n?.type === "master_list").map(n => n.attributes ?? {});
  if (!lists.length) return { ok: false, problem: "The lists file holds no master_list nodes. Read \"Starter master lists\" in the Guides scope with okb_get_record and result_file." };
  const business = (nodesOf(profileRecord) ?? []).filter(n => n?.type === "business");
  if (business.length !== 1) return { ok: false, problem: "The profile file holds no single business node." };
  const attrs = business[0].attributes ?? {};
  const catalogue = catalogueOf(catalogueRecord);
  if (!catalogue.ok) return catalogue;
  const options = new Map(catalogue.options.map(o => [o.id, o]));
  const problems = [], asked = new Set(), proposals = [], left_out = [];
  for (const [part, id] of Object.entries(chosen ?? {})) if (!options.has(id)) problems.push(`the catalogue has no option ${id} for ${part}`);
  for (const table of Object.keys(add ?? {})) if (!lists.some(l => l.table === table)) problems.push(`there is no starter list ${table} to add fields to`);
  const channels = attrs.channels;
  for (const list of lists) {
    const when = list.when ?? { always: true };
    if (Array.isArray(when.channels_any)) {
      // A brand that skipped the question has no channels: its customer list is never guessed.
      if (!Array.isArray(channels) || !channels.length) { asked.add("Where does the brand sell: its own online shop, wholesale to other shops, on marketplaces, or more than one?"); continue; }
      if (!channels.some(c => when.channels_any.includes(c))) { left_out.push({ table: list.table, why: list.otherwise ?? "The brand's channels do not need it." }); continue; }
    }
    const fields = [...(list.fields ?? []), ...(Array.isArray(add?.[list.table]) ? add[list.table] : [])];
    const sources = [];
    for (const [codePart, code] of Object.entries(list.codes ?? {})) {
      const option = options.get(chosen?.[codePart]);
      if (!option) continue;
      const system = `${option.vendor} ${option.product}`;
      const template = option.connector ? list.sources?.[option.connector] : null;
      if (template) {
        const account = accounts?.[option.connector];
        if (!account) { asked.add(`What name did the business give its ${option.vendor} account when an administrator connected it?`); continue; }
        const { part: _p, ...source } = template;
        sources.push({ system: option.connector, account: String(account).toLowerCase(), ...source });
      } else {
        fields.push({ field: code.field, type: "text", required: false,
          meaning: `${String(code.meaning).replace("{system}", system)} It is kept by hand, since no Big Puffin connector reads it.` });
      }
    }
    proposals.push({ table: list.table, meaning: list.meaning, fields, sources, reason: `Big Puffin's starter master list, for ${attrs.brand ?? business[0].label ?? "the brand"}` });
  }
  if (problems.length || asked.size) {
    const parts = [...problems, ...[...asked].map(q => `the creator has not answered "${q}"`)];
    return { ok: false, problem: `The starter master lists cannot be filled: ${parts.join("; ")}.`, questions: [...asked] };
  }
  return { ok: true, proposals, left_out };
}
