{ pkgs, ... }:

{
  environment.systemPackages = [ pkgs.vscode.fhs ];

  # Bundled Copilot CLI/agent state from vscode.fhs; keeps ~/.copilot out of HOME root.
  environment.sessionVariables.COPILOT_HOME = "$HOME/.local/state/copilot";
}
