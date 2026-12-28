{ config, lib, pkgs, llm-agents, primaryUser, ... }:

let
  gw = config.ai.gateway;

  # From llm-agents' packages output (not the overlay) so qwen-code hits
  # cache.numtide.com instead of recompiling against our nixpkgs.
  llmAgentsPackages = llm-agents.packages.${pkgs.stdenv.hostPlatform.system};

  # "$version" = 4 and flat modelProviders.openai array are required by qwen-code's v4 schema.
  qwenSettings = pkgs.writeText "qwen-settings.json" (builtins.toJSON {
    "$version" = 4;
    general.enableAutoUpdate = false;
    privacy.usageStatisticsEnabled = false;
    model = {
      name = "auto";
      catalogRefresh = false;
    };
    modelProviders.openai = map (id: {
      inherit id;
      baseUrl = gw.baseUrl;
      envKey = "FREELLMAPI_API_KEY";
    }) [ "auto" "auto:fast" ];
    security.auth.selectedType = "openai";
    tools.approvalMode = "default";
  });

  qwenWrapper = pkgs.writeShellApplication {
    name = "qwen";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      export QWEN_HOME="/home/${primaryUser}/.config/qwen"
      export QWEN_RUNTIME_DIR="/home/${primaryUser}/.local/state/qwen"
      FREELLMAPI_API_KEY="$(cat ${lib.escapeShellArg gw.masterKeyFile})"
      export FREELLMAPI_API_KEY
      exec ${lib.getExe llmAgentsPackages.qwen-code} "$@"
    '';
  };
in
{
  # System layer overrides user/project settings natively, so no r %h/.config/qwen/settings.json is needed.
  environment.etc."qwen-code/settings.json".source = qwenSettings;

  environment.systemPackages = [ qwenWrapper ];
}
