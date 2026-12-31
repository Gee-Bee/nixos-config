# Pack the current git repo (or each initialized submodule) into /tmp/repo--<project>[--<submodule>].txt.
profiles_dir="/etc/repomix/profiles"
projects_file="/etc/repomix/projects.json"
umask 077
forced_profile=""
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

die() { echo "repomix-auto: error: $*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      printf 'Usage: repomix-auto [-p|--profile <base|rails|js>]\n'
      exit 0 ;;
    -p|--profile)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "option $1 requires a profile"
      forced_profile=$2; shift 2 ;;
    *) die "unsupported argument: $1" ;;
  esac
done

[ -z "$forced_profile" ] || [ -f "$profiles_dir/$forced_profile.json" ] \
  || die "unknown profile: $forced_profile"

pack_dir() {
  local dir=$1 project=$2 sub=${3:-} extra_json=${4:-[]}
  local stack=${forced_profile:-base}
  if [ -z "$forced_profile" ]; then
    if [ -f "$dir/Gemfile" ]; then stack="rails"
    elif [ -f "$dir/package.json" ]; then stack="js"
    fi
  fi

  local out="/tmp/repo--${project}${sub:+--${sub//\//--}}.txt"
  local base="${out##*/}"
  local cfg="$tmpdir/${base%.txt}.json"
  jq --arg out "$out" --arg p "$project" --arg s "$sub" --argjson extra "$extra_json" \
     --slurpfile proj "$projects_file" '
    .output.filePath = $out
    | .ignore.customPatterns += (($proj[0][$p] // [])
        + (if $s == "" then [] else ($proj[0]["\($p)/\($s)"] // []) end) + $extra)
  ' "$profiles_dir/$stack.json" > "$cfg"

  if [ -f /etc/repomix/global-gitignore.mjs ]; then
    local cfg_mjs="$tmpdir/${base%.txt}.mjs"
    printf 'import { withGlobalGitignore } from "/etc/repomix/global-gitignore.mjs";\nexport default withGlobalGitignore(%s);\n' \
      "$(<"$cfg")" > "$cfg_mjs"
    cfg="$cfg_mjs"
  fi

  printf 'target: %s\nstack: %s\noutput: %s\n' "$dir" "$stack" "$out"
  env -C "$dir" repomix -c "$cfg"
}

dir="$PWD"
project="$(basename "$PWD")"
sub=""
sub_paths=()
extra_json="[]"

if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ]; then
  dir="$(git rev-parse --show-toplevel)"
  super="$(git rev-parse --show-superproject-working-tree)"
  if [ -n "$super" ]; then
    project="$(basename "$super")"
    sub="$(realpath --relative-to="$super" "$dir")"
  else
    project="$(basename "$dir")"
    if [ -f "$dir/.gitmodules" ]; then
      rc=0
      raw_subs="$(git config --file "$dir/.gitmodules" --get-regexp '^submodule\..*\.path$')" || rc=$?
      [ "$rc" -le 1 ] || die "cannot read $dir/.gitmodules"
      [ -z "$raw_subs" ] || mapfile -t sub_paths < <(printf '%s\n' "$raw_subs" | cut -d' ' -f2-)
      [ "${#sub_paths[@]}" -eq 0 ] || extra_json="$(printf '%s\n' "${sub_paths[@]}" | jq -Rn '[inputs + "/**"]')"
    fi
  fi
fi

pack_dir "$dir" "$project" "$sub" "$extra_json"
for s in "${sub_paths[@]}"; do
  if [ -e "$dir/$s/.git" ]; then
    pack_dir "$dir/$s" "$project" "$s"
  else
    echo "repomix-auto: skipping uninitialized submodule: $s" >&2
  fi
done