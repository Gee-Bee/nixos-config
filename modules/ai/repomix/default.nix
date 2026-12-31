/* Manual run with the global config (symlinked to ./default.json, so --include for tests,
views or db/structure.sql is never blocked):
  repomix
  repomix --include 'test/**,db/structure.sql'
*/
{ config, lib, pkgs, ... }:

let
  # Generated from `repomix --help` so programs.fish.generateCompletions picks up every flag
  # without patching pkgs.repomix (which is an npm build we do not want to rebuild here).
  repomixManpage = pkgs.runCommand "repomix-manpage" {
    nativeBuildInputs = [ pkgs.help2man ];
  } ''
    mkdir -p "$out/share/man/man1"
    LC_ALL=C.UTF-8 HOME="$TMPDIR" help2man \
      --no-info \
      --version-string="${pkgs.repomix.version}" \
      --name="Pack your repository into an AI-friendly file" \
      --output="$out/share/man/man1/repomix.1" \
      "${lib.getExe pkgs.repomix}"
  '';
in
{
  imports = [ ./auto.nix ];

  environment.systemPackages = [ pkgs.repomix repomixManpage ];

  # Symlink repo config directly so edits apply immediately without rebuilding.
  systemd.user.tmpfiles.rules =
    let dir = "${config.repos.nixos.dir}/modules/ai/repomix"; in [
      "L+ %h/.config/repomix/repomix.config.json - - - - ${dir}/default.json"
      # Overrides .json via higher precedence until repomix enables globalGitignore; delete line to disable.
      "L+ %h/.config/repomix/repomix.config.mjs - - - - ${dir}/global-gitignore.mjs"
    ];
}
