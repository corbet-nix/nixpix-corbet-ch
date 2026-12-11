# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/keeper-image: the keeper's helper as an OCI image for a Kubernetes node that imports its images from the Nix store (no registry): `cimx keep --serve`.
#
# THE TAG IS THE CONTENT. No tag is given, so dockerTools names the image after its own store hash (`imageTag`): a pod that names `corbet/cimx:<imageTag>` is pinned to
# exactly this build, and the consumer reads the tag from the build (`.imageTag`, evaluation only) instead of keeping it by hand.
#
# WHAT IS IN IT: the `cimx` command line only (not the drive: a container mounts nothing), the public roots in Nix's CA bundle (the hosted describing endpoint is a public
# HTTPS name; `SSL_CERT_FILE` names it), and busybox. Busybox is there for ONE job: an init container of the same image prepares what `cimx` insists on. `cimx` refuses an API
# key file that others can read (mode 0600, owner only), and a Kubernetes Secret volume cannot give a non-root user such a file, so the init container copies the key into a
# private in-memory folder with `umask 077; cp`. It also writes ONE trust file, this bundle followed by the cluster's own CA (`cat`): the Gallery is reached through a
# certificate of the in-cluster service CA, and a directory of certificates would not do (the loader insists on reading every entry of a ConfigMap folder, `..data` links
# included). The main container runs `cimx` directly and needs no shell. The image does not know the cluster.
{ pkgs, cimx }:
let
  # the one binary, copied: the closure of the image is not the whole package (the drive `immich-mount` is not needed here)
  cimxOnly = pkgs.runCommand "cimx-bin-${cimx.version}" { } ''
    mkdir -p $out/bin
    cp ${cimx}/bin/cimx $out/bin/cimx
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = "corbet/cimx";
  contents = [
    cimxOnly
    pkgs.busybox
    pkgs.cacert
  ];
  config = {
    Entrypoint = [ "/bin/cimx" ];
    User = "65534:65534";
    Env = [
      "PATH=/bin"
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
    ];
  };
}
