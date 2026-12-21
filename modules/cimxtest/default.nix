# SPDX-License-Identifier: MIT OR Apache-2.0
# `cimxtest`: a disposable Gallery on srv for the contract tests of cimx (corbet-libre/cimx), so nothing that writes is
# ever tried on the real Gallery first. The shape of the Bitbucket runner (hosts/srv/bitbucket-runner.nix): rootless
# podman under an account of its own, run from system units.
#   * what runs: the Gallery fork's compose content as one podman pod: the server at the version and digest the real
#     Gallery runs (workloads brh-fra-k8s/immich/deployment.yaml), Valkey at the real Gallery's digest, and the fork's
#     Postgres with the vector extensions (its compose file's image and digest). Machine learning off. The server keeps
#     its files on local disk, not S3: the contract is the API.
#   * when: socket activation, never on a timer and never at a switch. A connection to 127.0.0.1:2283 (the contract
#     job's first request) starts `cimxtest.service`, a socket proxy that needs `cimxtestpod.service`; the pod unit starts
#     the containers and is active once the server answers. The proxy exits after 10 idle minutes, and the pod unit,
#     needed by nothing then, stops and removes the pod, its containers and their volumes: nothing of a run is kept but
#     the downloaded images.
#   * who reaches it: 127.0.0.1 only (the socket and the pod's published port), so srv itself and the `linux` runner
#     jobs, which run on srv in its network (hosts/srv/forgejo-runner.nix, host mode); nothing outside.
#   * identity: the account `cimxtest` has no key, no credential, no sudo, no group of note; the test account inside
#     the Gallery is made by the contract job and goes with the run.
#   * images: pulled once by digest into the account's rootless storage under /var/lib/cimxtest/.local/share/containers
#     and reused by every run: about 0.9 GB compressed from ghcr.io (blobs from pkg-containers.githubusercontent.com)
#     and docker.io (registry-1.docker.io, blobs from production.cloudflare.docker.com), a few GB unpacked.
#   * resources: no caps (any limit needs the owner's approval). Expected need, from the real Gallery's measured peaks
#     (server 2.46 GiB with video transcoding; the tests upload small pictures) and the fork's defaults: about 1 to 2
#     GiB of memory while a run lasts, and the images on disk.
{
  lib,
  options,
  pkgs,
  ...
}:
let
  user = "cimxtest";
  home = "/var/lib/cimxtest";
  runtime = "/run/cimxtest";
  port = 2283; # the socket: what the contract job connects to
  backend = 12283; # the pod's published port, behind the socket proxy
  images = {
    server = "ghcr.io/open-noodle/gallery-server:v5.11.1@sha256:55084c1f2206dcc7bd1330e021cbcfe11f6a413919895d24133dac256dd5e589";
    valkey = "docker.io/valkey/valkey:9@sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91";
    database = "ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23";
  };
  podman = "${pkgs.podman}/bin/podman";
  # The database credentials are throwaway ones of a database that lives for one run, reachable only inside the pod.
  start = pkgs.writeShellScript "cimxteststart" ''
    set -eu
    ${podman} pod rm --force --ignore cimxtest
    ${podman} pod create --name cimxtest --publish 127.0.0.1:${toString backend}:2283
    ${podman} run --detach --rm --pod cimxtest --name cimxtestdb --shm-size 128m \
      --env POSTGRES_USER=cimxtest --env POSTGRES_PASSWORD=cimxtest --env POSTGRES_DB=immich --env POSTGRES_INITDB_ARGS=--data-checksums \
      ${images.database}
    ${podman} run --detach --rm --pod cimxtest --name cimxtestqueue ${images.valkey}
    ${podman} run --detach --rm --pod cimxtest --name cimxtestserver --volume /data \
      --env DB_HOSTNAME=127.0.0.1 --env DB_USERNAME=cimxtest --env DB_PASSWORD=cimxtest --env DB_DATABASE_NAME=immich \
      --env REDIS_HOSTNAME=127.0.0.1 --env IMMICH_MACHINE_LEARNING_ENABLED=false --env TZ=Etc/UTC \
      ${images.server}
    # Active once the server answers: the proxy (and with it the job's first request) waits for this, bounded by the
    # unit's start timeout.
    ${pkgs.curl}/bin/curl --silent --show-error --fail --output /dev/null --retry 300 --retry-delay 2 --retry-all-errors \
      --retry-connrefused http://127.0.0.1:${toString backend}/api/server/ping
  '';
  stop = pkgs.writeShellScript "cimxteststop" ''
    ${podman} pod rm --force --time 10 --ignore cimxtest
    ${podman} volume prune --force
  '';
in
{
  config = lib.mkMerge [
    {
      users.groups.${user} = { };
      users.users.${user} = {
        isSystemUser = true;
        group = user;
        inherit home;
        createHome = true;
        shell = "${pkgs.shadow}/bin/nologin";
        subUidRanges = [
          {
            startUid = 800000;
            count = 65536;
          }
        ];
        subGidRanges = [
          {
            startGid = 800000;
            count = 65536;
          }
        ];
      };

      systemd.sockets.cimxtest = {
        description = "The disposable Gallery of the cimx contract tests: a connection starts it";
        wantedBy = [ "sockets.target" ];
        socketConfig.ListenStream = "127.0.0.1:${toString port}";
      };

      systemd.services.cimxtest = {
        description = "Socket proxy to the disposable Gallery of the cimx contract tests; exits after 10 idle minutes";
        requires = [ "cimxtestpod.service" ];
        after = [ "cimxtestpod.service" ];
        serviceConfig = {
          ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=10min 127.0.0.1:${toString backend}";
          User = user;
          Group = user;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };

      systemd.services.cimxtestpod = {
        description = "The disposable Gallery of the cimx contract tests (rootless podman pod; removed with its volumes when stopped)";
        # Needed only by the socket proxy: it stops with it, and a switch never starts or restarts it.
        unitConfig.StopWhenUnneeded = true;
        restartIfChanged = false;
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # /run/wrappers FIRST: newuidmap and newgidmap must be the setuid wrappers (rootless podman run from a system unit).
        path = [
          "/run/wrappers"
          pkgs.podman
          pkgs.crun
          pkgs.conmon
          pkgs.fuse-overlayfs
          pkgs.passt
          pkgs.netavark
          pkgs.aardvark-dns
          pkgs.coreutils
          pkgs.util-linux
        ];
        environment = {
          HOME = home;
          XDG_RUNTIME_DIR = runtime;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = user;
          Group = user;
          RuntimeDirectory = "cimxtest";
          RuntimeDirectoryMode = "0700";
          WorkingDirectory = home;
          ExecStart = start;
          ExecStop = stop;
          # The first start downloads the images (about 0.9 GB).
          TimeoutStartSec = "30min";
          Delegate = true; # the containers' cgroups sit below this unit's
          KillMode = "mixed";
          NoNewPrivileges = false; # newuidmap/newgidmap are setuid wrappers
          ProtectHome = true;
          InaccessiblePaths = [
            "/solid/agents"
            "/var/lib/rancher"
            "/root"
            "/etc/ssh"
            "/run/secrets"
          ];
        };
      };
    }
    # An optional service: a run that fails is the test's, never srv's (no failed switch, no rejected target;
    # hosts/srv/job-templates.nix). The switch only starts the socket; the check counts what the socket may start.
    (lib.optionalAttrs (options ? nixnas.optionalServices) {
      nixnas.optionalServices = [
        "cimxtest.service"
        "cimxtestpod.service"
      ];
    })
  ];
}
