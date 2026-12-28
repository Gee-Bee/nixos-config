{ config, ... }:

let
  # Named agent-instructions.md (not AGENTS.md) so tools don't double-load it when editing modules/ai/*.
  # Injected into every agent session across all projects; keep it terse.
  instructionsFile = "${config.repos.nixos.dir}/modules/ai/agent-instructions.md";
in
{
  systemd.user.tmpfiles.rules = [
    "L+ %h/.config/pi/AGENTS.md - - - - ${instructionsFile}"
    "L+ %h/.config/qwen/QWEN.md - - - - ${instructionsFile}"
    "L+ %h/.AGENTS.md - - - - ${instructionsFile}" # Freebuff reads ~/.AGENTS.md
    "L+ %h/.gemini/AGENTS.md - - - - ${instructionsFile}" # agy reads ~/.gemini/AGENTS.md
  ];
}
