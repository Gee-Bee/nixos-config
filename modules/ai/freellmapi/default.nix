/* Reload after editing ~/src/.dotfiles/ai-keys.yaml:
  systemctl --user stop freellmapi
  curl -fsS http://127.0.0.1:4000/api/ping
*/

/* Update image (pinned by digest in ./image.json; flake update does not touch Docker images):
  nix shell --inputs-from . nixpkgs#nix-prefetch-docker nixpkgs#curl -c bash scripts/update/pin-versions.sh
  systemctl --user stop freellmapi
  curl -fsS http://127.0.0.1:4000/api/ping
*/

/* Audit the model sync without changing anything (same script the timer runs, but read-only):
  freellmapi-models-sync --dry-run
  cat ~/.local/state/freellmapi/models-sync/latest.log
*/

/* Reference catalogs for discovering new providers (then add them to allowedPlatforms and ai-keys.yaml):
  https://github.com/nejib1/Free-LLM
  https://github.com/mnfst/awesome-free-llm-apis
  https://github.com/open-free-llm-api/awesome-freellm-apis
  https://github.com/amardeeplakshkar/awesome-free-llm-apis
*/

/* Simple backup (no sudo needed in rootless Docker):
  mkdir -p ~/backups/freellmapi
  docker cp freellmapi:/app/server/data/freeapi.db ~/backups/freellmapi/freeapi.db
  cp ~/.local/state/freellmapi/.env ~/backups/freellmapi/.env

  Restore:
  cp ~/backups/freellmapi/.env ~/.local/state/freellmapi/.env
  docker cp ~/backups/freellmapi/freeapi.db freellmapi:/app/server/data/freeapi.db
  systemctl --user restart freellmapi
*/

/* Non-declarative UI settings in http://freellmapi.localhost:4000:
  - Global Routing strategy: "Balanced" (single native "Default" chain with auto_include_new_models = 1; pi and qwen use auto and auto:fast).
  - Compression: "lossless" (never "standard"/"aggressive" — toolfilter cuts diffs and file reads).
  - One-time cleanup in the Default chain: turn off Cloudflare "Mistral Small 3.1" (400 ThinkChunk error) and Cloudflare "Llama 4 Scout" (returns empty completions).
*/
{ config, lib, pkgs, primaryUser, ... }:

let
  port = 4000;
  backendPort = 4001;
  listenAddr = "127.0.0.1:${toString port}";
  backendAddr = "127.0.0.1:${toString backendPort}";
  stateDir = "/home/${primaryUser}/.local/state/freellmapi";
  providerKeysFile = "${config.repos.secrets.dir}/ai-keys.yaml";
  masterKeyFile = "${stateDir}/api-key";
  baseUrl = "http://${listenAddr}/v1";
  configJson = "${stateDir}/config.json";
  envFile = "${stateDir}/.env";
  adminPasswordFile = "${stateDir}/admin-password";

  # Allowlist of platforms this gateway may run keys for; 00_prepare.sh filters ai-keys.yaml through it and 01_keys-sync.sh fails on any enabled key outside it.
  allowedPlatforms = [ "google" "cloudflare" "openrouter" "zhipu" "nvidia" "radeon" ];
  allowedPlatformsJson = lib.escapeShellArg (builtins.toJSON allowedPlatforms);

  # Image pulled at build time from the digest in ./image.json and loaded into Docker by loadImage below, so the gateway starts offline.
  apiImage = pkgs.dockerTools.pullImage (lib.importJSON ./image.json);

  loadImage = pkgs.writeShellScript "freellmapi-load" ''
    ${pkgs.docker}/bin/docker image inspect ${apiImage.imageName}:${apiImage.imageTag} >/dev/null 2>&1 ||
      ${pkgs.docker}/bin/docker load -i ${apiImage}
  '';

  composeFile = pkgs.writeText "freellmapi-compose.yml" ''
    services:
      freellmapi:
        # Pinned so a reload cannot silently change routing behaviour; bump the tag in ./image.json when updating.
        image: ${apiImage.imageName}:${apiImage.imageTag}
        container_name: freellmapi
        # In rootless Docker, container UID 0 maps to the host user for directory traversal; the entrypoint drops to UID 1000, so config.json is 0644 inside the 0700 stateDir.
        user: "0:0"
        # Backend port is different from the socket-activated proxy port so ExecStartPost can poll it.
        ports:
          - "${backendAddr}:3001"
        env_file:
          - "${envFile}"
        environment:
          FREEAPI_CONFIG_PATH: "/run/freellmapi/config.json"
          # Key health is judged from real traffic; skip background probe requests to the free tiers.
          COOLDOWN_PROBE_DISABLED: "1"
        volumes:
          - "freellmapi-data:/app/server/data"
          - "${configJson}:/run/freellmapi/config.json:ro"
        # systemd owns restarts; no pull policy so wakeups work offline.
        restart: "no"
    volumes:
      freellmapi-data:
        name: freellmapi-data
  '';

  prepareScript = pkgs.writeShellApplication {
    name = "freellmapi-prepare";
    runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.yq-go ];
    text = builtins.readFile ./00_prepare.sh;
  };

  # auth-lib.sh is concatenated instead of sourced so shellcheck sees the helpers in the same script.
  keysSyncScript = pkgs.writeShellApplication {
    name = "freellmapi-keys-sync";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.jq ];
    text = builtins.concatStringsSep "\n" [
      (builtins.readFile ./auth-lib.sh)
      (builtins.readFile ./01_keys-sync.sh)
    ];
  };

  modelsSyncScript = pkgs.writeShellApplication {
    name = "freellmapi-models-sync";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.docker pkgs.jq pkgs.libnotify pkgs.systemd ];
    text = builtins.concatStringsSep "\n" [
      (builtins.readFile ./auth-lib.sh)
      (builtins.readFile ./02_models-sync.sh)
    ];
  };
in
{
  options.ai.gateway = lib.mkOption {
    type = lib.types.attrs;
    readOnly = true;
    default = { inherit baseUrl masterKeyFile; };
  };

  config = {
    # Interactive entry point for auditing the model sync; the units below run it unattended.
    environment.systemPackages = [ modelsSyncScript ];

    # 01_keys-sync.sh reconciles keys after start and deletes stale sync:* rows removed from ai-keys.yaml; manual and "disabled" rows stay untouched.
    systemd.user.services.freellmapi = {
      after = [ "docker.service" ];
      wants = [ "docker.service" ];
      unitConfig.StopWhenUnneeded = true;
      environment.DOCKER_HOST = "unix://%t/docker.sock";
      path = [ pkgs.docker pkgs.docker-compose ];
      serviceConfig = {
        ExecStartPre = [
          "${lib.getExe prepareScript} ${providerKeysFile} ${configJson} ${envFile} ${adminPasswordFile} ${allowedPlatformsJson}"
          "${loadImage}"
        ];
        ExecStart = "${pkgs.docker-compose}/bin/docker-compose -p freellmapi -f ${composeFile} up --remove-orphans";
        ExecStartPost = "${lib.getExe keysSyncScript} http://${backendAddr} ${adminPasswordFile} ${masterKeyFile} ${configJson} ${allowedPlatformsJson}";
        ExecStop = "${pkgs.docker-compose}/bin/docker-compose -p freellmapi -f ${composeFile} down";
        TimeoutStartSec = "3min";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # Socket activation: the first connection on the public port starts the gateway and its proxy.
    systemd.user.sockets.freellmapi-proxy = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${listenAddr}" ];
    };

    systemd.user.services.freellmapi-proxy = {
      # Stop the proxy if the backend crashes so the next request triggers a clean socket activation.
      bindsTo = [ "freellmapi.service" ];
      after = [ "freellmapi.service" ];
      serviceConfig.ExecStart =
        "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=30min ${backendAddr}";
    };

    # 02_models-sync.sh runs against the public port so its probes also keep freellmapi-proxy's idle timer alive.
    systemd.user.services.freellmapi-models-sync = {
      after = [ "freellmapi.service" ];
      partOf = [ "freellmapi.service" ];
      wantedBy = [ "freellmapi.service" ];
      environment.DOCKER_HOST = "unix://%t/docker.sock";
      serviceConfig = {
        Type = "oneshot";
        # ExecCondition belongs to [Service]: in [Unit] systemd ignores it and the script runs against a stopped gateway.
        ExecCondition = "${pkgs.systemd}/bin/systemctl --user is-active --quiet freellmapi.service";
        ExecStart = "${lib.getExe modelsSyncScript} --apply";
        # 30min: probe_tools and probe_reachability allow 60s each, so a full --force pass over every managed and catalog row must not be killed mid-pass.
        TimeoutStartSec = "30min";
      };
    };

    systemd.user.timers.freellmapi-models-sync = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = false;
      };
    };
  };
}
