# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/cimx: the pictures driver and its command line, the released static binaries of the cimx repository, fetched by version and checksum.
# Nothing is compiled here: the release is built once, when it is shipped (`ccid release` in corbet-libre/cimx), and this file only names it.
#
# ONE RELEASE, TWO PROGRAMS:
#   bin/immich-mount   the drive (`immich-mount daemon`): a FUSE mount that shows the library as folders. The cimx crate is linked into it; the
#                      declaration reaches it through the setting `layout.file`. It needs fusermount3 on PATH (the module provides it).
#   bin/cimx           the command line, and the keeper's helper mode (`cimx keep --serve`).
#
# TO MOVE TO A NEW RELEASE: change `version` and both `hash` values together. A hash is the release's SHA256SUMS line for the asset, as SRI:
# `nix hash convert --hash-algo sha256 --to sri <hex>`. The binaries stay byte-identical to the release (static: nothing to patch).
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
let
  version = "2.69.0";
  asset =
    name: hash:
    fetchurl {
      url = "https://git.corbet.ch/corbet-libre/cimx/releases/download/v${version}/${name}-v${version}-x86_64-unknown-linux-musl";
      inherit hash;
    };
  immich-mount = asset "immich-mount" "sha256-mPfqf//Vre6AbOPtDdS1BRWvQqg6Hy3re37oTI2JIRU=";
  cimx = asset "cimx" "sha256-9lm/mvjgtqh19A2VPi5qhEE7vMfyq9OR9xFtCNsAv/k=";
in
stdenvNoCC.mkDerivation {
  pname = "cimx";
  inherit version;

  dontUnpack = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 ${immich-mount} $out/bin/immich-mount
    install -Dm755 ${cimx} $out/bin/cimx
    runHook postInstall
  '';

  meta = {
    description = "Immich tags as a folder tree: the drive (immich-mount with the cimx layout) and the cimx command line";
    homepage = "https://git.corbet.ch/corbet-libre/cimx";
    # Our additions are LGPL-3.0-only with the linking exception; the Immich Mount files they extend keep their MIT licence.
    license = with lib.licenses; [
      lgpl3Only
      mit
    ];
    mainProgram = "cimx";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
