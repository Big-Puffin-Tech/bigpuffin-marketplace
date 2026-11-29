// File search's vectors, made on this computer with the gte-small model, as Supabase's hosted gte-small makes them: the
// full model, mean pooling, normalised, 384 numbers. The bigpuffin command and the knowledge-base plugin's server both use it, as the
// person signed in, for `bigpuffin embed`, for upload_file and for a search's question.
//
// Nothing is installed with the plugin. On first use it downloads, into ~/.cache/okb/ (OKB_CACHE names another folder):
//  - runtime/transformers-<version>/: @huggingface/transformers and the ONNX runtime it runs on, as WebAssembly, from
//    npm's registry at the exact versions below, each package checked against its pinned SHA-512 before a file of it is
//    kept. Only the files that make a vector are kept. The native ONNX runtime and the image library the package also
//    names are left out: nothing here reads an image, and the native runtime has no build for Intel Macs. Two empty
//    stand-ins take their names, so the package loads.
//  - models/gte-small-<revision>/Xenova/gte-small/: the model's files, from Hugging Face at a pinned revision, each checked against
//    its pinned SHA-256 when it is downloaded and again each time the model loads.
// OKB_EMBED_STAND_IN names a module whose embed(text) stands in for the model, for the tests.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { availableParallelism, homedir } from "node:os";
import { dirname, join, resolve, sep } from "node:path";
import { pathToFileURL } from "node:url";
import { gunzipSync } from "node:zlib";

/** The packages, each at an exact version, with npm's SHA-512 of its tarball and the files of it that are kept. */
export const PACKAGES = [
  { name: "@huggingface/transformers", version: "4.3.2",
    tarball: "https://registry.npmjs.org/@huggingface/transformers/-/transformers-4.3.2.tgz",
    integrity: "sha512-V3+dqf3iWlRYJ9I9GreM3zGQd0lAXnnoPeddmkOQYWAEE4l/+Fi6p7tx/qVUJlKQgLXGim2W76rTOzz+eC0i7g==",
    files: ["package.json", "LICENSE", "dist/transformers.node.mjs"] },
  { name: "onnxruntime-web", version: "1.31.0-dev.20260914-8d85527a0",
    tarball: "https://registry.npmjs.org/onnxruntime-web/-/onnxruntime-web-1.31.0-dev.20260914-8d85527a0.tgz",
    integrity: "sha512-Iy7rtadoBgxS/LLvDr3QW38DB1PNXRnr0GJMcL0TAt7c9qjgVQl83UlGCVyeAnK2InpmW8Uc3PL8XIuqtDeF6g==",
    files: ["package.json", "dist/ort.node.min.mjs", "dist/ort-wasm-simd-threaded.mjs", "dist/ort-wasm-simd-threaded.wasm"] },
  { name: "onnxruntime-common", version: "1.31.0-dev.20260911-2a43ec07e",
    tarball: "https://registry.npmjs.org/onnxruntime-common/-/onnxruntime-common-1.31.0-dev.20260911-2a43ec07e.tgz",
    integrity: "sha512-gBuF6U32YErKIAt+yD7DeGBpjRxhJ1uJwako6ygjokSZULDU6Pd+KWComX8Tumk1hYVHRxjPj7mdMnD0ryAPOw==",
    files: null },
];

/** The two packages @huggingface/transformers names that are never loaded here, each as an empty stand-in. */
const STAND_INS = {
  "onnxruntime-node": { "package.json": '{"name":"onnxruntime-node","version":"0.0.0","main":"index.js"}\n', "index.js": "module.exports = {};\n" },
  sharp: { "package.json": '{"name":"sharp","version":"0.0.0","type":"module","exports":"./index.js"}\n',
    "index.js": 'export default function sharp() { throw new Error("okb reads no images when it makes vectors."); }\n' },
};

/** The model, the full one rather than a quantised one, so its vectors match Supabase's hosted gte-small. */
export const MODEL = {
  repo: "Xenova/gte-small",
  revision: "5927d1727bb12db490052a1b33265ad78058de08",
  files: {
    "config.json": { bytes: 601, sha256: "73f82cfb2bab7b9b7da090b2a71dac32f7ca79b12b2824d4caf9ecf0769b44ae" },
    "tokenizer.json": { bytes: 711661, sha256: "da0e79933b9ed51798a3ae27893d3c5fa4a201126cef75586296df9b4d2c62a0" },
    "tokenizer_config.json": { bytes: 557, sha256: "73687f47b47aedc8bfa8712f7e6616450058f1f1bb3d5e5861f8a92964d6467a" },
    "special_tokens_map.json": { bytes: 125, sha256: "b6d346be366a7d1d48332dbc9fdf3bf8960b5d879522b7799ddba59e76237ee3" },
    "onnx/model.onnx": { bytes: 133093490, sha256: "398a29991324e0b383afa13375d681ced3079c83e097fb1ebd9290d7498523b3" },
  },
};
/** The model's vector, as file search keeps it. */
export const DIMENSIONS = 384;

export const cacheRoot = (env = process.env) => resolve(env.OKB_CACHE || join(homedir(), ".cache", "okb"));
const runtimeDir = root => join(root, "runtime", `transformers-${PACKAGES[0].version}`);
// The model's files sit under a folder named for the pinned revision, as the package looks for them: <folder>/Xenova/gte-small/.
const modelsAt = root => join(root, "models", `gte-small-${MODEL.revision}`);
const modelDir = root => join(modelsAt(root), ...MODEL.repo.split("/"));
const READY = ".okb-ready";

const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
const sri = bytes => `sha512-${createHash("sha512").update(bytes).digest("base64")}`;
const megabytes = n => `${Math.round(n / 1e6)} MB`;

/** Whether the runtime and the model are on this computer, so a vector is made without downloading anything. */
export function embeddingReady(env = process.env) {
  if (env.OKB_EMBED_STAND_IN) return true;
  const root = cacheRoot(env);
  return existsSync(join(runtimeDir(root), READY)) && Object.keys(MODEL.files).every(f => existsSync(join(modelDir(root), f)));
}

/** The regular files of a tar archive, by path, for the paths wanted (all of them for null). */
export function untar(archive, wanted) {
  const files = new Map();
  let longName = null;
  for (let at = 0; at + 512 <= archive.length;) {
    const header = archive.subarray(at, at + 512);
    if (header.every(b => b === 0)) break;
    const text = (from, to) => header.subarray(from, to).toString("utf8").replace(/\0.*$/s, "");
    const size = parseInt(text(124, 136).trim() || "0", 8);
    const type = String.fromCharCode(header[156] || 48);
    const prefix = text(345, 500);
    let name = longName ?? (prefix ? `${prefix}/${text(0, 100)}` : text(0, 100));
    longName = null;
    const body = archive.subarray(at + 512, at + 512 + size);
    at += 512 + Math.ceil(size / 512) * 512;
    if (type === "x") {
      // A pax header: its path record names the next entry.
      const path = body.toString("utf8").split("\n").map(line => line.replace(/^\d+ /, "")).find(line => line.startsWith("path="));
      if (path) longName = path.slice(5);
      continue;
    }
    if (type !== "0") continue;
    name = name.replace(/^[^/]+\//, "");
    if (wanted === null || wanted.includes(name)) files.set(name, Buffer.from(body));
  }
  return files;
}

/** A path inside a folder, or a throw for one that would climb out of it. */
function inside(folder, path) {
  const full = resolve(folder, path);
  if (!full.startsWith(resolve(folder) + sep)) throw new Error(`${path} would be written outside ${folder}.`);
  return full;
}

async function download(fetcher, url, what) {
  const res = await fetcher(url, { redirect: "follow" });
  if (!res.ok) throw new Error(`${what} could not be downloaded: ${url} answered ${res.status}.`);
  return Buffer.from(await res.arrayBuffer());
}

/**
 * The runtime's folder, made once: each package downloaded, checked against its pinned SHA-512, and the files it needs
 * kept. It is built in a folder of its own and renamed into place, so a run stopped part-way leaves nothing half made.
 */
export async function ensureRuntime({ env = process.env, fetcher = fetch, say = () => {} } = {}) {
  const root = cacheRoot(env), dir = runtimeDir(root);
  if (existsSync(join(dir, READY))) return dir;
  say(`Downloading the packages that make vectors on this computer, about 35 MB, once.`);
  const building = `${dir}.${process.pid}.${Date.now()}.partial`;
  rmSync(building, { recursive: true, force: true });
  try {
    for (const pkg of PACKAGES) {
      const tarball = await download(fetcher, pkg.tarball, `${pkg.name} ${pkg.version}`);
      if (sri(tarball) !== pkg.integrity) throw new Error(`${pkg.name} ${pkg.version} does not match its pinned SHA-512, so nothing of it was kept.`);
      const files = untar(gunzipSync(tarball), pkg.files);
      for (const want of pkg.files ?? []) if (!files.has(want)) throw new Error(`${pkg.name} ${pkg.version} holds no ${want}.`);
      const into = join(building, "node_modules", ...pkg.name.split("/"));
      for (const [path, body] of files) {
        const file = inside(into, path);
        mkdirSync(dirname(file), { recursive: true });
        writeFileSync(file, body);
      }
    }
    for (const [name, files] of Object.entries(STAND_INS)) {
      const into = join(building, "node_modules", name);
      mkdirSync(into, { recursive: true });
      for (const [file, text] of Object.entries(files)) writeFileSync(join(into, file), text);
    }
    writeFileSync(join(building, READY), PACKAGES.map(p => `${p.name}@${p.version} ${p.integrity}`).join("\n") + "\n");
    mkdirSync(dirname(dir), { recursive: true });
    try { renameSync(building, dir); }
    catch (err) { if (!existsSync(join(dir, READY))) throw err; }
  } finally {
    rmSync(building, { recursive: true, force: true });
  }
  return dir;
}

/** The model's folder: each file downloaded at the pinned revision, kept only when its size and SHA-256 match. */
export async function ensureModel({ env = process.env, fetcher = fetch, say = () => {} } = {}) {
  const dir = modelDir(cacheRoot(env));
  const missing = Object.keys(MODEL.files).filter(f => !existsSync(join(dir, f)));
  if (missing.length) {
    const bytes = missing.reduce((n, f) => n + MODEL.files[f].bytes, 0);
    say(`Downloading the gte-small model, ${megabytes(bytes)}, once. A slow connection makes this the slowest step.`);
  }
  for (const file of missing) {
    const pin = MODEL.files[file];
    const body = await download(fetcher, `https://huggingface.co/${MODEL.repo}/resolve/${MODEL.revision}/${file}`, `gte-small's ${file}`);
    if (body.length !== pin.bytes || sha256(body) !== pin.sha256)
      throw new Error(`gte-small's ${file} does not match its pinned SHA-256, so it was not kept.`);
    const target = inside(dir, file), partial = `${target}.${process.pid}.partial`;
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(partial, body);
    renameSync(partial, target);
  }
  return dir;
}

/** Each of the model's files read and checked against its pinned SHA-256, or a throw naming the one that differs. */
export function checkModel(dir) {
  for (const [file, pin] of Object.entries(MODEL.files)) {
    const body = readFileSync(join(dir, file));
    if (body.length !== pin.bytes || sha256(body) !== pin.sha256)
      throw new Error(`gte-small's ${file} in ${dir} does not match its pinned SHA-256. Delete that folder, and bigpuffin embed downloads it again.`);
  }
}

/** A vector, as file search's functions take it: '[n,n,...]'. */
export const asVector = numbers => `[${Array.from(numbers).join(",")}]`;

/**
 * The model, loaded once in this process: embed(text) gives its 384 numbers. With download false, a computer that does
 * not have the runtime and the model yet gets a throw instead of a download.
 */
let loaded = null;
export function loadModel({ env = process.env, fetcher = fetch, say = () => {}, download: mayDownload = true } = {}) {
  loaded ??= load({ env, fetcher, say, mayDownload }).catch(err => { loaded = null; throw err; });
  return loaded;
}

async function load({ env, fetcher, say, mayDownload }) {
  if (env.OKB_EMBED_STAND_IN) {
    const standIn = await import(pathToFileURL(resolve(env.OKB_EMBED_STAND_IN)).href);
    return { standIn: true, embed: async text => Array.from(await standIn.embed(text)) };
  }
  if (!mayDownload && !embeddingReady(env)) throw new Error("The gte-small model is not on this computer yet. bigpuffin embed downloads it once, about 165 MB in all.");
  const runtime = await ensureRuntime({ env, fetcher, say });
  const models = await ensureModel({ env, fetcher, say });
  checkModel(models);
  const modules = join(runtime, "node_modules");
  const ort = await import(pathToFileURL(join(modules, "onnxruntime-web", "dist", "ort.node.min.mjs")).href);
  ort.env.wasm.wasmPaths = join(modules, "onnxruntime-web", "dist") + sep;
  // Up to 4 threads, leaving one of the computer's for the person. Measured on 2026-11-28 on an Intel Core i9 Mac: 20
  // chunks of 1,200 characters took 6.7 s on one thread and 2.0 s on four, with each vector the same.
  ort.env.wasm.numThreads = Math.max(1, Math.min(4, availableParallelism() - 1));
  // @huggingface/transformers runs on the ONNX runtime it finds here, the WebAssembly one, instead of the native one.
  globalThis[Symbol.for("onnxruntime")] = ort;
  const { pipeline, env: settings } = await import(pathToFileURL(join(modules, "@huggingface", "transformers", "dist", "transformers.node.mjs")).href);
  settings.allowRemoteModels = false;
  settings.allowLocalModels = true;
  settings.useFSCache = false;
  settings.localModelPath = modelsAt(cacheRoot(env)) + sep;
  // The model's files are read from its pinned revision's folder alone, and the package fetches nothing from the network.
  settings.fetch = async () => new Response(null, { status: 404 });
  const extract = await pipeline("feature-extraction", MODEL.repo, { dtype: "fp32", device: "auto", session_options: { executionProviders: ["wasm"] } });
  return {
    standIn: false,
    async embed(text) {
      const out = await extract(String(text), { pooling: "mean", normalize: true });
      if (out.dims?.[out.dims.length - 1] !== DIMENSIONS) throw new Error(`gte-small gave ${out.dims?.join("x")} numbers, not ${DIMENSIONS}.`);
      return Array.from(out.data);
    },
  };
}
