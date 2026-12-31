{ pkgs, ... }:

{
  environment.systemPackages = with pkgs; [
    go
    gopls
  ];

  # Keep Go workspace/module cache out of HOME root (~/go).
  environment.sessionVariables.GOPATH = "$HOME/.local/share/go";
}
