{ config, lib, pkgs, primaryUser, ... }:

{
  # --- USER PROFILES & HARDENING ---
  security.sudo.wheelNeedsPassword = false; # single-user workstation, physical access required anyway

  users.users.${primaryUser} = {
    isNormalUser = true;
    description = lib.toUpper primaryUser;
    linger = false; # disable linger; user has no long-running systemd services
    extraGroups = [
      "networkmanager"
      "wheel"
    ];
  };

  # Raise fd/memlock limits for Electron apps, containers and media workloads
  security.pam.loginLimits = [
    { domain = "*"; item = "nofile"; type = "-"; value = "65535"; }
    { domain = "*"; item = "memlock"; type = "-"; value = "unlimited"; }
  ];

  systemd.user.services.secrets-make = {
    description = "Run secrets Makefile default target";
    wantedBy = [ "default.target" ];
    unitConfig = {
      ConditionPathExists = "${config.repos.secrets.dir}/Makefile";
      ConditionUser = primaryUser;
    };
    path = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnumake ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.gnumake}/bin/make -C ${config.repos.secrets.dir}";
    };
  };
}
