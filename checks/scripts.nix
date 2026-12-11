# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/scripts.nix: the scripts the module generates, RUN. The units' ExecStart lines are read back from an evaluated system, so what runs here
# is byte for byte what a host would run; only the paths are moved into the sandbox's /tmp (stateDir, cacheDir, textfileDir).
{
  pkgs,
  lib,
  fixtures,
}:
let
  inherit (fixtures) base nixos;

  sandbox = {
    pix = {
      stateDir = "/tmp/pixstate";
      cacheDir = "/tmp/pixcache";
      status.textfileDir = "/tmp/pixtext";
    };
  };

  withCommand = nixos [
    base
    sandbox
  ];

  # a session credential from a file the secrets path delivered
  withFile = nixos [
    base
    sandbox
    {
      pix.drive.credential = {
        kind = "session";
        file = "/tmp/pixsecret";
        command = lib.mkForce null;
      };
    }
  ];

  # a command that prints nothing
  withEmpty = nixos [
    base
    sandbox
    { pix.drive.credential.command = lib.mkForce "true"; }
  ];

  # `ExecStartPre=+dirs` is root's, the second is the drive's user's
  prepareOf =
    evaluated: builtins.elemAt evaluated.config.systemd.services.pix.serviceConfig.ExecStartPre 1;
  deliver = withCommand.config.systemd.services.pixmetrics.serviceConfig.ExecStart;
  # the drive's stop: `-<script> <fusermount3> <mount point>`; the script is the one a host would run, the fusermount3 argument is replaced by a recorder
  stopScript =
    let
      stop = withCommand.config.systemd.services.pix.serviceConfig.ExecStopPost;
    in
    lib.removePrefix "-" (builtins.head (lib.splitString " " stop));
in
pkgs.runCommand "pix-scripts"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
  }
  ''
    set -euo pipefail
    fail() { echo "scripts check failed: $*" >&2; exit 1; }

    # ── the credential and the configuration, as the drive's user would get them ──────────────────────────────────────────────────────
    export XDG_CONFIG_HOME=/tmp/cfg1 RUNTIME_DIRECTORY=/tmp/run1
    mkdir -p "$RUNTIME_DIRECTORY"; chmod 700 "$RUNTIME_DIRECTORY"
    ${prepareOf withCommand}
    [ "$(cat "$RUNTIME_DIRECTORY/credential")" = "$(printf 'api-key\nsecret')" ] || fail "the API key is not in the drive's format"
    [ "$(stat -c %a "$RUNTIME_DIRECTORY/credential")" = 600 ] || fail "the credential file is not 0600"
    [ ! -e "$RUNTIME_DIRECTORY/credential.tmp" ] || fail "a temporary credential file was left"
    config="$XDG_CONFIG_HOME/immich-mount/config.toml"
    [ "$(stat -c %a "$config")" = 600 ] || fail "the configuration is not 0600"
    for line in 'path = "/home/alice/images"' 'at_login = false' 'limit = "20GB"' 'file = "/run/pix/credential"' \
      'file = "/etc/pix/declaration.toml"' 'url = "https://photos.example.org"' 'check = false' 'enabled = true'; do
      grep -qxF "$line" "$config" || fail "config.toml lacks: $line"
    done
    # the secret is in the credential file and nowhere else
    ! grep -rq secret "$XDG_CONFIG_HOME" || fail "the secret reached the configuration"

    export XDG_CONFIG_HOME=/tmp/cfg2 RUNTIME_DIRECTORY=/tmp/run2
    mkdir -p "$RUNTIME_DIRECTORY"; chmod 700 "$RUNTIME_DIRECTORY"
    printf 'tokenvalue\n' > /tmp/pixsecret
    ${prepareOf withFile}
    [ "$(cat "$RUNTIME_DIRECTORY/credential")" = "$(printf 'session\ntokenvalue')" ] || fail "a session credential is not in the drive's format"

    export XDG_CONFIG_HOME=/tmp/cfg3 RUNTIME_DIRECTORY=/tmp/run3
    mkdir -p "$RUNTIME_DIRECTORY"; chmod 700 "$RUNTIME_DIRECTORY"
    if ${prepareOf withEmpty}; then fail "an empty credential was accepted"; fi
    [ ! -e "$RUNTIME_DIRECTORY/credential" ] || fail "an empty credential left a file"

    # ── the root hand-on step ─────────────────────────────────────────────────────────────────────────────────────────────────────────
    mkdir -p /tmp/pixstate/metrics /tmp/pixtext
    cat > /tmp/pixstate/metrics/cimx.prom <<'EOF'
    # HELP cimx_outbox_waiting Saves waiting in the outbox for the Gallery.
    # TYPE cimx_outbox_waiting gauge
    cimx_outbox_waiting 3
    # HELP cimx_hunt_findings Pictures and albums whose tags keep them out of the tree, by fault.
    # TYPE cimx_hunt_findings gauge
    cimx_hunt_findings{fault="album-unplaced"} 29
    EOF
    ${deliver}
    cmp /tmp/pixstate/metrics/cimx.prom /tmp/pixtext/cimx.prom || fail "the file was not delivered as it was"
    [ "$(stat -c %a /tmp/pixtext/cimx.prom)" = 644 ] || fail "the delivered file is not 0644"
    [ "$(ls /tmp/pixtext)" = cimx.prom ] || fail "a temporary file was left in the textfile directory"

    cp /tmp/pixtext/cimx.prom /tmp/delivered.before
    printf 'node_load1 1\n' >> /tmp/pixstate/metrics/cimx.prom
    if ${deliver}; then fail "a series that is not cimx_ was delivered"; fi
    cmp /tmp/delivered.before /tmp/pixtext/cimx.prom || fail "a refused delivery changed the delivered file"
    [ "$(ls /tmp/pixtext)" = cimx.prom ] || fail "a refused delivery left a temporary file"

    # ── the stop: detach only a mount point the mount table lists, also one that cannot be stat'ed ──────────────────────────────────────
    printf '#!/bin/sh\necho "$@" >> /tmp/fusermount.log\n' > /tmp/fake-fusermount3; chmod +x /tmp/fake-fusermount3
    printf '%s\n' '25 1 0:23 / /home rw,relatime shared:1 - ext4 /dev/sda1 rw' > /tmp/mountinfo.clean
    printf '%s\n' '25 1 0:23 / /home rw - ext4 /dev/sda1 rw' '36 25 0:30 / /home/alice/images/sub rw - fuse.immich immich rw' > /tmp/mountinfo.sub
    printf '%s\n' '25 1 0:23 / /home rw - ext4 /dev/sda1 rw' '36 25 0:30 / /home/alice/images rw,nosuid shared:5 - fuse.immich immich rw' > /tmp/mountinfo.listed
    printf '%s\n' '36 25 0:30 / /home/alice/my\040images rw - fuse.immich immich rw' > /tmp/mountinfo.space
    PIX_MOUNTINFO=/tmp/mountinfo.clean ${stopScript} /tmp/fake-fusermount3 /home/alice/images
    [ ! -e /tmp/fusermount.log ] || fail "a clean stop ran fusermount3"
    PIX_MOUNTINFO=/tmp/mountinfo.sub ${stopScript} /tmp/fake-fusermount3 /home/alice/images
    [ ! -e /tmp/fusermount.log ] || fail "a mount below the mount point made the stop detach it"
    PIX_MOUNTINFO=/tmp/mountinfo.listed ${stopScript} /tmp/fake-fusermount3 /home/alice/images
    [ "$(cat /tmp/fusermount.log)" = "-uz /home/alice/images" ] || fail "a listed mount point was not detached as fusermount3 -uz"
    rm /tmp/fusermount.log
    PIX_MOUNTINFO=/tmp/mountinfo.space ${stopScript} /tmp/fake-fusermount3 '/home/alice/my images'
    [ "$(cat /tmp/fusermount.log)" = "-uz /home/alice/my images" ] || fail "a mount point with a space was not found in the mount table's escaped form"
    # a dead FUSE mount answers a stat with an error but the mount table still lists it: the stop must not depend on a stat
    PIX_MOUNTINFO=/nonexistent ${stopScript} /tmp/fake-fusermount3 /home/alice/images 2>/dev/null || fail "an unreadable mount table made the stop fail (its failure is ignored by the unit, but it must end quietly)"

    echo "credential, configuration, stop and hand-on step hold" > $out
  ''
