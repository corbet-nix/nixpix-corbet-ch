# SPDX-License-Identifier: MIT OR Apache-2.0
{
  description = "nixpix: the pictures drive. The cimx package (an Immich library shown as a folder tree, and its command line), the drive as a systemd unit for NixOS and for distro hosts managed by system-manager, a status reporter, and the keeper's socket-activated helper as a separate module. Declared once per physical host.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # The cimx repository's tree, for the checks only: the test declaration they run `cimx check` against (checks/default.nix). The package itself is
    # the released binaries (pkgs/cimx), not built from this. Not a flake (the repository has none); its revision is pinned to the release commit
    # and changes together with version and hashes in pkgs/cimx.
    cimx-src = {
      url = "git+https://git.corbet.ch/corbet-libre/cimx.git?rev=684bb1b2594972ba2a4066ec127bd158d89590c8";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      cimx-src,
    }:
    let
      lib = nixpkgs.lib;
      # x86_64-linux only, and narrow on purpose: every host that takes the drive, the command line or the keeper's helper is x86_64, and a
      # declared platform nobody builds on is a platform `nix flake check` would skip while exiting 0.
      systems = [ "x86_64-linux" ];
      forAllSystems = lib.genAttrs systems;
      pkgsFor = system: nixpkgs.legacyPackages.${system};

      # A module of this repository with its package option defaulted to the build of this flake, so a consumer that does not name a package
      # gets exactly the revision locked here. `lib.mkDefault` leaves a consumer free to pass its own.
      withPackage =
        option: module:
        { pkgs, lib, ... }:
        {
          imports = [ module ];
          config = lib.setAttrByPath option (
            lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.cimx
          );
        };
    in
    {
      packages = forAllSystems (system: {
        cimx = (pkgsFor system).callPackage ./pkgs/cimx { };
        default = self.packages.${system}.cimx;
        # the keeper's helper as an OCI image, built with this flake's own nixpkgs (a consumer builds it with its own: `lib.keeperImage`)
        keeperImage = self.lib.keeperImage { pkgs = pkgsFor system; };
      });

      # THE KEEPER'S IMAGE for a Kubernetes node that imports its images from the Nix store (`services.k3s.images`): the same recipe over the consumer's `pkgs`, so the
      # node holds the build of ITS nixpkgs and the tag (`.imageTag`) names it. Nothing runs here; see pkgs/keeper-image.
      lib.keeperImage =
        { pkgs }:
        import ./pkgs/keeper-image {
          inherit pkgs;
          cimx = pkgs.callPackage ./pkgs/cimx { };
        };

      # THE KEEPER'S HELPER AS ONE KUBERNETES APPLICATION: plain objects (Namespace, Deployment, Service, claim, NetworkPolicy, ExternalSecrets, kustomization) from the
      # consumer's facts, written by the consumer as YAML into the repository its cluster reads. Needs `lib` only, never `pkgs`; see lib/keeper-app.
      lib.keeperApp = import ./lib/keeper-app { inherit lib; };

      # THE HOST PLANE. One file serves NixOS and the system-manager hosts (the Arch desktops): nothing in it exists on NixOS only. What it
      # declares: the cimx command line, the declaration, the drive (a FUSE mount of the library as one folder tree), the status reporter.
      # Everything is off until a host sets `pix.enable`; see modules/pix/default.nix for the design.
      nixosModules.pix = withPackage [ "pix" "package" ] ./modules/pix;
      nixosModules.default = self.nixosModules.pix;
      systemManagerModules.pix = withPackage [ "pix" "package" ] ./modules/pix;
      systemManagerModules.default = self.systemManagerModules.pix;

      # THE FRANKFURT SIDE, a module of its own. The keeper's helper: `cimx keep --serve` woken by a socket, ending when idle. Unit text only; no
      # host composes it until the owner enables it. See modules/keeper/default.nix.
      nixosModules.keeper = withPackage [ "pix" "keeper" "package" ] ./modules/keeper;
      systemManagerModules.keeper = withPackage [ "pix" "keeper" "package" ] ./modules/keeper;

      # THE CONTRACT TEST FIXTURE (srv-only): disposable Gallery for the cimx contract tests, socket-activated on 127.0.0.1:2283. See modules/cimxtest/default.nix.
      nixosModules.cimxtest = ./modules/cimxtest;

      checks = forAllSystems (
        system:
        import ./checks {
          pkgs = pkgsFor system;
          inherit
            lib
            system
            self
            nixpkgs
            cimx-src
            ;
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
    };
}
