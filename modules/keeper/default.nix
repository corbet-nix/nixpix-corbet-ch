# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/keeper: the keeper's helper, on the host next to the Gallery (Frankfurt). A module of its own: the drive's host has no use for it, and
# the host that runs it has no use for the drive. `nixosModules.keeper` and `systemManagerModules.keeper` are THIS file.
#
# THE KEEPER keeps the tags right: it tags what the folder tree cannot place yet (by the declaration's rules, the album places, the pictures' own
# data), once per run (`cimx keep`). As a helper it is woken by the Gallery: the Gallery's workflow webhooks (`cimx apply --keeper <url>` creates
# them) post to a socket, systemd starts `cimx keep --serve` on the first request, the helper answers each request at once and runs one pass (more
# passes while requests keep arriving), and it ends after `idle` seconds without a request. It holds no memory while nothing happens, and it
# polls nothing: the event is the request.
#
#   pixkeep.socket    listens on `pix.keeper.listen`; the only thing a switch starts (wanted by sockets.target)
#   pixkeep.service   `cimx keep --serve`, started by the socket, never wanted by a target
#
# UNIT TEXT ONLY. Nothing composes this module yet; enabling it is the owner's step (see the report). It sets no resource limit: the helper
# is bounded by its own idle ending, not by a quota.
#
# THE CREDENTIAL is an Immich API key in a file the node's secrets path delivers (`credentialFile`); systemd's LoadCredential hands it to the
# service as a 0400 file in its credentials directory, which `cimx` accepts (it refuses a key file that others can read). The key never reaches
# the unit text or the environment.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption mkEnableOption types;
  cfg = config.pix.keeper;

  declarationFile = "/etc/pix/keeper/declaration.toml";

  # `exec` keeps the process id systemd gave the socket to: the helper takes the listening socket from LISTEN_FDS only when LISTEN_PID is its own.
  run = pkgs.writeShellScript "pixkeep" ''
    set -euo pipefail
    export CIMX_KEY_FILE="$CREDENTIALS_DIRECTORY/key"
    exec ${cfg.package}/bin/cimx keep --serve --idle ${toString cfg.idle}
  '';
in
{
  options.pix.keeper = {
    enable = mkEnableOption "the keeper's socket-activated helper (`pixkeep.socket`, `pixkeep.service`)";

    package = mkOption {
      type = types.package;
      description = "The cimx package. The flake's output defaults it to its own build.";
    };

    server = mkOption {
      type = types.str;
      example = "http://127.0.0.1:2283";
      description = "The Gallery as this host reaches it (CIMX_SERVER; /api is added by the program).";
    };

    declaration = mkOption {
      type = types.path;
      description = "The declaration the keeper tags by. Installed as ${declarationFile}.";
    };

    listen = mkOption {
      type = types.str;
      example = "10.0.0.1:8091";
      description = "The socket's address (ListenStream): where the Gallery's workflow webhook reaches the helper. No default: it is a fact of the host.";
    };

    idle = mkOption {
      type = types.ints.positive;
      default = 60;
      description = "Seconds without a request after which the helper ends.";
    };

    credentialFile = mkOption {
      type = types.str;
      example = "/run/secrets/pix-keeper-key";
      description = "A file holding an Immich API key (only the key), delivered by the host's secrets path. Read by systemd (LoadCredential), never by the helper's account.";
    };

    user = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The account the helper runs as. null: a dynamic user, which owns nothing and exists only while the helper runs.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."pix/keeper/declaration.toml".source = cfg.declaration;

    systemd.sockets.pixkeep = {
      description = "pix: the keeper's helper, woken by the Gallery's workflow webhook";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = cfg.listen;
      };
    };

    systemd.services.pixkeep = {
      description = "pix: the keeper's helper (one pass per request, ends when idle)";
      environment = {
        CIMX_SERVER = cfg.server;
        CIMX_DECLARATION = declarationFile;
      };
      serviceConfig = {
        Type = "simple";
        ExecStart = "${run}";
        LoadCredential = "key:${cfg.credentialFile}";
        # it ends by itself once idle, which is the intended end and not a failure; the socket starts it again on the next request
        Restart = "no";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        LockPersonality = true;
      }
      // (if cfg.user == null then { DynamicUser = true; } else { User = cfg.user; });
    };
  };
}
