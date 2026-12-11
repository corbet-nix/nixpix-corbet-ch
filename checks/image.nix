# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/image.nix: the keeper's OCI image, opened. No container runtime is needed to read what a pod would start: the archive is a tar of a manifest, a config and layers.
{
  pkgs,
  lib,
  self,
  system,
}:
let
  image = self.packages.${system}.keeperImage;
in
pkgs.runCommand "pix-image"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.gnutar
      pkgs.gzip
      pkgs.gnugrep
    ];
    tag = image.imageTag;
  }
  ''
    set -euo pipefail
    fail() { echo "image check failed: $*" >&2; exit 1; }
    mkdir x
    tar -xzf ${image} -C x
    manifest=x/manifest.json

    # the name and the tag: the tag is the build's own (what a consumer reads with `.imageTag`)
    [ "$(jq -r '.[0].RepoTags[0]' $manifest)" = "corbet/cimx:$tag" ] || fail "the repo tag is not corbet/cimx:$tag"
    [ "''${#tag}" = 32 ] || fail "the tag is not a store hash: $tag"

    # what the container starts: the command line, as nobody, with the public roots
    config=x/$(jq -r '.[0].Config' $manifest)
    [ "$(jq -c '.config.Entrypoint' $config)" = '["/bin/cimx"]' ] || fail "the entrypoint is not /bin/cimx"
    [ "$(jq -r '.config.User' $config)" = "65534:65534" ] || fail "the image does not run as nobody"
    jq -r '.config.Env[]' $config | grep -q '^SSL_CERT_FILE=/nix/store/.*/ca-bundle.crt$' || fail "no SSL_CERT_FILE"
    jq -r '.config.Env[]' $config | grep -qx 'PATH=/bin' || fail "PATH is not /bin"

    # what is in the layers: cimx and the busybox applets the init container uses, and NOT the drive
    : > files.txt
    for layer in $(jq -r '.[0].Layers[]' $manifest); do tar -tf x/$layer 2>/dev/null | sed 's|^\./||' >> files.txt; done
    for want in bin/cimx bin/sh bin/cp bin/cat; do grep -qx "$want" files.txt || fail "$want is not in any layer"; done
    ! grep -q 'bin/immich-mount' files.txt || fail "the drive is in the image"
    # a copy of the binary that still runs: its interpreter and libraries are in the layers
    grep -q '^/\?nix/store/[a-z0-9]*-glibc-[0-9][0-9.-]*/lib/ld-linux' files.txt || fail "the C library is not in the layers"

    echo "image corbet/cimx:$tag holds cimx, the init container's busybox applets and the public roots" > $out
  ''
