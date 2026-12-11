# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/cimx: the pictures driver and its command line, built from the forge source with `rustPlatform.buildRustPackage` over the committed
# Cargo.lock (no hand-kept cargoHash; the lock has no git sources, so no outputHashes either).
#
# ONE BUILD, TWO PROGRAMS:
#   bin/immich-mount   the drive (`immich-mount daemon`): a FUSE mount that shows the library as folders. The cimx crate is linked into it; the
#                      declaration reaches it through the setting `layout.file`.
#   bin/cimx           the command line, and the keeper's helper mode (`cimx keep --serve`).
#
# `src` is a locked, non-flake flake input (flake.nix): the built revision is pinned in flake.lock and moves with `nix flake update cimx-src`.
{
  lib,
  rustPlatform,
  src,
}:
let
  manifest = lib.importTOML "${src}/Cargo.toml";
  # The workspace version is "0.0.0", stamped by upstream CI from commit history and never hand-bumped. A date makes two builds tell apart.
  date = builtins.substring 0 8 (src.lastModifiedDate or "19700101");
in
rustPlatform.buildRustPackage {
  pname = "cimx";
  version = "${manifest.workspace.package.version}-unstable-${date}";
  inherit src;

  cargoLock.lockFile = "${src}/Cargo.lock";

  # Exactly the two programs above. The GNOME, KDE and Apple front ends are workspace members that the default members leave out; a plain
  # `cargo build` would not build them either, but naming the packages makes the set independent of that default.
  cargoBuildFlags = [
    "--package"
    "immich-mount"
    "--package"
    "cimx"
  ];

  # The crate's own CI is the test gate (clippy and cargo test on a Forgejo runner). The tests need FUSE and sockets, and a second compile of
  # every crate in the test profile would only repeat what that gate already proved at the pinned commit. The checks of this repository run
  # the built binaries instead (checks/default.nix).
  doCheck = false;

  meta = {
    description = "Immich tags as a folder tree: the drive (immich-mount with the cimx layout) and the cimx command line";
    homepage = "https://git.corbet.ch/corbet-libre/cimx";
    # Our additions are LGPL-3.0-only with the linking exception; the Immich Mount files they extend keep their MIT licence.
    license = with lib.licenses; [
      lgpl3Only
      mit
    ];
    mainProgram = "cimx";
    platforms = lib.platforms.linux;
  };
}
