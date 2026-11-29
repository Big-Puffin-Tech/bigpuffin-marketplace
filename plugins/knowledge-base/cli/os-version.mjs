// The oldest operating systems bigpuffin setup runs on. bigpuffin.mjs setup stops on an older one, and names the update.
// A Mac needs macOS 15, the oldest macOS Homebrew ships a ready-built Poppler for. Windows needs Windows 10 version
// 1809, build 17763, winget's oldest. Linux needs Ubuntu 22.04 or Debian 12, read from /etc/os-release, the oldest
// releases Anthropic's Claude desktop app supports. The owner, who sets up from the desktop app, is refused on any other
// distribution. A member of staff, who needs only Claude Code's command-line tool, may also use one built on Ubuntu or
// Debian, which ID_LIKE names; its own release numbers are not checked. install/install.sh and
// install/install.ps1 hold the same.
import process from "node:process";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { release } from "node:os";

/** The oldest macOS major version. */
export const MIN_MACOS = 15;
/** The build of Windows 10 version 1809. */
export const MIN_WINDOWS_BUILD = 17763;
/** The Linux distributions bigpuffin setup runs on, by /etc/os-release's ID, with each one's oldest VERSION_ID. */
export const MIN_LINUX = { ubuntu: { name: "Ubuntu", version: "22.04" }, debian: { name: "Debian", version: "12" } };
/** Where a person on another Linux distribution writes. */
const SUPPORT = "support@bigpuffin.dev";

/** /etc/os-release's fields, from its text. */
export function osRelease(text) {
  const fields = {};
  for (const line of String(text ?? "").split("\n")) {
    const m = /^([A-Z0-9_]+)=(.*)$/.exec(line.trim());
    if (m) fields[m[1]] = m[2].replace(/^(["'])(.*)\1$/, "$2");
  }
  return fields;
}

/** a's numeric dotted version is older than b's. */
function older(a, b) {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) < (y[i] ?? 0);
  }
  return false;
}

/** This computer's version: sw_vers -productVersion on a Mac, os.release() on Windows, /etc/os-release's text on Linux. */
function readVersion(platform) {
  if (platform === "linux") return readFileSync("/etc/os-release", "utf8");
  if (platform === "darwin") {
    const ran = spawnSync("sw_vers", ["-productVersion"], { encoding: "utf8" });
    return ran.status === 0 ? ran.stdout : "";
  }
  return release();
}

/**
 * Null when the system is new enough, or isn't checked. Otherwise the one line that stops setup. `read` stands in for
 * sw_vers, os.release() and /etc/os-release in the tests. `owner` is bigpuffin setup --owner's run.
 */
export function osMismatch(platform = process.platform, read = () => readVersion(platform), { owner = false } = {}) {
  if (platform === "darwin") {
    let version;
    try { version = String(read() ?? "").trim(); } catch { version = ""; }
    const major = version.split(".")[0];
    if (!/^\d+$/.test(major)) return `bigpuffin setup could not read this Mac's macOS version with sw_vers. Check that this Mac runs macOS ${MIN_MACOS} or later, in the Apple menu, About This Mac, then run bigpuffin setup again.`;
    if (Number(major) < MIN_MACOS) return `This Mac runs macOS ${version}, and Big Puffin needs macOS ${MIN_MACOS} or later. Update macOS in System Settings, General, Software Update, then run bigpuffin setup again.`;
    return null;
  }
  if (platform === "win32") {
    let build;
    try { build = String(read() ?? "").trim().split(".")[2] ?? ""; } catch { build = ""; }
    if (!/^\d+$/.test(build)) return "bigpuffin setup could not read this computer's Windows build. Check that it runs Windows 10 version 1809 or later, in Settings, System, About, then run bigpuffin setup again.";
    if (Number(build) < MIN_WINDOWS_BUILD) return `This computer runs Windows build ${build}, and Big Puffin needs Windows 10 version 1809 or later. Update Windows in Settings, Windows Update, then run bigpuffin setup again.`;
    return null;
  }
  if (platform === "linux") {
    let fields;
    try { fields = osRelease(read()); } catch { fields = {}; }
    const needs = `Big Puffin needs Ubuntu ${MIN_LINUX.ubuntu.version} or later, or Debian ${MIN_LINUX.debian.version} or later`;
    const id = (fields.ID ?? "").toLowerCase(), version = fields.VERSION_ID ?? "";
    if (!id) return `bigpuffin setup could not read this computer's Linux release from /etc/os-release. ${needs}. Check yours with cat /etc/os-release, then run bigpuffin setup again.`;
    const supported = MIN_LINUX[id];
    const like = (fields.ID_LIKE ?? "").toLowerCase().split(/\s+/);
    if (!supported && !owner && (like.includes("ubuntu") || like.includes("debian"))) return null;
    const named = fields.PRETTY_NAME || [fields.NAME || id, version].filter(Boolean).join(" ");
    if (!supported) return `This computer runs ${named}, and ${needs}, as Anthropic's Claude desktop app does. For another distribution, email ${SUPPORT}.`;
    if (!/^\d+(\.\d+)*$/.test(version)) return `bigpuffin setup could not read this computer's ${supported.name} release from /etc/os-release. ${needs}. Check yours with cat /etc/os-release, then run bigpuffin setup again.`;
    if (older(version, supported.version)) return `This computer runs ${supported.name} ${version}, and ${needs}. Upgrade ${supported.name}, then run bigpuffin setup again.`;
    return null;
  }
  return null;
}
