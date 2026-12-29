#!/usr/bin/env bash
# Updates pins that `nix flake update` cannot handle (non-flake URLs and OCI image digests).
# Run from the repository root:
#   nix shell --inputs-from . nixpkgs#nix-prefetch-docker nixpkgs#curl -c bash scripts/update/pin-versions.sh
# Does not run `nix flake update`; afterwards run `nix flake update` (or `nix flake update freebuff-cli-src freebuff-desktop-src` for Freebuff only).
set -euo pipefail

image=ghcr.io/tashfeenahmed/freellmapi
image_json=modules/ai/freellmapi/image.json
freebuff=https://github.com/CodebuffAI/codebuff-community

latest() { # repo, tag prefix
  git ls-remote --tags --refs "$1" "refs/tags/$2*" |
    sed -n "s#.*refs/tags/$2\([0-9]*\.[0-9]*\.[0-9]*\)\$#\1#p" |
    sort -V | tail -n1
}

warn() { echo "::warning::$*" >&2; }
reachable() { curl -fsIL -o /dev/null "$1"; }

cli=$(latest "$freebuff" freebuff-v)
desktop=$(latest "$freebuff" freebuff-desktop-v)
api=$(latest https://github.com/tashfeenahmed/freellmapi v)

if [[ -n $cli ]] && reachable "$freebuff/releases/download/freebuff-v$cli/freebuff-linux-x64-baseline.tar.gz"; then
  sed -i -E "s#freebuff-v[0-9.]+/#freebuff-v$cli/#" flake.nix
else
  warn "skipping freebuff-cli"
fi

if [[ -n $desktop ]] && reachable "$freebuff/releases/download/freebuff-desktop-v$desktop/Freebuff-$desktop-linux-x86_64.AppImage"; then
  sed -i -E "s#freebuff-desktop-v[0-9.]+/Freebuff-[0-9.]+-#freebuff-desktop-v$desktop/Freebuff-$desktop-#" flake.nix
else
  warn "skipping freebuff-desktop"
fi

if [[ -n $api ]] && ! grep -qF "\"v$api\"" "$image_json" 2>/dev/null; then
  mkdir -p "$(dirname "$image_json")"
  if nix-prefetch-docker --image-name "$image" --image-tag "v$api" \
    --final-image-tag "v$api" --os linux --arch amd64 --json --quiet > "$image_json.tmp"; then
    mv "$image_json.tmp" "$image_json"
  else
    rm -f "$image_json.tmp"
    warn "skipping freellmapi"
  fi
fi
