/* Pack the current repo with the auto-detected stack profile:
  repomix-auto
  repomix-auto -p js
  ls -lh /tmp/repo--*.txt
*/
{ lib, pkgs, ... }:

let
  # Single source of truth shared with manual `repomix` runs (see ./default.nix tmpfiles rule).
  baseConfig = builtins.fromJSON (builtins.readFile ./default.json);

  # Whole-stack ignore sets, keyed by what repomix-auto detects from the repo root.
  stackIgnores = {
    base = [ ];
    rails = [
      "test/**"
      "spec/**"
      "app/assets/**"
      "app/views/**"
      "lib/tasks/**"
      "config/locales/**"
      "db/migrate/**"
      "db/structure.sql"
      "docs/**"
      "bin/**"
      "public/**"
      "tmp/**"
      "log/**"
      "storage/**"
    ];
    js = [ "dist/**" "build/**" "coverage/**" ".next/**" ".nuxt/**" "**/*.min.*" ];
  };

  # Project-specific extras, keyed by repo/submodule directory name (submodules use "<name>/<subpath>").
  projectIgnores = {
    library = [ "**/*.xsl" ];
  };

  profileConfig = profile: baseConfig // {
    ignore = baseConfig.ignore // {
      customPatterns = baseConfig.ignore.customPatterns ++ profile;
    };
  };

  profileArgs = builtins.concatStringsSep " " (builtins.attrNames stackIgnores);

  repomixAuto = pkgs.writeShellApplication {
    name = "repomix-auto";
    runtimeInputs = [ pkgs.coreutils pkgs.git pkgs.jq pkgs.repomix ];
    text = builtins.readFile ./auto.sh;
  };
in
{
  environment.etc =
    builtins.listToAttrs
      (lib.mapAttrsToList
        (name: ignores: {
          name = "repomix/profiles/${name}.json";
          value.text = builtins.toJSON (profileConfig ignores);
        })
        stackIgnores)
    // {
      "repomix/projects.json".text = builtins.toJSON projectIgnores;
      "repomix/global-gitignore.mjs".source = ./global-gitignore.mjs;
      "fish/completions/repomix-auto.fish".text = ''
        complete -c repomix-auto -f
        complete -c repomix-auto -s p -l profile -d 'Stack profile to pack with' -xa '${profileArgs}'
        complete -c repomix-auto -s h -l help -d 'Show usage'
      '';
    };

  # Auto-packed output lands in /tmp/repo--<project>[--<submodule>].txt next to these configs.
  environment.systemPackages = [ repomixAuto ];
}
