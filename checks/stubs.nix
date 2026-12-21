# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/stubs.nix: what the module checks stand on.
#
# `package` is a stand-in for the cimx package: the module checks prove what the MODULES do, and must not wait on a Rust build for it. The
# real package is built and run by checks/cli.nix.
#
# `systemManagerPlane` is a stand-in for system-manager's option surface, the house form (nixvm does the same): only what a system-manager host
# has and this module may use. A module that set an option that exists on NixOS only (`security.wrappers`, `fileSystems`, `systemd.tmpfiles`
# through nixos) would fail to evaluate against it, which is how the checks prove the file is plane-neutral. It does NOT prove that every key
# of a unit exists in system-manager: that is proved where a real system-manager host evaluates the module (infra's systemConfigs).
{ lib, pkgs }:
{
  package = pkgs.runCommand "cimx-stub" { } ''
    mkdir -p $out/bin
    for program in cimx immich-mount; do
      printf '#!/bin/sh\nexit 0\n' > $out/bin/$program
      chmod +x $out/bin/$program
    done
  '';

  # a NixOS system that only has to evaluate
  nixosBoot =
    { ... }:
    {
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "none";
        fsType = "tmpfs";
      };
      documentation.enable = false;
      system.stateVersion = "26.11";
    };

  # a minimal nixnas.optionalServices option, to prove cimxtest registers its units when present
  nixnasOptionalServices =
    { ... }:
    {
      options.nixnas.optionalServices = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
      };
    };

  systemManagerPlane =
    { ... }:
    {
      options = {
        environment.systemPackages = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        environment.etc = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                source = lib.mkOption {
                  type = lib.types.nullOr lib.types.path;
                  default = null;
                };
                text = lib.mkOption {
                  type = lib.types.nullOr lib.types.lines;
                  default = null;
                };
                mode = lib.mkOption {
                  type = lib.types.str;
                  default = "symlink";
                };
              };
            }
          );
          default = { };
        };
        systemd.services = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        systemd.paths = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        systemd.sockets = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        assertions = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
        };
        warnings = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };
    };
}
