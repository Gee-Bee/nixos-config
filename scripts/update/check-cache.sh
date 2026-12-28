#!/usr/bin/env bash
# Usage: ./scripts/update/check-cache.sh <hostname>  (e.g. t530, t530i)
# Checks `nix build --dry-run` for heavy source builds (kernel, Qt, LLVM, Rust, browsers).
# Ignores trivial local NixOS derivations (etc, units, linux-*-modules).
# Exit codes: 0 = OK (binary cache), 1 = heavy cache miss, 2 = nix eval/build-plan error.
set -euo pipefail

host=$1
pkg='linux-[0-9.]+(-(rc|zen|hardened)[0-9]+)?|((lib)?llvm|clang|gcc|rustc|mesa|ffmpeg|qtbase|qtdeclarative|qtwebengine|webkitgtk|chromium(-unwrapped)?|electron(-unwrapped)?|noctalia(-shell)?|umbriel|xdg-desktop-portal-umbriel|luciole)-[0-9][^/ ]*'
heavy="/nix/store/[a-z0-9]{32}-($pkg)\.drv"

if ! plan=$(nix build --dry-run --accept-flake-config \
  "path:.#nixosConfigurations.$host.config.system.build.toplevel" 2>&1); then
  printf 'nix build evaluation failed for %s:\n%s\n' "$host" "$plan" >&2
  exit 2
fi

to_build=$(awk '/^(this derivation|these [0-9]+ derivations) will be built:/{flag=1; next} /^(this path|these [0-9]+ paths) will be fetched/{flag=0} flag' <<< "$plan")

if hits=$(grep -E "$heavy" <<< "$to_build"); then
  printf 'cache miss — heavy build detected for %s:\n%s\n' "$host" "$hits" >&2
  exit 1
fi
