{ pkgs, ... }:

{
  # Keep default usbmuxd (not usbmuxd2): exposes AFC synchronously before VolumeAdded.
  services.usbmuxd.enable = true;

  # Cold-loading reprobes USB mid-usbmuxd handshake.
  boot.blacklistedKernelModules = [ "apple-mfi-fastcharge" ];

  # HEIC/MOV thumbnails in Luciole
  environment.systemPackages = with pkgs; [
    libheif
    ffmpegthumbnailer
  ];

  systemd = {
    # GVfs exposes only :3/ (app docs), skipping afc://$udid/ (DCIM).
    user.services.ios-automount = {
      description = "Auto-mount iOS DCIM storage";
      wantedBy = [ "default.target" ];
      serviceConfig = {
        Restart = "always";
        RestartSec = 2;
        ExecStart = pkgs.writeShellScript "ios-automount" ''
          ${pkgs.glib}/bin/gdbus monitor --session --dest org.gtk.vfs.AfcVolumeMonitor |
          while read -r line; do
            case "$line" in *VolumeAdded*)
              udid=$(${pkgs.libimobiledevice}/bin/idevice_id -l | head -n1)
              [ -z "$udid" ] && continue

              # gio mount returns 2 both when locked and when already mounted
              [ -d "''${XDG_RUNTIME_DIR}/gvfs/afc:host=$udid" ] && continue

              ${pkgs.glib}/bin/gio mount "afc://$udid/" 2>/dev/null && continue

              # Locked: wait for unlock/Trust, then mount DCIM
              ${pkgs.libimobiledevice}/bin/idevicenotificationproxy -u "$udid" observe com.apple.mobile.lockdown.trusted_host_attached | grep -qm1 trusted_host_attached &&
                ${pkgs.glib}/bin/gio mount "afc://$udid/" 2>/dev/null || true
            ;; esac
          done
        '';
      };
    };

    services.usbmuxd-resume = {
      description = "Restart usbmuxd after system sleep";
      after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
      wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.systemd}/bin/systemctl try-restart usbmuxd.service";
      };
    };
  };
}
