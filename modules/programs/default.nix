{ pkgs, ... }:

{
  imports = [ ./browsers.nix ./fish-starship.nix ./git.nix ./go.nix ./tmux.nix ./vscode.nix ];

  # --- VIRTUALIZATION & DOCKER ---
  virtualisation.docker = {
    rootless = {
      enable = true;
      setSocketVariable = true;
    };
  };

  # --- BUILT-IN PROGRAMS & SERVICES ---
  programs = {
    gnupg.agent = {
      enable = true;
      pinentryPackage = pkgs.pinentry-qt;
    };
    ssh = {
      # plain ssh-agent, SSH kept out of gpg-agent (duplicated keys + TTLs)
      startAgent = true;
      extraConfig = "AddKeysToAgent yes"; # key loads into the agent on first use
    };
    neovim = {
      enable = true;
      defaultEditor = true;
      viAlias = true;
      vimAlias = true;
    };
  };

  # --- SYSTEM PACKAGES ---
  environment.systemPackages = with pkgs; [
    htop
    gnumake
    lshw
    remmina
    mpv
    vokoscreen-ng
    postman
    android-tools
    scrcpy
    pass qtpass
    jq yq-go
    docker-buildx
    showmethekey
    ffmpeg
    pwvucontrol
    safeeyes
  ];
}
