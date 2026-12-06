// File search's vectors, made on this computer with the gte-small model, as Supabase's hosted gte-small makes them: the
// full model, mean pooling, normalised, 384 numbers. The bigpuffin command and the knowledge-base plugin's server both use it, as the
// person signed in, for `bigpuffin embed`, for upload_file and for a search's question.
//
// It runs the model on one of two runtimes, and says which:
//  - native: ONNX Runtime's native Node.js build, onnxruntime-node 1.27.0, on Windows x64, macOS on Apple silicon and Linux
//    x64, with ONNX Runtime's own thread count. It reads the text with tokenizer() below, BERT's uncased WordPiece, cut to
//    512 word pieces, as the web runtime's tokenizer does.
//  - web: @huggingface/transformers on ONNX Runtime Web, as WebAssembly, on every other computer, Intel Macs among them,
//    and wherever the native build fails to load. The person is told why.
//
// Nothing is installed with the plugin. On first use it downloads, into ~/.cache/okb/ (OKB_CACHE names another folder):
//  - runtime/onnxruntime-node-<version>-<platform>/: onnxruntime-node and onnxruntime-common from npm's registry, each
//    checked against its npm integrity, keeping only their JavaScript and this platform's binding and library, each file
//    checked against its SHA-256 in NATIVE_FILES. npm serves every platform's build in one tarball, about 100 MB, of which
//    about 27 to 39 MB is kept.
//  - runtime/transformers-<version>/, only when the web runtime is needed: @huggingface/transformers and ONNX Runtime Web,
//    from npm's registry at the exact versions below, each package checked against its pinned SHA-512 before a file of it
//    is kept. Only the files that make a vector are kept. The native ONNX runtime and the image library the package also
//    names are left out: nothing here reads an image. Two empty stand-ins take their names, so the package loads.
//  - models/gte-small-<revision>/Xenova/gte-small/: the model's files, from Hugging Face at a pinned revision, each checked against
//    its pinned SHA-256 when it is downloaded and again each time the model loads.
// OKB_EMBED_STAND_IN names a module whose embed(text) stands in for the model, for the tests. OKB_EMBED_RUNTIME=web makes
// vectors with the web runtime on a computer the native build runs on.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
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

/** The version of onnxruntime-node the native runtime is, and the two npm packages it is made from, each with npm's integrity. */
export const NATIVE_VERSION = "1.27.0";
export const NATIVE_PACKAGES = [
  { name: "onnxruntime-node", version: NATIVE_VERSION, into: "",
    tarball: `https://registry.npmjs.org/onnxruntime-node/-/onnxruntime-node-${NATIVE_VERSION}.tgz`,
    integrity: "sha512-QEzGwrvNBgv4uPVdnbHsOGG4G6T96mdlcFI8aAKPjMU8wOPpVocPXb6k3QGkaZagVTv2G9Bnnbo6Z3JdXr1fQw==" },
  { name: "onnxruntime-common", version: NATIVE_VERSION, into: "node_modules/onnxruntime-common/",
    tarball: `https://registry.npmjs.org/onnxruntime-common/-/onnxruntime-common-${NATIVE_VERSION}.tgz`,
    integrity: "sha512-3KxL5wIVqa8Ex08jxSzncm9CMgw8CjOFyOQ7SxvG9o0cVLlhTNKXyIQuTbtX4tGPJEf73OER2xrjt4HJSBL4ow==" },
];
// onnxruntime-node's JavaScript and onnxruntime-common's, the same on every platform, each with its SHA-256.
const NATIVE_JS = {
  "package.json": "024c3d4ca22bb1de71eb74c63e664d0138a392bb80b525ebbe6995b2f6ee3d92",
  "dist/backend.js": "a79e8019e7276a282987023f9d38d41063a99e563e5e1a6f38a73a7d39ea83ab",
  "dist/binding.js": "2a85ac5de943c7222aae5ca2897f52d73891f528d4295b701fab077470c668c0",
  "dist/index.js": "019eb02133b94b1f7fdf2d89eb93b590ce1288d271f7b280647fb3978e6391fa",
  "dist/version.js": "9f42bb38964171e12c8da4e191baa60490a5ee6fa58563c0e9a9167f5afc60b2",
  "node_modules/onnxruntime-common/package.json": "740784b70b19207529b9a08229aaa4bf7c211afcc30ab4594daa32891ccffb94",
  "node_modules/onnxruntime-common/dist/cjs/package.json": "091a04fa67c7907b98e106fcff8b964e13129754fce72d24f3025b97c4887fa3",
  "node_modules/onnxruntime-common/dist/cjs/backend-impl.js": "3d25321895995f7e9480570b9a88f121049adf152e1829d0ecb11218da02d487",
  "node_modules/onnxruntime-common/dist/cjs/backend.js": "325aaee7a2649ea27629666f3ca01c0d80b9751e704ce502e43a8352390749b4",
  "node_modules/onnxruntime-common/dist/cjs/env-impl.js": "35cd8cac33973538eab471b68622c86c35a6896f4307d1a74c9ca0eda7abbac6",
  "node_modules/onnxruntime-common/dist/cjs/env.js": "22c7647f8ca1c1b83b437a92b95fee1457fcb72866fa029616b8f146dc609be8",
  "node_modules/onnxruntime-common/dist/cjs/index.js": "d7dd6cc9790e87299099fcd1b0ccb4969c01591d7eec0383a1c64dbea133dd1a",
  "node_modules/onnxruntime-common/dist/cjs/inference-session-impl.js": "88d90723a169297855ad3b564b134c6b685b2661316c81f71fc80da1e203bae0",
  "node_modules/onnxruntime-common/dist/cjs/inference-session.js": "458be26f316c5068d32a56ddbc30ca0aa687c636e079b3d161a69f0f14a683f1",
  "node_modules/onnxruntime-common/dist/cjs/onnx-model.js": "667f5fdac4b6df25e17f8a864d4dc619507f541f9fa0aafb6d3572fcca1e25e5",
  "node_modules/onnxruntime-common/dist/cjs/onnx-value.js": "8446854766f4955ce438a7338216f49223767ecc508bb502b73a3dc1a1f1998e",
  "node_modules/onnxruntime-common/dist/cjs/tensor-conversion-impl.js": "9815e72c0bb91896035de93b3113a2256a1a998bc53c7b5e6bf5fb4e93714766",
  "node_modules/onnxruntime-common/dist/cjs/tensor-conversion.js": "28cc462d4a9ea556ecc86c0e6d16a51d61b58d5bc5b4b7b48976b14bc8035bdc",
  "node_modules/onnxruntime-common/dist/cjs/tensor-factory-impl.js": "a3204838a2c14416e4e61c968dc17c663ab3c9b8b2c4a8b7f2a1c5b06e3e5173",
  "node_modules/onnxruntime-common/dist/cjs/tensor-factory.js": "13b8d735350b828a49bda8aeec50b1dac888cf42268006efc4312f50a88b6906",
  "node_modules/onnxruntime-common/dist/cjs/tensor-impl.js": "11645352ba5d08971344717d3339f86aac560f84f29229b2ebe07f1ec8aa8905",
  "node_modules/onnxruntime-common/dist/cjs/tensor-impl-type-mapping.js": "333110edbbffdb7575ea340cb341bcaf691862d6594a649db28097f7d8cb19b7",
  "node_modules/onnxruntime-common/dist/cjs/tensor.js": "9097114de356750f36f28776fa6ccd08d13694f0f9aac9e7669c30b6c43153f7",
  "node_modules/onnxruntime-common/dist/cjs/tensor-utils-impl.js": "e7b1db989d33d54bdd1807b080a0989ff0b10d5f7dd8c93b92bbf293103aa4d5",
  "node_modules/onnxruntime-common/dist/cjs/tensor-utils.js": "d3f577e90dc2257c72ac728e5e6355c34af0342d971158d9f22b69d22aa97b8d",
  "node_modules/onnxruntime-common/dist/cjs/trace.js": "faecd0df94998d786e2085d56aa6003449f1ac3b35c350e0d2762498604e5d72",
  "node_modules/onnxruntime-common/dist/cjs/type-helper.js": "7f786da8d2a611ad751c70a74edf4d9acfccd26be8e5c6b1cb730f982892bf32",
  "node_modules/onnxruntime-common/dist/cjs/version.js": "9f42bb38964171e12c8da4e191baa60490a5ee6fa58563c0e9a9167f5afc60b2",
};
/**
 * The files kept for each platform the native runtime runs on, by `${process.platform}-${process.arch}`: the JavaScript
 * above, and the platform's binding and ONNX Runtime library, each with its SHA-256.
 */
export const NATIVE_FILES = {
  "win32-x64": {
    ...NATIVE_JS,
    "bin/napi-v6/win32/x64/onnxruntime_binding.node": "dd50eb632300170576fda3648f4fcf00fbd44afca6a70efa53c57f85b272faf2",
    "bin/napi-v6/win32/x64/onnxruntime.dll": "273f9ef9cf755c6a0f342226a80448156c10ceb74db2ae8c8370dc98e75af0eb",
  },
  "darwin-arm64": {
    ...NATIVE_JS,
    "bin/napi-v6/darwin/arm64/onnxruntime_binding.node": "2b26ea21a9088b03eb2c37a6f18a18930747d5f7039af4a40e3dbcec436835a0",
    "bin/napi-v6/darwin/arm64/libonnxruntime.1.dylib": "89f692a3a1a224e4ad0b796b0e7c0bd81113b0741bfe84211eceef14d05a9e59",
  },
  "linux-x64": {
    ...NATIVE_JS,
    "bin/napi-v6/linux/x64/onnxruntime_binding.node": "0f52b3621eedeb415d946528e820259066fd38f2c3ad373b5fa46cc60de88ffc",
    "bin/napi-v6/linux/x64/libonnxruntime.so.1": "d8aff4aa8abee8fb2abb2f2f2459ffc94461e781e41b9f7c072829dd0d470221",
  },
};
export const thisPlatform = () => `${process.platform}-${process.arch}`;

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
const nativeDir = (root, platform) => join(root, "runtime", `onnxruntime-node-${NATIVE_VERSION}-${platform}`);
// The model's files sit under a folder named for the pinned revision, as the package looks for them: <folder>/Xenova/gte-small/.
const modelsAt = root => join(root, "models", `gte-small-${MODEL.revision}`);
const modelDir = root => join(modelsAt(root), ...MODEL.repo.split("/"));
const READY = ".okb-ready";

const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
const sri = bytes => `sha512-${createHash("sha512").update(bytes).digest("base64")}`;
const megabytes = n => `${Math.round(n / 1e6)} MB`;

/** Whether the native runtime runs on this platform, unless OKB_EMBED_RUNTIME asks for the web one. */
const nativeWanted = (env, platform) => env.OKB_EMBED_RUNTIME !== "web" && Boolean(NATIVE_FILES[platform]);
const webReady = root => existsSync(join(runtimeDir(root), READY));
const nativeReady = (root, platform) => existsSync(join(nativeDir(root, platform), READY));

/** Whether a runtime and the model are on this computer, so a vector is made without downloading anything. */
export function embeddingReady(env = process.env, platform = thisPlatform()) {
  if (env.OKB_EMBED_STAND_IN) return true;
  const root = cacheRoot(env);
  const runtime = webReady(root) || (nativeWanted(env, platform) && nativeReady(root, platform));
  return runtime && Object.keys(MODEL.files).every(f => existsSync(join(modelDir(root), f)));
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

/**
 * The native runtime's folder for a platform, made once: onnxruntime-node and onnxruntime-common downloaded, each
 * checked against its npm integrity, and only the files NATIVE_FILES names for the platform kept, each checked against its
 * SHA-256. Built in a folder of its own and renamed into place, as ensureRuntime's is.
 */
export async function ensureNative({ env = process.env, fetcher = fetch, say = () => {}, platform = thisPlatform() } = {}) {
  const want = NATIVE_FILES[platform];
  if (!want) throw new Error(`onnxruntime-node ${NATIVE_VERSION} has no native build for ${platform}`);
  const root = cacheRoot(env), dir = nativeDir(root, platform);
  if (existsSync(join(dir, READY))) return dir;
  say(`Downloading ONNX Runtime's native build, about 100 MB, once. About ${platform === "win32-x64" ? 27 : 39} MB of it is kept.`);
  const building = `${dir}.${process.pid}.${Date.now()}.partial`;
  rmSync(building, { recursive: true, force: true });
  try {
    for (const pkg of NATIVE_PACKAGES) {
      const tarball = await download(fetcher, pkg.tarball, `${pkg.name} ${pkg.version}`);
      if (sri(tarball) !== pkg.integrity) throw new Error(`${pkg.name} ${pkg.version} does not match its npm integrity, so nothing of it was kept.`);
      const names = Object.keys(want).filter(f => f.startsWith(pkg.into) && (pkg.into || !f.startsWith("node_modules/")));
      const files = untar(gunzipSync(tarball), names.map(f => f.slice(pkg.into.length)));
      for (const name of names) {
        const body = files.get(name.slice(pkg.into.length));
        if (!body) throw new Error(`${pkg.name} ${pkg.version} holds no ${name.slice(pkg.into.length)}.`);
        if (sha256(body) !== want[name]) throw new Error(`${pkg.name} ${pkg.version}'s ${name.slice(pkg.into.length)} does not match its pinned SHA-256, so nothing of it was kept.`);
        const file = inside(building, name);
        mkdirSync(dirname(file), { recursive: true });
        writeFileSync(file, body);
      }
    }
    writeFileSync(join(building, READY), NATIVE_PACKAGES.map(p => `${p.name}@${p.version} ${p.integrity}`).join("\n") + "\n");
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

/** BERT's uncased WordPiece tokenizer, as a tokenizer.json's BertNormalizer, BertPreTokenizer and WordPiece give it: [CLS], at most max - 2 word pieces, [SEP]. */
export function tokenizer(json, max = 512) {
  const vocab = new Map(Object.entries(json.model.vocab));
  const CLS = vocab.get("[CLS]"), SEP = vocab.get("[SEP]"), UNK = vocab.get("[UNK]");
  const longest = json.model.max_input_chars_per_word ?? 100;
  const isControl = c => c !== "\t" && c !== "\n" && c !== "\r" && /\p{C}/u.test(c);
  const isSpace = c => /\s/u.test(c);
  const isCjk = cp => (cp >= 0x4e00 && cp <= 0x9fff) || (cp >= 0x3400 && cp <= 0x4dbf) || (cp >= 0x20000 && cp <= 0x2a6df)
    || (cp >= 0x2a700 && cp <= 0x2b73f) || (cp >= 0x2b740 && cp <= 0x2b81f) || (cp >= 0x2b820 && cp <= 0x2ceaf)
    || (cp >= 0xf900 && cp <= 0xfaff) || (cp >= 0x2f800 && cp <= 0x2fa1f);
  const isPunct = c => {
    const cp = c.codePointAt(0);
    return (cp >= 33 && cp <= 47) || (cp >= 58 && cp <= 64) || (cp >= 91 && cp <= 96) || (cp >= 123 && cp <= 126) || /\p{P}/u.test(c);
  };
  const normalize = text => {
    let out = "";
    for (const c of text) {
      const cp = c.codePointAt(0);
      if (cp === 0 || cp === 0xfffd || isControl(c)) continue;
      out += isSpace(c) ? " " : isCjk(cp) ? ` ${c} ` : c;
    }
    return out.normalize("NFD").replace(/\p{Mn}/gu, "").toLowerCase();
  };
  const words = text => {
    const out = [];
    let word = "";
    for (const c of text) {
      if (isSpace(c)) { if (word) out.push(word); word = ""; }
      else if (isPunct(c)) { if (word) out.push(word); out.push(c); word = ""; }
      else word += c;
    }
    if (word) out.push(word);
    return out;
  };
  const pieces = word => {
    const chars = [...word];
    if (chars.length > longest) return [UNK];
    const out = [];
    for (let start = 0; start < chars.length;) {
      let end = chars.length, found;
      for (; start < end; end--) {
        const sub = (start > 0 ? "##" : "") + chars.slice(start, end).join("");
        if (vocab.has(sub)) { found = vocab.get(sub); break; }
      }
      if (found === undefined) return [UNK];
      out.push(found);
      start = end;
    }
    return out;
  };
  return text => {
    const ids = [];
    for (const word of words(normalize(String(text)))) {
      ids.push(...pieces(word));
      if (ids.length >= max - 2) break;
    }
    return [CLS, ...ids.slice(0, max - 2), SEP];
  };
}

/** Mean pools a model's last hidden state over its n tokens, and normalises the result. */
export function pooled(hidden, n, d = DIMENSIONS) {
  const v = new Array(d).fill(0);
  for (let t = 0; t < n; t++) for (let k = 0; k < d; k++) v[k] += hidden[t * d + k];
  const norm = Math.hypot(...v);
  return v.map(x => x / norm);
}

// The oldest Visual C++ runtime the Windows native build runs with: its DLLs are linked with MSVC 14.44, and an older
// MSVCP140.dll ends the whole process on ONNX Runtime's first lock rather than throwing.
export const VC_RUNTIME = [14, 44];

/** A Windows file's version from its VS_FIXEDFILEINFO, as [major, minor, build, revision], or null when it holds none. */
export function fileVersion(bytes) {
  const at = bytes.indexOf(Buffer.from([0xbd, 0x04, 0xef, 0xfe]));
  if (at < 0 || at + 16 > bytes.length) return null;
  const ms = bytes.readUInt32LE(at + 8), ls = bytes.readUInt32LE(at + 12);
  return [ms >>> 16, ms & 0xffff, ls >>> 16, ls & 0xffff];
}

const VC_DOWNLOAD = "Microsoft's latest Visual C++ Redistributable for x64 installs a newer one";
/** Why the Visual C++ runtime in system32 cannot run the Windows native build, or null when it can. */
export function vcRuntimeProblem(system32) {
  let version;
  try { version = fileVersion(readFileSync(join(system32, "MSVCP140.dll"))); }
  catch { return `${join(system32, "MSVCP140.dll")} is missing. ${VC_DOWNLOAD}`; }
  const [major, minor] = version ?? [0, 0];
  if (major > VC_RUNTIME[0] || (major === VC_RUNTIME[0] && minor >= VC_RUNTIME[1])) return null;
  return `The Visual C++ runtime's MSVCP140.dll is ${version ? version.join(".") : "of no readable version"}, older than ${VC_RUNTIME.join(".")}. ${VC_DOWNLOAD}`;
}

/** Each file of NATIVE_FILES for the platform that is missing from folder, or differs from its SHA-256. */
function changedNative(folder, files) {
  return Object.entries(files).filter(([name, hash]) => {
    try { return sha256(readFileSync(join(folder, ...name.split("/")))) !== hash; } catch { return true; }
  }).map(([name]) => name);
}

/**
 * gte-small on the native runtime in nativeFolder, after checking each of its files again. Returns embed(text). Throws
 * when a file differs, Windows' Visual C++ runtime is missing or too old, or the native build fails to load.
 */
export async function loadNative(modelFolder, nativeFolder, platform = thisPlatform(), system32 = join(process.env.SystemRoot ?? "C:\\Windows", "System32")) {
  const files = NATIVE_FILES[platform];
  if (!files) throw new Error(`onnxruntime-node ${NATIVE_VERSION} has no native build for ${platform}`);
  const changed = changedNative(nativeFolder, files);
  if (changed.length) throw new Error(`${changed.join(", ")} in ${nativeFolder} does not match its pinned SHA-256. Delete that folder, and it is downloaded again`);
  if (platform.startsWith("win32-")) {
    const problem = vcRuntimeProblem(system32);
    if (problem) throw new Error(problem);
  }
  const ort = createRequire(join(nativeFolder, "package.json"))(join(nativeFolder, "dist", "index.js"));
  ort.env.logLevel = "error";
  const session = await ort.InferenceSession.create(readFileSync(join(modelFolder, "onnx", "model.onnx")));
  const encode = tokenizer(JSON.parse(readFileSync(join(modelFolder, "tokenizer.json"), "utf8")));
  return async text => {
    const ids = encode(text), n = ids.length;
    const tensor = values => new ort.Tensor("int64", BigInt64Array.from(values, BigInt), [1, n]);
    const out = await session.run({ input_ids: tensor(ids), attention_mask: tensor(ids.map(() => 1)), token_type_ids: tensor(ids.map(() => 0)) });
    return pooled(out.last_hidden_state.data, n);
  };
}

/**
 * The model, loaded once in this process: embed(text) gives its 384 numbers, and runtime names what made them: "native",
 * "web" or "stand-in". The native runtime is tried first where it runs, and the web runtime is used when it fails, with
 * fallback saying why. With download false, a computer that has neither a runtime nor the model yet gets a throw instead
 * of a download.
 */
let loaded = null;
export function loadModel({ env = process.env, fetcher = fetch, say = () => {}, download: mayDownload = true, platform = thisPlatform() } = {}) {
  loaded ??= load({ env, fetcher, say, mayDownload, platform }).catch(err => { loaded = null; throw err; });
  return loaded;
}

const NOT_HERE = "The gte-small model is not on this computer yet. bigpuffin embed downloads it once, with the runtime that runs it";

async function load({ env, fetcher, say, mayDownload, platform }) {
  if (env.OKB_EMBED_STAND_IN) {
    const standIn = await import(pathToFileURL(resolve(env.OKB_EMBED_STAND_IN)).href);
    return { standIn: true, runtime: "stand-in", embed: async text => Array.from(await standIn.embed(text)) };
  }
  if (!mayDownload && !embeddingReady(env, platform)) throw new Error(`${NOT_HERE}.`);
  const root = cacheRoot(env);
  const models = mayDownload ? await ensureModel({ env, fetcher, say }) : modelDir(root);
  checkModel(models);
  let fallback = null;
  if (nativeWanted(env, platform) && (mayDownload || nativeReady(root, platform))) {
    try {
      const native = await ensureNative({ env, fetcher, say, platform });
      const embed = await loadNative(models, native, platform);
      return { standIn: false, runtime: "native", embed: checked(embed) };
    } catch (err) {
      fallback = `ONNX Runtime's native build did not load (${err instanceof Error ? err.message : String(err)}), so the web runtime makes the vectors`;
      say(`${fallback}.`);
    }
  }
  if (!mayDownload && !webReady(root)) throw new Error(fallback ? `${fallback}, and it is not on this computer yet. bigpuffin embed downloads it once` : `${NOT_HERE}.`);
  const embed = await loadWeb({ env, fetcher, say, root });
  return { standIn: false, runtime: "web", ...(fallback ? { fallback } : {}), embed: checked(embed) };
}

/** embed(text), refusing a vector that is not DIMENSIONS long. */
const checked = embed => async text => {
  const out = Array.from(await embed(String(text)));
  if (out.length !== DIMENSIONS) throw new Error(`gte-small gave ${out.length} numbers, not ${DIMENSIONS}.`);
  return out;
};

/** gte-small on @huggingface/transformers and ONNX Runtime Web. Returns embed(text). */
async function loadWeb({ env, fetcher, say, root }) {
  const runtime = await ensureRuntime({ env, fetcher, say });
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
  settings.localModelPath = modelsAt(root) + sep;
  // The model's files are read from its pinned revision's folder alone, and the package fetches nothing from the network.
  settings.fetch = async () => new Response(null, { status: 404 });
  const extract = await pipeline("feature-extraction", MODEL.repo, { dtype: "fp32", device: "auto", session_options: { executionProviders: ["wasm"] } });
  return async text => {
    const out = await extract(String(text), { pooling: "mean", normalize: true });
    if (out.dims?.[out.dims.length - 1] !== DIMENSIONS) throw new Error(`gte-small gave ${out.dims?.join("x")} numbers, not ${DIMENSIONS}.`);
    return out.data;
  };
}
