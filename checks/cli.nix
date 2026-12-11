# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/cli.nix: the REAL programs, run in the build sandbox: no mount, no Gallery, no network but loopback.
{
  pkgs,
  lib,
  self,
  system,
  fixtures,
  example,
}:
let
  inherit (fixtures) base nixos;
  cimx = self.packages.${system}.cimx;

  # the reporter's units from a system that carries the real package, with the paths moved into the sandbox. The server is a port nothing
  # listens on: the Gallery is "offline", which is a state the reporter must be able to report.
  real = nixos [
    base
    {
      pix = {
        package = lib.mkForce cimx;
        server = lib.mkForce "http://127.0.0.1:9";
        stateDir = "/tmp/pixstate";
        cacheDir = "/tmp/pixcache";
        status.textfileDir = "/tmp/pixtext";
      };
    }
  ];
  writer = real.config.systemd.services.pixstatus.serviceConfig.ExecStart;
  deliver = real.config.systemd.services.pixmetrics.serviceConfig.ExecStart;
  environment = lib.filterAttrs (
    name: _: name != "PATH"
  ) real.config.systemd.services.pixstatus.environment;
  exports = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") environment
  );
in
pkgs.runCommand "pix-cli"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.curl
      pkgs.systemd
      pkgs.procps
      pkgs.jq
    ];
  }
  ''
    set -euo pipefail
    fail() { echo "cli check failed: $*" >&2; exit 1; }

    # ── the programs are there and are the pinned build ───────────────────────────────────────────────────────────────────────────────
    ${cimx}/bin/cimx --version | grep -q '^cimx ' || fail "cimx --version"
    ${cimx}/bin/immich-mount --version | grep -q '^immich-mount ' || fail "immich-mount --version"

    # ── the declaration is checked by the real command ────────────────────────────────────────────────────────────────────────────────
    ${cimx}/bin/cimx check ${example} > /tmp/skeleton.txt
    grep -q '^screenshots/' /tmp/skeleton.txt || fail "cimx check printed no skeleton for the test declaration"
    printf '[[folders]]\nname = "a/b"\n' > /tmp/bad.toml
    if ${cimx}/bin/cimx check /tmp/bad.toml 2>/dev/null; then fail "cimx check accepted a folder name with a slash"; fi

    # ── the reporter: the real status through the writer, then through the root step ──────────────────────────────────────────────────
    ${exports}
    mkdir -p /tmp/pixtext
    ${writer}
    prom=/tmp/pixstate/metrics/cimx.prom
    for line in 'cimx_drive_mounted 0' 'cimx_drive_online 0' 'cimx_outbox_waiting 0' 'cimx_outbox_failed 0' \
      'cimx_uploads_failed 0' 'cimx_pending_albums 0' 'cimx_describe_units_used 0.0'; do
      grep -qxF "$line" "$prom" || fail "cimx.prom lacks: $line"
    done
    # what the status does not know is no series (a 0 would say "none"): the rename count is known only with the helper's rename folder
    for name in cimx_hunt_findings cimx_describe_units_ceiling cimx_describe_pictures_waiting cimx_renames_in_flight; do
      ! grep -q "$name" "$prom" || fail "an unknown field became a series: $name"
    done
    ${deliver}
    cmp "$prom" /tmp/pixtext/cimx.prom || fail "the root step did not deliver the writer's file"

    # the hunt's counts are one series per fault, and a known ceiling is a series
    printf '%s' '{"schema":2,"mounted":true,"online":true,"outbox_waiting":2,"outbox_failed":0,"uploads_failed":1,"renames_in_flight":3,"pending_albums":0,"hunt":{"untagged":5,"album-unplaced":1},"describe_units_used":12.5,"describe_units_ceiling":2000.0,"describe_pictures_waiting":9}' \
      | jq -r -f ${../modules/pix/prom.jq} > /tmp/full.prom
    for line in 'cimx_drive_mounted 1' 'cimx_drive_online 1' 'cimx_outbox_waiting 2' 'cimx_renames_in_flight 3' 'cimx_hunt_findings{fault="untagged"} 5' \
      'cimx_hunt_findings{fault="album-unplaced"} 1' 'cimx_describe_units_used 12.5' 'cimx_describe_units_ceiling 2000.0' 'cimx_describe_pictures_waiting 9'; do
      grep -qxF "$line" /tmp/full.prom || fail "the mapping lacks: $line"
    done
    grep -v -E '^(# (HELP|TYPE) cimx_[a-z_]+ .*|cimx_[a-z_]+(\{[^}]*\})? [0-9.eE+-]+)$' /tmp/full.prom | grep -q . \
      && fail "the mapping writes a line the root step would refuse"

    # ── the keeper's helper, started by a socket the way systemd starts it ────────────────────────────────────────────────────────────
    export CIMX_SERVER=http://127.0.0.1:9 CIMX_DECLARATION=${example}
    printf 'testkey\n' > /tmp/key; chmod 600 /tmp/key
    export CIMX_KEY_FILE=/tmp/key
    # the activator passes only the variables it is told to (-E), as a unit's Environment= would
    systemd-socket-activate -E CIMX_SERVER -E CIMX_DECLARATION -E CIMX_KEY_FILE -l 127.0.0.1:18091 \
      ${cimx}/bin/cimx keep --serve --idle 2 > /tmp/helper.log 2>&1 &
    activator=$!
    code=$(curl -sS -o /dev/null -w '%{http_code}' --retry 15 --retry-connrefused --retry-delay 1 -X POST --data '{}' http://127.0.0.1:18091/)
    [ "$code" = 202 ] || { cat /tmp/helper.log >&2; fail "the helper answered $code, not 202"; }
    # it holds the socket now, and it ends by itself once idle (the activator may stay, as a socket unit does; it is not the helper)
    pgrep -x cimx > /dev/null || fail "the helper was not running after its answer"
    for _ in $(seq 1 30); do pgrep -x cimx > /dev/null || break; sleep 1; done
    if pgrep -x cimx > /dev/null; then cat /tmp/helper.log >&2; fail "the helper did not end when idle"; fi
    kill "$activator" 2>/dev/null || true

    echo "programs, declaration check, reporter and keeper helper hold" > $out
  ''
