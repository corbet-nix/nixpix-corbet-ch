# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/fixtures.nix: the systems the checks evaluate.
{
  lib,
  pkgs,
  system,
  self,
  nixpkgs,
  stubs,
  example,
}:
let
  # the modules as files, with the package option left to the fixture (the flake's own outputs add the default package on top)
  pixFile = ../modules/pix;
  keeperFile = ../modules/keeper;
in
rec {
  inherit pixFile keeperFile;

  # a host that takes the whole thing: command line, drive, reporter
  base = {
    pix = {
      enable = true;
      package = stubs.package;
      server = "https://photos.example.org";
      declaration = example;
      cacheLimit = "20GB";
      drive = {
        enable = true;
        user = "alice";
        group = "alice";
        mountPoint = "/home/alice/images";
        credential.command = "echo secret";
      };
      status.enable = true;
    };
  };

  # the keeper's host
  keeperBase = {
    pix.keeper = {
      enable = true;
      package = stubs.package;
      server = "http://127.0.0.1:2283";
      declaration = example;
      listen = "127.0.0.1:8091";
      credentialFile = "/run/secrets/pix-keeper-key";
    };
  };

  # NixOS: the real module system and the real systemd unit options
  nixos =
    modules:
    nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        stubs.nixosBoot
        pixFile
        keeperFile
      ]
      ++ modules;
    };

  # NixOS without these modules at all: what "the module adds nothing when off" is compared with
  nixosWithout =
    modules:
    nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [ stubs.nixosBoot ] ++ modules;
    };

  # NixOS through the flake's own module, which defaults the package to the flake's build
  nixosFlake =
    modules:
    nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        stubs.nixosBoot
        self.nixosModules.pix
        self.nixosModules.keeper
      ]
      ++ modules;
    };

  # a system-manager host, as its option surface is stubbed
  arch =
    modules:
    lib.evalModules {
      modules = [
        stubs.systemManagerPlane
        pixFile
        keeperFile
      ]
      ++ modules;
      specialArgs = { inherit pkgs; };
    };

  # the assertions that fail, by message
  failing = evaluated: map (a: a.message) (lib.filter (a: !a.assertion) evaluated.config.assertions);

  # whether an evaluation fails at all
  fails = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
}
