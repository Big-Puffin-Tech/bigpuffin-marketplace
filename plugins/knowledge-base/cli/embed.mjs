// bigpuffin embed: makes file search's vectors on this computer, as the person signed in, for the parts of files in the
// scopes where they may open files and add or change them. The hosted worker takes each file's text and cuts it into parts; this makes each
// part's vector with gte-small, as ../mcp/lib/embedding.mjs loads it, and keeps it in OKB.
//
//   node bigpuffin.mjs embed [--project <ref> --email <email>]
//
// It claims 50 parts at a time with okb_claim_embedding, makes each one's vector, and keeps it with okb_record_embedding,
// or the reason it was not made. It stops when nothing waits, or after 10 minutes, and says how many it made and how many
// still wait. A claim lasts 10 minutes, so a part claimed by a run that stopped waits again after that. upload_file runs
// the same code for the file it uploaded, once the worker has taken the file's text.
import { asVector, DIMENSIONS } from "../mcp/lib/embedding.mjs";

export const EMBED_USAGE = `Usage: node bigpuffin.mjs embed [--project <ref> --email <email>]

embed makes the vectors file search compares a question with, on this computer, for the parts of your business's files
that are waiting for one, in the scopes where you may open files and add or change them. It signs in as you. The first run downloads the
gte-small model and the packages that run it, about 165 MB, once. It stops when nothing waits, or after 10 minutes,
and says how many parts it made a vector for and how many still wait. Until a part has its vector, search finds it by its
words. SUPABASE_PROJECT_REF and SUPABASE_AUTH_EMAIL, set together, stand in for --project and --email. Without
--project, a folder holding an actor file works as the person the file names.`;

/** How many parts one claim takes, and how long a run makes vectors before it stops. */
export const CLAIM_SIZE = 50;
export const TIME_LIMIT_MS = 10 * 60 * 1000;
/** How long upload_file waits for the worker to take an uploaded file's text, how long it then makes vectors, so its tool
 * call stays short, and how often it looks. bigpuffin embed makes the rest. */
export const UPLOAD_WAIT_MS = 2 * 60 * 1000;
export const UPLOAD_EMBED_MS = 60 * 1000;
export const UPLOAD_POLL_MS = 3000;

const message = err => err instanceof Error ? err.message : String(err);
const total = made => made.chunk + made.sentence + made.entity;
const waitingCount = w => (w?.chunks ?? 0) + (w?.sentences ?? 0) + (w?.entities ?? 0);

/**
 * Claims, embeds and records, in that order, until nothing waits or the time limit passes. call(fn, args) runs one OKB
 * function as the person, and model.embed(text) gives a part's 384 numbers. With file, a stored file's id, only that
 * file's parts are claimed, and while the worker has not yet taken its text, the run looks again every pollMs, for up to
 * waitMs. stop(), asked before each claim, names a reason to stop then, such as "battery" from bigpuffin work, or gives
 * null. Returns what it made, failed and passed over, the parts still waiting in the person's scopes, the file's state
 * where one was named, and why it stopped. onMade(n) is told the vectors kept so far after each part.
 */
export async function embedWaiting({ call, model, file = null, limit = CLAIM_SIZE, timeLimitMs = TIME_LIMIT_MS, waitMs = 0,
  pollMs = UPLOAD_POLL_MS, clock = Date.now, sleep = ms => new Promise(done => setTimeout(done, ms)), stop = () => null, onMade = () => {} }) {
  const started = clock();
  const made = { chunk: 0, sentence: 0, entity: 0 };
  let failed = 0, passedOver = 0, stopped = "nothing waits", fileState;
  const over = () => clock() - started >= timeLimitMs;
  outer: for (;;) {
    if (over()) { stopped = "time limit"; break; }
    const why = stop();
    if (why) { stopped = why; break; }
    const claim = await call("okb_claim_embedding", { p_limit: limit, ...(file ? { p_file: file } : {}) });
    const rows = Array.isArray(claim?.claimed) ? claim.claimed : [];
    if (file) fileState = claim?.file ?? null;
    if (!rows.length) {
      // The uploaded file's text is not taken yet: its parts are made once it is.
      if (file && fileState?.state === "waiting" && clock() - started < waitMs) { await sleep(pollMs); continue; }
      if (file && fileState?.state === "waiting") stopped = "text not taken yet";
      break;
    }
    for (const row of rows) {
      if (over()) { stopped = "time limit"; break outer; }
      let vector = null, problem = null;
      try {
        vector = Array.from(await model.embed(row.body));
        if (vector.length !== DIMENSIONS || !vector.every(Number.isFinite)) throw new Error(`The model gave ${vector.length} numbers, not ${DIMENSIONS}.`);
      } catch (err) {
        vector = null;
        problem = `The vector was not made on this computer: ${message(err)}`;
      }
      const kept = await keep(call, row, vector, problem);
      if (kept === "kept") made[row.kind]++;
      else if (kept === "failed") failed++;
      else passedOver++;
      onMade(made.chunk + made.sentence + made.entity);
    }
  }
  const left = await call("okb_claim_embedding", { p_limit: 0 });
  return { embedded: made, failed, passed_over: passedOver, waiting: left?.waiting ?? null, waiting_for_others: left?.waiting_for_others ?? null,
    ...(file ? { file: fileState } : {}),
    stopped, seconds: Math.round((clock() - started) / 1000) };
}

/**
 * One part's vector, or the reason it was not made, kept with okb_record_embedding: "kept", "failed" or "passed over". A
 * vector OKB refuses, such as one not of unit length, is kept as the reason instead. A part OKB no longer lets the person
 * record, because its claim lapsed or they may no longer open its file, or one whose call failed, is passed over, and
 * waits again once its claim's 10 minutes are up. The run goes on with the next part.
 */
async function keep(call, row, vector, problem) {
  const record = (p_embedding, p_error) => call("okb_record_embedding", { p_kind: row.kind, p_id: row.id, p_embedding, ...(p_error ? { p_error } : {}) });
  try {
    const kept = vector ? await record(asVector(vector), null) : await record(null, problem);
    return kept?.recorded !== true ? "passed over" : vector ? "kept" : "failed";
  } catch (err) {
    if (vector && err?.code === "22023") {
      try {
        const kept = await record(null, `OKB refused the vector made on this computer: ${message(err)}`);
        return kept?.recorded === true ? "failed" : "passed over";
      } catch { return "passed over"; }
    }
    return "passed over";
  }
}

/** The runtime that made the vectors, as the run names it. */
export const RUNTIMES = { native: "ONNX Runtime's native build", web: "ONNX Runtime's web build", "stand-in": "the tests' stand-in model" };

/** The run's result in plain words, one line each. */
export function describe(result) {
  const made = total(result.embedded);
  const count = (n, one, many) => `${n} ${n === 1 ? one : many}`;
  const kinds = `${count(result.embedded.chunk, "part", "parts")}, ${count(result.embedded.sentence, "sentence", "sentences")} and ${count(result.embedded.entity, "entity", "entities")}`;
  const on = RUNTIMES[result.runtime] ? ` with ${RUNTIMES[result.runtime]}` : "";
  const lines = [made ? `Made ${made} vectors on this computer in ${result.seconds} s${on}: ${kinds}.` : "Made no vectors: nothing was waiting for one."];
  if (result.failed) lines.push(`${result.failed} could not be made, and wait to be tried again in 10 minutes.`);
  if (result.passed_over) lines.push(`${result.passed_over} were passed over, because their file changed or OKB did not take them; they wait to be tried again in 10 minutes.`);
  const others = waitingCount(result.waiting_for_others);
  if (others) lines.push(`${others} more wait in scopes where you may only read files, for someone who may add or change files there.`);
  const shared = result.waiting?.entities_shared ?? 0;
  if (shared) lines.push(`${shared} things your files name are also named in scopes where you may not change files, so they are found by their words until someone who may change files in all of them runs bigpuffin embed.`);
  const left = waitingCount(result.waiting);
  if (result.stopped === "time limit") lines.push(`Stopped after 10 minutes. ${left} still wait: run bigpuffin embed again to make them.`);
  else lines.push(left ? `${left} still wait, held by another computer or waiting to be tried again.` : "Nothing else waits.");
  return lines;
}

/** bigpuffin embed, as the person run() signs in as. With download(bucket, path), it first reads the text of the
 * files that wait in the person's scopes, as extract.mjs does, so their parts can have vectors too. A project without
 * file search's upgrade 0011-text-on-the-device leaves reading to the hosted worker. Returns the exit code. */
export async function runEmbed({ call, loadModel, download = null, extract = null, say = line => process.stderr.write(`${line}\n`),
  print = line => process.stdout.write(`${line}\n`) }) {
  if (download) {
    try {
      const { extractWaiting, describeText } = extract ?? await import("./extract.mjs");
      const read = await extractWaiting({ call, download });
      if (read.read || read.failed || read.passed_over) for (const line of describeText(read)) print(line);
    } catch (err) {
      if (/0011-text-on-the-device/.test(message(err))) print("Your business's hosted worker reads files' text: this project reads none on a computer yet.");
      else say(`Reading files' text on this computer stopped: ${message(err)}`);
    }
  }
  let model;
  try { model = await loadModel({ say }); }
  catch (err) { say(`The gte-small model could not be loaded: ${message(err)}`); return 1; }
  let result;
  try { result = { ...await embedWaiting({ call, model }), runtime: model.runtime }; }
  catch (err) { say(`bigpuffin embed stopped: ${message(err)}`); return 1; }
  for (const line of describe(result)) print(line);
  return 0;
}
