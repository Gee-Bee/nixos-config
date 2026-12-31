// Workaround: repomix (<= v1.19.0, globby@16.2.3) ignores global core.excludesFile
// (/etc/static/git/gitignore-global, ~/.config/git/local). Upstream globby@16.2.4+
// added `globalGitignore` (default: false); delete this file and its wiring in
// default.nix, auto.nix, and auto.sh once repomix enables globalGitignore natively.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const { escapePath } = createRequire(realpathSync(process.argv[1]))("fast-glob");

function gitIgnored(dir) {
  try {
    const out = execFileSync(
      "git",
      ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"],
      { cwd: dir, encoding: "utf8", maxBuffer: 16 * 1024 * 1024, stdio: ["ignore", "pipe", "ignore"] }
    );
    return out
      .split("\0")
      .filter(Boolean)
      .map((p) => (p.endsWith("/") ? `${escapePath(p.slice(0, -1))}/**` : escapePath(p)));
  } catch {
    // Not a git worktree
    return [];
  }
}

export function withGlobalGitignore(config, dir = process.cwd()) {
  return {
    ...config,
    ignore: {
      ...config.ignore,
      customPatterns: [...(config.ignore?.customPatterns ?? []), ...gitIgnored(dir)],
    },
  };
}

const defaultJson = join(dirname(realpathSync(fileURLToPath(import.meta.url))), "default.json");
export default existsSync(defaultJson)
  ? withGlobalGitignore(JSON.parse(readFileSync(defaultJson, "utf8")))
  : {};
