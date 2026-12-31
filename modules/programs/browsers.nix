{ pkgs, ... }:

{
  programs.firefox = {
    enable = true;
    # Also read by firefox-devedition via /etc/firefox/policies/policies.json
    policies.Preferences."browser.startup.page" = {
      Value = 3; # resume previous browser session
      Status = "default";
    };
  };

  environment.etc."opt/chrome/policies/managed/restore-session.json".text = builtins.toJSON {
    RestoreOnStartup = 1; # restore last session
  };

  environment.systemPackages = with pkgs; [
    firefox-devedition
    google-chrome
  ];
}
