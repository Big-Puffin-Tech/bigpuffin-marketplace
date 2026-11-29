// Each value a command puts in front of a person to paste is quoted for the shell it is pasted into, so no value can end
// its argument and run a command.

/** One argument in single quotes for sh, bash and zsh, where only ASCII ' ends a single-quoted string. */
export const posixQuote = v => `'${String(v).replaceAll("'", "'\\''")}'`;

/**
 * One argument in single quotes for PowerShell, which takes five marks as a single quote: ' and U+2018 ‘, U+2019 ’,
 * U+201A ‚ and U+201B ‛. Each is doubled. Inside single quotes PowerShell expands nothing, so $, ` and " stay as given.
 */
export const powershellQuote = v => `'${String(v).replace(/['‘-‛]/g, m => m + m)}'`;

/** The quoter for a platform's shell: PowerShell on Windows, and sh everywhere else. */
export const shellQuote = (platform = process.platform) => platform === "win32" ? powershellQuote : posixQuote;
