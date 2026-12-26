{ config, lib, primaryUser, disko, ... }:

{
  imports = [
    disko.nixosModules.disko
    ./disko.nix
  ];

  options.repos = {
    nixos = {
      dir = lib.mkOption { type = lib.types.str; default = "/home/${primaryUser}/src/nixos-config"; };
      url = lib.mkOption { type = lib.types.str; default = "git@github.com:Gee-Bee/nixos-config.git"; };
    };
    secrets.dir = lib.mkOption { type = lib.types.str; default = "/home/${primaryUser}/src/.dotfiles"; };
  };

  config = {
    nix.settings.accept-flake-config = true;
  };
}
