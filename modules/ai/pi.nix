{ config, pkgs, llm-agents, primaryUser, ... }:

let
  gw = config.ai.gateway;

  # From the input's packages output (not the overlay) so it substitutes from its binary cache.
  llmAgentsPackages = llm-agents.packages.${pkgs.stdenv.hostPlatform.system};

  /* pig alternative;
    PIG_CODING_AGENT_DIR="$HOME/.config/pi" PI_CODING_AGENT_SESSION_DIR="$HOME/.local/state/pi/sessions" nix run github:Pi-in-Go/PiG
  */
  piModels = pkgs.writeText "pi-models.json" (builtins.toJSON {
    providers.freellmapi = {
      baseUrl = gw.baseUrl;
      api = "openai-completions";
      # Load master key directly from disk so no secret lands in /nix/store or global env.
      apiKey = "!cat ${gw.masterKeyFile}";
      authHeader = true;
      models = [
        { id = "auto"; }
        { id = "auto:fast"; }
      ];
    };
  });
in
{
  environment.systemPackages = [ llmAgentsPackages.pi ];

  environment.sessionVariables = {
    # Used verbatim without an /agent suffix; requires one re-login after first nix-up.
    PI_CODING_AGENT_DIR = "/home/${primaryUser}/.config/pi";
    PI_CODING_AGENT_SESSION_DIR = "/home/${primaryUser}/.local/state/pi/sessions";
  };

  # Leave settings.json unmanaged and writable so /model persists.
  systemd.user.tmpfiles.rules = [
    "L+ %h/.config/pi/models.json - - - - ${piModels}"
  ];
}
