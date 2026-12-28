{ config, pkgs, lib, primaryUser, ... }:

let
  upgradeScript = pkgs.writeShellApplication {
    name = "upgrade-on-shutdown";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.git pkgs.nix pkgs.util-linux ];
    text = ''
      # Check the /nix/var/nix/profiles/system symlink itself (no -L, no trailing slash):
      # its mtime records the last new generation, while /nix/store paths all have 1970 mtimes.
      # Assigning to a variable means a failed `find` aborts the script under set -e.
      recentProfile=$(find /nix/var/nix/profiles/system -maxdepth 0 -mtime -7)
      [ -z "$recentProfile" ] || exit 0

      [ -d "${config.repos.nixos.dir}" ]

      cd "${config.repos.nixos.dir}"
      # Only follow the verified upstream branch; local feature branches must never be merged at shutdown.
      branch=$(runuser -u ${primaryUser} -- git branch --show-current)
      if [[ "$branch" != "main" ]]; then
        echo "upgrade-on-shutdown: branch is '$branch' (expected 'main'), skipping" >&2
        exit 0
      fi
      # Fast-forward only, so a diverged local history fails loudly instead of creating a merge commit.
      runuser -u ${primaryUser} -- git pull --ff-only https://github.com/Gee-Bee/nixos-config.git main

      host=$(< /proc/sys/kernel/hostname)
      # Bound the build below the unit's TimeoutStopSec so a stuck build still lets shutdown proceed.
      timeout 25m nix build --no-link "path:.#nixosConfigurations.$host.config.system.build.toplevel"
      # path:. bypasses libgit2 repository ownership checks when nixos-rebuild runs as root.
      ${config.system.build.nixos-rebuild}/bin/nixos-rebuild boot --flake path:.
    '';
  };
in
{
  options.services.upgrade-on-shutdown.enable =
    lib.mkEnableOption "weekly NixOS flake upgrade on shutdown";

  config = lib.mkIf config.services.upgrade-on-shutdown.enable {
    # Weekly rebuild at shutdown is acceptable on a docked workstation — deliberately ExecStop, not a timer.
    systemd.services.upgrade-on-shutdown = {
      description = "NixOS Flake Upgrade on Shutdown";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      before = [ "shutdown.target" "reboot.target" "poweroff.target" ];
      conflicts = [ "shutdown.target" "reboot.target" "poweroff.target" ];
      wantedBy = [ "multi-user.target" ]; # must stay active during runtime so ExecStop fires on shutdown

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStop = lib.getExe upgradeScript;
        TimeoutStopSec = "30min";
        # Show progress on the console during shutdown so it does not look frozen.
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
    };
  };
}
