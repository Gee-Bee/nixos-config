{ pkgs, llm-agents, ... }:

let
  agy = pkgs.writeShellApplication {
    name = "agy";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      export XDG_CONFIG_HOME="''${XDG_CONFIG_HOME:-$HOME/.config}"
      export XDG_DATA_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}"
      export XDG_STATE_HOME="''${XDG_STATE_HOME:-$HOME/.local/state}"
      export XDG_CACHE_HOME="''${XDG_CACHE_HOME:-$HOME/.cache}"
      export HOME="$XDG_STATE_HOME/agy-home"
      mkdir -p "$HOME"
      exec ${llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.antigravity-cli}/bin/agy "$@"
    '';
  };
in
{
  # nixpkgs' antigravity is the IDE (renamed antigravity-ide); llm-agents ships the agy CLI.
  # Its free plan runs on Google's own weekly quota, separate from the AI gateway's keys.
  # From the input's packages output (not the overlay) so it substitutes from its binary cache.
  # Wrap HOME so hardcoded ~/.gemini lands in XDG state instead of HOME root, while preserving XDG_* dirs.
  environment.systemPackages = [ agy ];
}
