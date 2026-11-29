// okb's client for Supabase's Management API, https://api.supabase.com, shared by bigpuffin connector-settings, bigpuffin redeploy
// and bigpuffin setup --owner. The client and its calls are in setup-steps.mjs, which Big Puffin's website setup runs too; this
// file adds what a terminal needs: the stand-in's address from the environment, and the hidden prompt.
//
// OKB_TEST_MANAGEMENT_API names a stand-in for the Management API, for the plugin's tests. It is used only when it
// is a loopback http address, such as http://127.0.0.1:<port>, and ignored otherwise. A command that uses it says
// so before any prompt.
import process, { stdin, stdout } from "node:process";
import { apiBaseOf, managementClient as client } from "./setup-steps.mjs";
export {
  API, createProject, deleteFunction, deployFunction, exposeOkb, functionsList, isHealthy, organization, organizations,
  PROJECT_REF, projects, publishableKey, query, Refused, waitHealthy,
} from "./setup-steps.mjs";

/** The Management API's address: the real one, or a loopback stand-in named by OKB_TEST_MANAGEMENT_API. */
export const apiBase = (env = process.env) => apiBaseOf(env);

/** A client for the Management API with token, at the stand-in when OKB_TEST_MANAGEMENT_API names one. */
export const managementClient = (token, base = apiBase()) => client(token, base);

/** One hidden line from the terminal, never echoed, as the sign-in asks for a password. */
export function askHidden(prompt) {
  if (!stdin.isTTY || typeof stdin.setRawMode !== "function") return Promise.reject(new Error("This command needs an interactive terminal."));
  stdin.setEncoding("utf-8");
  stdin.setRawMode(true);
  stdout.write(prompt);
  return new Promise((resolve, reject) => {
    let value = "";
    const finish = (error, answer) => {
      stdin.off("data", take);
      stdin.off("end", closed);
      stdin.setRawMode(false);
      stdin.pause();
      error ? reject(error) : resolve(answer);
    };
    // A terminal that brackets a paste sends ESC[200~ before it and ESC[201~ after it. They are dropped.
    const MARKS = ["\u001b[200~", "\u001b[201~"];
    const take = chunk => {
      for (const char of chunk) {
        if (char === "\r" || char === "\n") { stdout.write("\n"); return finish(null, value.trim()); }
        if (char === "\u0003") { stdout.write("\n"); return finish(new Error("cancelled.")); }
        // Ctrl-D ends the answer as Enter does, once something was typed.
        if (char === "\u0004") {
          if (!value) continue;
          stdout.write("\n");
          return finish(null, value.trim());
        }
        if (char === "\u007f" || char === "\b") value = value.slice(0, -1);
        else {
          value += char;
          const mark = MARKS.find(m => value.endsWith(m));
          if (mark) value = value.slice(0, -mark.length);
        }
      }
    };
    const closed = () => finish(new Error("input closed."));
    stdin.on("data", take);
    stdin.on("end", closed);
    stdin.resume();
  });
}
