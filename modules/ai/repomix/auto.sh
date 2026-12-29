# Pack the current git repo (or each initialized submodule separately) into
# /tmp/repo--<project>[--<submodule>].txt using /etc/repomix/{profiles,projects.json}.
profiles_dir="/etc/repomix/profiles"
projects_file="/etc/repomix/projects.json"
forced_profile=""
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

die() { echo "repomix-auto: error: $*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      cat <<'EOF'
Usage: repomix-auto [-p|--profile <base|rails|js>]
Packs the repo (or each submodule) into /tmp/repo--<project>[--<submodule>].txt.
EOF
      exit 0 ;;
    -p|--profile)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "option $1 requires a profile"
      forced_profile=$2; shift 2 ;;
    --profile=*)
      forced_profile=${1#--profile=}
      [ -n "$forced_profile" ] || die "option --profile requires a profile"
      shift ;;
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
    | .ignore.customPatterns += (
        ($proj[0][$p] // [])
        + (if $s == "" then [] else ($proj[0]["\($p)/\($s)"] // []) end)
        + $extra
      )' "$profiles_dir/$stack.json" > "$cfg"

  printf 'target: %s\nstack: %s\noutput: %s\n' "$dir" "$stack" "$out"
  env -C "$dir" repomix -c "$cfg"
}

if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
  pack_dir "$PWD" "$(basename "$PWD")"
  exit 0
fi

repo_root="$(git rev-parse --show-toplevel)"
super_root="$(git rev-parse --show-superproject-working-tree)"

if [ -n "$super_root" ]; then
  pack_dir "$repo_root" "$(basename "$super_root")" "$(realpath --relative-to="$super_root" "$repo_root")"
  exit 0
fi

project="$(basename "$repo_root")"
sub_paths=()
if [ -f "$repo_root/.gitmodules" ]; then
  rc=0
  raw_subs="$(git config --file "$repo_root/.gitmodules" --get-regexp '^submodule\..*\.path$')" || rc=$?
  [ "$rc" -le 1 ] || die "cannot read $repo_root/.gitmodules"
  [ -z "$raw_subs" ] || mapfile -t sub_paths < <(printf '%s\n' "$raw_subs" | cut -d' ' -f2-)
fi

if [ "${#sub_paths[@]}" -eq 0 ]; then
  pack_dir "$repo_root" "$project"
  exit 0
fi

extra_json="$(printf '%s\n' "${sub_paths[@]}" | jq -Rn '[inputs + "/**"]')"
pack_dir "$repo_root" "$project" "" "$extra_json"

for sub in "${sub_paths[@]}"; do
  if [ -e "$repo_root/$sub/.git" ]; then
    pack_dir "$repo_root/$sub" "$project" "$sub"
  else
    echo "repomix-auto: skipping uninitialized submodule: $sub" >&2
  fi
done
