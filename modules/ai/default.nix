{ pkgs, ... }:

{
  imports = [
    ./freellmapi
    ./pi.nix
    ./qwen-code.nix
    ./freebuff.nix
    ./repomix.nix
    ./agent-instructions.nix
    ./ai-antigravity.nix
  ];

  environment.systemPackages = [
    # Expose jq on global PATH so agent shell commands do not fail with command not found.
    pkgs.jq
  ];
}