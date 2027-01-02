{ lib, pkgs, ... }:

{
  programs.git = {
    enable = true;
    package = pkgs.gitFull; # gitk
    config = [
      {
        user.useConfigOnly = true; # fail instead of guessing identity
        core.excludesFile = "/etc/static/git/gitignore-global";
        init.defaultBranch = "main"; # Git defaults to master
        diff = {
          algorithm = "histogram"; # cleaner hunks than default myers
          colorMoved = "default"; # highlight moved lines (TTY only)
        };
        merge.conflictStyle = "zdiff3"; # include common ancestor in conflicts
        fetch.prune = true; # drop deleted remote branches
        pull.ff = "only"; # reject implicit merge commits
        push = {
          autoSetupRemote = true; # set upstream on first push
          useForceIfIncludes = true; # protect --force-with-lease against background fetch
        };
      }
      # Keep last so local overrides win (a single attrset sorts it before [init]..[user]).
      { include.path = "~/.config/git/local"; }
    ];
  };

  # Base empty file so feature modules can append ignores without leaving a dangling excludesFile if none do.
  environment.etc."git/gitignore-global".text = lib.mkDefault "";

  # Resolves inside FHS sandboxes (vscode.fhs); a direct /etc/gitconfig target dangles there.
  # Remove legacy ~/.gitconfig and expose the system gitconfig via XDG instead.
  systemd.user.tmpfiles.rules = [
    "r %h/.gitconfig"
    "L+ %h/.config/git/config - - - - /etc/static/gitconfig"
  ];
}
