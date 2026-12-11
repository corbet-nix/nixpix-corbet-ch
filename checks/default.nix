# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix: what `nix flake check` proves here. No VM tests (the owner's rule for this family): the modules are EVALUATED on both
# planes, and the scripts they generate and the programs they run are RUN in the build sandbox.
#
#   package        the released cimx binaries, fetched and run
#   eval-tests     pure evaluation, both planes, drive/reporter/keeper, on and off, the refusals (checks/eval-tests.nix)
#   scripts        the generated scripts run: the credential file in the drive's format, the root hand-on step and what it refuses (checks/scripts.nix)
#   keeper-app     the keeper's Kubernetes application (lib/keeper-app), evaluated with invented facts and read as the cluster would (checks/keeper-app.nix)
#   image          the keeper's OCI image, opened: its tag, entrypoint, user, environment and layers (checks/image.nix)
#   cli            the real programs: `cimx check` against the test declaration, `cimx status` through the reporter's mapping to cimx.prom and on
#                  through the root step, and the keeper's helper started by a socket the way systemd starts it (checks/cli.nix)
{
  pkgs,
  lib,
  system,
  self,
  nixpkgs,
  cimx-src,
  ...
}:
let
  stubs = import ./stubs.nix { inherit lib pkgs; };

  # the test declaration of the cimx repository (invented values), the one `cimx check` is run against
  example = "${cimx-src}/crates/cimx/tests/example.toml";

  fixtures = import ./fixtures.nix {
    inherit
      lib
      pkgs
      system
      self
      nixpkgs
      stubs
      example
      ;
  };

  results = import ./eval-tests.nix {
    inherit
      lib
      self
      system
      stubs
      fixtures
      ;
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) results);
in
{
  package = self.packages.${system}.cimx;

  eval-tests =
    if failed == [ ] then
      pkgs.runCommand "pix-eval-tests" { } ''
        echo ${toString (lib.length (lib.attrNames results))} facts hold > $out
      ''
    else
      pkgs.runCommand "pix-eval-tests" { } ''
        echo "pix eval-tests failed:" >&2
        ${lib.concatMapStringsSep "\n" (name: "echo ${lib.escapeShellArg "  - ${name}"} >&2") failed}
        exit 1
      '';

  scripts = import ./scripts.nix { inherit pkgs lib fixtures; };

  keeper-app = import ./keeper-app.nix { inherit lib pkgs self; };

  image = import ./image.nix {
    inherit
      pkgs
      lib
      self
      system
      ;
  };

  cli = import ./cli.nix {
    inherit
      pkgs
      lib
      self
      system
      fixtures
      example
      ;
  };
}
