/* Workflow: copy prd.json, run, paste the clipboard (diff + tests) into the reviewer chat.
   Fix round: copy the new prd.json and run again (confirm keeping the base commit).
   When accepted, squash all WIP commits into one, then push (never before).
  ralph-tui-paste
  ralph-tui-paste --no-tui
  ralph-tui-squash "feat: message"
*/
{ pkgs, llm-agents, ... }:

let
  ralphTuiPkg = llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.ralph-tui;

  ralphConfig = pkgs.writeText "ralph-tui-config.toml" ''
    # Matches ralph-tui 0.12.0 schema; silences auto-upgrade check that fails on missing bunx.
    configVersion = "2.1"
    agent = "pi"
    autoCommit = true
  '';

    ralphTuiPaste = pkgs.writeShellApplication {
    name = "ralph-tui-paste";
    runtimeInputs = [ pkgs.coreutils pkgs.gawk pkgs.git pkgs.tmux pkgs.wl-clipboard ralphTuiPkg ];
    text = ''
      [ -z "$(git status --porcelain)" ] || { echo "dirty tree: commit or stash first" >&2; exit 1; }
      git var GIT_AUTHOR_IDENT >/dev/null
      mkdir -p .ralph-tui
      if [ -s .ralph-tui/base-commit ]; then
        base=$(< .ralph-tui/base-commit)
        echo "Existing base-commit: $(git log -1 --oneline "$base")"
        git log --oneline "$base"..HEAD
        read -r -p "Reuse this base (fix round)? [Y/n] " ans
        case "$ans" in [nN]*) rm .ralph-tui/base-commit ;; esac
      fi
      [ -s .ralph-tui/base-commit ] || git rev-parse HEAD > .ralph-tui/base-commit
      wl-paste > .ralph-tui/prd.json
      # ralph-tui waits for Enter/s at 'Ready' — no auto-start flag. Pipe watches for
      # 'Ready' in pane output (ESC-separated, no newlines) and sends 's' immediately.
      # tmux runs pipe with server env → absolute binaries, socket from $TMUX.
      # trap cleans pipe on exit (awk closed it on match; this handles --no-tui/Ctrl+C).
      pane="''${TMUX_PANE:-}"
      if [ -n "$pane" ]; then
        case " $* " in
          *" --no-tui "*|*" --headless "*|*" --parallel "*) ;;
          *)
            trap 'tmux pipe-pane -t "$pane" || true' EXIT
            awk_cmd="$(command -v awk)"
            tmux_cmd="$(command -v tmux)"
            tmux pipe-pane -t "$pane" "$awk_cmd -v RS='\033' '/Ready/{system(\"$tmux_cmd -S ''${TMUX%%,*} send-keys -t $pane s\"); exit}'"
            ;;
        esac
      fi
      ralph-tui run --no-setup --prd .ralph-tui/prd.json "$@" || true
      {
        git status --short
        git diff -U1 --no-prefix "$(< .ralph-tui/base-commit)"
      } | wl-copy
      echo "diff copied"
    '';
  };

  ralphTuiSquash = pkgs.writeShellApplication {
    name = "ralph-tui-squash";
    runtimeInputs = [ pkgs.coreutils pkgs.git ];
    text = ''
      base=$(< .ralph-tui/base-commit)
      git merge-base --is-ancestor "$base" HEAD
      git add -A
      git reset --soft "$base"
      git commit -m "$1"
      rm .ralph-tui/base-commit
    '';
  };
in
{
  environment.systemPackages = [ ralphTuiPkg ralphTuiPaste ralphTuiSquash ];

  systemd.user.tmpfiles.rules = [
    "L+ %h/.config/ralph-tui/config.toml - - - - ${ralphConfig}"
  ];

  environment.etc."git/gitignore-global".text = ''
    .ralph-tui/
  '';
}