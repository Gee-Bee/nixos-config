{
  nixConfig = {
    extra-substituters = [
      "https://noctalia.cachix.org"
      "https://cache.numtide.com"
    ];
    extra-trusted-public-keys = [
      "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Do not add nixpkgs.follows: this input substitutes from its own cache, keyed on its own nixpkgs revision.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # Tracks the upstream cachix branch for prebuilt binaries.
    # Do not add nixpkgs.follows: this input substitutes from its own cache, keyed on its own nixpkgs revision.
    luciole.url = "github:noctalia-dev/luciole/cachix";
    # Do not add nixpkgs.follows: this input substitutes from its own cache, keyed on its own nixpkgs revision.
    umbriel.url = "github:noctalia-dev/umbriel/cachix";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    /* Update non-flake pins (must be run from the repo root):
       nix shell --inputs-from . nixpkgs#nix-prefetch-docker nixpkgs#curl -c bash scripts/update/pin-versions.sh
       Re-resolve the rewritten Freebuff URLs afterwards:
       nix flake update freebuff-cli-src freebuff-desktop-src
    */
    fla-models-src = {
      /* Test local fla-models changes without pushing (run from fla-models in fish):
        nix-test --override-input fla-models-src path:(pwd)
      */
      url = "github:Gee-Bee/fla-models"; flake = false;
    };
    freebuff-cli-src = {
      url = "https://github.com/CodebuffAI/codebuff-community/releases/download/freebuff-v0.2.39/freebuff-linux-x64-baseline.tar.gz";
      flake = false;
    };
    freebuff-desktop-src = {
      url = "https://github.com/CodebuffAI/codebuff-community/releases/download/freebuff-desktop-v0.0.213/Freebuff-0.0.213-linux-x86_64.AppImage";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, ... }@inputs:
    let
      # Forward all flake inputs to NixOS modules without repeating their names.
      specialArgs = removeAttrs inputs [ "self" "nixpkgs" ];
      mkHost =
        name:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          inherit specialArgs;
          modules = [
            ./configuration.nix
            ./hosts/${name}
            { networking.hostName = name; }
          ];
        };
    in
    {
      nixosConfigurations = nixpkgs.lib.genAttrs (builtins.attrNames (
        nixpkgs.lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./hosts)
      )) mkHost;
    };
}
