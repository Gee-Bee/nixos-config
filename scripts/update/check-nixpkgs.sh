#!/usr/bin/env bash
# Reports non-nixpkgs dependencies that may be simplified. Read-only; run from the repo root:
#   bash scripts/update/check-nixpkgs.sh
# Checks live nixos-unstable; NIXPKGS_REF=nixpkgs checks flake.lock instead (CI does).
set -euo pipefail
shopt -s globstar nullglob

# "<flake.lock input> <nixpkgs attr>": only what the input name does not imply.
EXTRA_PKGS=(
  "llm-agents pi-coding-agent"
  "llm-agents ralph-tui"
  "llm-agents freebuff"
  "llm-agents antigravity-cli"
  "freebuff-desktop-src freebuff-desktop"
)
# "<name> <nixpkgs attr> [owner/repo]": deferred, not in flake.lock yet.
PENDING=("pollen pollen-desktop noctalia-dev/pollen")

inputs=$(jq -r '.nodes.root.inputs | keys[]' flake.lock)
has_input() { grep -qxF "$1" <<<"$inputs"; }

# "<source> <nixpkgs attr>"
checks=$(jq -r '.nodes as $n | $n.root.inputs | to_entries[] | .key as $k | $n[.value | strings]
  | select($k != "nixpkgs" and .flake != false and .inputs.nixpkgs != ["nixpkgs"] and .locked.owner != "Gee-Bee")
  | "\($k) \($k)"' flake.lock)
for f in modules/**/image.json; do
  checks+=$'\n'"$f $(basename "${f%/*}")"
done
for entry in "${EXTRA_PKGS[@]}"; do
  if has_input "${entry% *}"; then
    checks+=$'\n'$entry
  else
    echo "::warning::stale EXTRA_PKGS entry: $entry" >&2
  fi
done
findings=()
for entry in "${PENDING[@]}"; do
  read -r name attr repo <<<"$entry"
  if has_input "$name"; then
    echo "::notice::$name is in flake.lock now; remove it from PENDING" >&2
    continue
  fi
  checks+=$'\n'"$name $attr"
  [[ -n $repo ]] || continue
  branch=$(git ls-remote --heads "https://github.com/$repo" cachix)
  [[ -z $branch ]] || findings+=("- \`$name\`: $repo has a \`cachix\` branch")
  for file in flake.nix README.md; do
    text=$(curl -fsSL --max-time 30 "https://raw.githubusercontent.com/$repo/HEAD/$file")
    if grep -qE 'cachix\.org|substituters' <<<"$text"; then
      findings+=("- \`$name\`: $repo \`$file\` mentions a binary cache")
    fi
  done
done

attrs=$(awk '{print $2}' <<<"$checks" | jq -Rnc '[inputs | select(. != "")]')
# shellcheck disable=SC2016 # ${...} below is Nix, not bash
found=$(nix eval --raw --inputs-from path:. "${NIXPKGS_REF:-github:NixOS/nixpkgs/nixos-unstable}#legacyPackages.x86_64-linux" --apply '
  ps: builtins.concatStringsSep "" (map (n:
    let r = builtins.tryEval (let p = ps.${n} or null; in
      if (p.type or "") == "derivation"
      then "${n} ${p.version or "?"} ${toString (p.meta.homepage or "-")}\n"
      else "");
    in if r.success then r.value else "")
  (builtins.fromJSON '"''$attrs''"'))')

while read -r src attr; do
  while read -r name version home; do
    [[ $name == "$attr" ]] || continue
    note=
    if [[ $src == *image.json ]] || grep -rqF --include='*.nix' "$src.nixosModules" .; then
      note=" — check NixOS module parity first"
    fi
    findings+=("- \`$attr\` $version ($home) is in nixpkgs; now from \`$src\`$note")
  done <<<"$found"
done <<<"$checks"

((${#findings[@]})) || exit 0
printf '%s\n' "Possible simplifications (verify the homepage: names can collide):" "" "${findings[@]}"
