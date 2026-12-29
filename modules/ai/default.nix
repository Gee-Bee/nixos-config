{ pkgs, ... }:

{
  imports = [
    ./freellmapi
    ./pi.nix
    ./freebuff.nix
    ./ralph-tui.nix
    ./repomix
    ./agent-instructions.nix
    ./ai-antigravity.nix
  ];

  environment.systemPackages = [
    # Expose jq on global PATH so agent shell commands do not fail with command not found.
    pkgs.jq
  ];
}