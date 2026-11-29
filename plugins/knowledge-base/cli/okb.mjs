// okb.mjs, the command's old name, kept for one release: it runs bigpuffin.mjs, beside it, with the same arguments, and
// ends with its exit code. Change an alias or a script that names okb.mjs to name bigpuffin.mjs.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const ran = spawnSync(process.execPath, [fileURLToPath(new URL("./bigpuffin.mjs", import.meta.url)), ...process.argv.slice(2)], { stdio: "inherit" });
if (ran.error) {
  process.stderr.write(`bigpuffin.mjs could not be run: ${ran.error.message}\n`);
  process.exitCode = 1;
} else process.exitCode = ran.status ?? 1;
