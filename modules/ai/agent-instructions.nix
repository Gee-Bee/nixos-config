{ config, ... }:

let
  # Named agent-instructions.md (not AGENTS.md) so tools don't double-load it when editing modules/ai/*.
  # Injected into every agent session across all projects through the symlinks below.
  #
  # Mechanism / cost: every line in agent-instructions.md is injected into every turn of every
  # session across all projects (sum_in grows by lines × reqs), competes for attention on weaker
  # models, and can deadlock against repo-level AGENTS.md rules (e.g. a global "must verify"
  # directive vs a local "no builds" ban triggers workarounds in /tmp).
  #
  # Why empty by default: the previous content (speculative style rules, diff-dumping rules,
  # blanket commit bans) added latency and out= tokens without preventing real bugs. This file
  # is the zero base: start from empty and earn every line back from real failures.
  #
  # Criteria before adding a line (all must hold):
  #   1. Fixes a real, repeated failure observed in sessions (not a hypothetical style preference).
  #   2. Applies to all projects (otherwise put it in that repo's AGENTS.md).
  #   3. Cannot be enforced deterministically (linter, test, git hook, permission, or wrapper).
  #   4. Uses concrete, unambiguous wording (no fuzzy adjectives like `long`, `unfamiliar`,
  #      `small`, `when available`, no single-language syntax) and does not conflict with
  #      repo-level AGENTS.md.
  #
  # Verification after adding a line: check it does not raise reqs or sum_out on weak models
  # (re-check against the empty baseline). When removing an agent tool, delete its symlink line
  # and comment together.
  instructionsFile = "${config.repos.nixos.dir}/modules/ai/agent-instructions.md";
in
{
  systemd.user.tmpfiles.rules = [
    "L+ %h/.config/pi/AGENTS.md - - - - ${instructionsFile}"
    "L+ %h/.AGENTS.md - - - - ${instructionsFile}" # Freebuff reads ~/.AGENTS.md
    "L+ %h/.local/state/agy-home/.gemini/AGENTS.md - - - - ${instructionsFile}" # agy reads ~/.gemini inside its wrapped HOME
  ];
}
