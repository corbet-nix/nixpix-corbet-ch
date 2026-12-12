# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/pix: the pictures drive on one physical host, declared. `nixosModules.pix` and `systemManagerModules.pix` are THIS file: what it sets is on both
# planes (a plain `systemd.services` entry, `environment.etc`, `environment.systemPackages`, `assertions`), so a NixOS host and an Arch desktop managed by
# system-manager read the same options and get the same units. The one exception is declared by the option's existence: the setuid `fusermount3` wrapper
# (`security.wrappers`, NixOS only) when the drive uses the NixOS wrapper path.
#
# EVERYTHING IS OFF until a host sets `pix.enable`. With it off the module declares options and nothing else: no unit, no file, no package.
#
# What a host gets, by switch:
#   pix.enable        the `cimx` command line on the PATH, and the declaration at /etc/pix/declaration.toml
#   pix.drive.enable  the drive: `pix.service` (the FUSE mount of the library as one folder tree) and, when `startWhen` is set, `pix.path`
#   pix.status.enable the reporter: `pixstatus.service` + `pixstatus.path` (write cimx.prom on a change of state), `pixmetrics.path` +
#                     `pixmetrics.service` (the root step that hands the file on to the node_exporter textfile directory)
#
# ONE DRIVE PER PHYSICAL HOST. The VM seats and the containers of a host get the folder from that host's drive; the laptop, which is
# a physical host, runs its own. So `pix.drive` is one object, not a set.
#
# THE DRIVE IS A SYSTEM UNIT RUNNING AS A USER, WITH NO SANDBOX. The FUSE mount is made by fusermount3 in the unit's mount namespace. Any option
# that gives the unit a namespace of its own (PrivateTmp, ProtectSystem, ProtectHome, PrivateDevices, BindPaths, ...) would keep the mount
# inside it, invisible to the host; NoNewPrivileges would make the setuid fusermount3 fail. The module sets none of them and asserts that nobody
# else does. The drive mounts WITHOUT `allow_other` (upstream, not configurable): only processes running as the drive's user uid enter the mount,
# root included among the others.
#
# HOW THE MOUNT REACHES THE OTHER SYSTEMS OF ONE HOST (the design; nothing here builds a host-specific piece for it):
#   The mount is made once, in the host's initial mount namespace, at `pix.drive.mountPoint`. The kernel propagates a mount made on a member of a
#   shared peer group to every peer and to every slave of the group. The consumers get the home's categories as slaves of the host's mounts: a
#   container through its category entry (`rbind`, with the container's mount tree a slave of the host's), a VM seat through the view of the
#   host's home (an `rbind` made `rslave`: a virtiofs share and a per-VM rootless smbd both serve that view). So the mount point must lie inside
#   such a category (or be one), and the consumer must run as the same uid as the drive's user. The uid is the same in a container without an
#   id mapping, in a rootless virtiofsd and in a rootless smbd of that user. What the kernel does not promise is a mount that appears AFTER a virtiofsd started: it may
#   need that virtiofsd's VM restarted once. A host that exports the category over NFS cannot export the mount (knfsd needs allow_other), which
#   is why the laptop runs a drive of its own.
#
# THE STATE DIRECTORY IS DECLARED, AND IS NOT A HOME. `pix.stateDir` (default /var/lib/pix) holds everything the drive keeps that must outlive
# the cache: its configuration, the outbox of saves that wait for the Gallery (the only copy of a save until the Gallery has it), the albums made
# here that wait for their first picture, the tag ids learned, the describing ledger, and the files the Gallery refused. The unit's HOME and XDG
# directories all point below it, so nothing lands in a real home. `pix.cacheDir` holds what can be fetched again: blocks of originals (at most
# `pix.cacheLimit`), the metadata store and the upload staging.
#
# THE CREDENTIAL. The drive reads one file in the drive's own format: the first line the kind (`api-key` or `session`), the second the secret.
# The module never holds the secret: `credential.file` names a file delivered by the host's secrets path (holding only the secret), or
# `credential.command` prints it (a sops extraction, a vault read). Either way it runs as the drive's user in ExecStartPre and the result goes to
# /run/pix/credential (tmpfs, directory 0700, file 0600, removed when the unit stops). The secret never reaches the store, an argument list, the
# environment or the journal. `cimx` itself (the command line, the keeper) takes an API key in a plain 0600 file instead.
#
# THE DECLARATION is installed as /etc/pix/declaration.toml and the drive's `layout.file` names that path, so a change of the declaration changes
# no unit text. The drive reads it once, at its start; a new value in it shows at the next start. `restartOnDeclaration` makes a switch restart
# the drive for it (the unit text then changes with the file, and the mount is down for the seconds a restart takes).
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption mkEnableOption types;
  cfg = config.pix;
  d = cfg.drive;
  toml = pkgs.formats.toml { };

  etcName = "pix/declaration.toml";
  declarationFile = "/etc/${etcName}";

  # the options that give a unit a mount namespace of its own, or forbid setuid: each of them hides or breaks the mount
  namespaceOptions = [
    "PrivateTmp"
    "PrivateDevices"
    "PrivateMounts"
    "PrivateUsers"
    "ProtectSystem"
    "ProtectHome"
    "ProtectKernelTunables"
    "ProtectKernelModules"
    "ProtectControlGroups"
    "ProtectProc"
    "ProcSubset"
    "ReadWritePaths"
    "ReadOnlyPaths"
    "InaccessiblePaths"
    "TemporaryFileSystem"
    "BindPaths"
    "BindReadOnlyPaths"
    "RootDirectory"
    "RootImage"
    "MountAPIVFS"
    "NoNewPrivileges"
  ];

  # The drive's account folder, as the drive and `cimx status` name it: `<host>-<port>` of the server, any character but a letter, a digit,
  # a dot or a hyphen turned into an underscore (crates/cimx/src/status.rs `account_name`).
  accountName =
    let
      parts = builtins.match "https?://([^/:]+)(:([0-9]+))?(/.*)?" cfg.server;
      host = if parts == null then "server" else builtins.elemAt parts 0;
      port =
        if parts == null then
          null
        else if builtins.elemAt parts 2 != null then
          builtins.elemAt parts 2
        else if lib.hasPrefix "https" cfg.server then
          "443"
        else
          "80";
      raw = if port == null then host else "${host}-${port}";
    in
    lib.stringAsChars (c: if builtins.match "[A-Za-z0-9.-]" c != null then c else "_") raw;

  dataHome = "${cfg.stateDir}/data";
  stateFolder = "${dataHome}/immich-mount/cimx/${accountName}";
  metricsFile = "${cfg.stateDir}/metrics/cimx.prom";

  driveEnvironment = {
    HOME = "${cfg.stateDir}/home";
    XDG_CONFIG_HOME = "${cfg.stateDir}/config";
    XDG_DATA_HOME = dataHome;
    XDG_STATE_HOME = "${cfg.stateDir}/state";
    XDG_CACHE_HOME = cfg.cacheDir;
  };

  configFile = toml.generate "pix-immich-mount-config.toml" (
    lib.recursiveUpdate {
      version = 1;
      server.url = cfg.server;
      # at_login steers the daemon's own user service, which a system unit does not use
      mount = {
        path = d.mountPoint;
        at_login = false;
      };
      cache.limit = cfg.cacheLimit;
      uploads = {
        enabled = d.uploads.enable;
        inherit (d.uploads) folders;
      };
      credential.file = "/run/pix/credential";
      layout.file = declarationFile;
      # a headless drive: no Crosslink participants, no release check (on by default upstream), no 1024 px thumbnails seeded from previews
      crosslink.enabled = false;
      updates.check = false;
      thumbnails.sharp = false;
    } d.settings
  );

  secretCommand =
    if d.credential.file != null then
      "cat ${lib.escapeShellArg d.credential.file}"
    else
      d.credential.command;

  # root: the folders of the declared state, the cache and the mount point, made once and owned by the drive's user
  directories = pkgs.writeShellScript "pix-directories" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    install -d -o ${d.user} -g ${d.group} -m 0700 \
      ${lib.escapeShellArg cfg.stateDir} \
      ${lib.escapeShellArg driveEnvironment.HOME} ${lib.escapeShellArg driveEnvironment.XDG_CONFIG_HOME} \
      ${lib.escapeShellArg driveEnvironment.XDG_DATA_HOME} ${lib.escapeShellArg driveEnvironment.XDG_STATE_HOME} \
      ${lib.escapeShellArg cfg.cacheDir}
    [ -d ${lib.escapeShellArg d.mountPoint} ] || install -d -o ${d.user} -g ${d.group} -m 0755 ${lib.escapeShellArg d.mountPoint}
  '';

  # the drive's stop (a leading `-` in the unit: its failure is ignored): detach the mount point only while the MOUNT TABLE still lists it. A clean stop has unmounted it already, and a
  # second `fusermount3 -u` would log "entry ... not found in /etc/mtab". The test reads /proc/self/mountinfo and not `mountpoint -q`: that stats the folder, and a dead FUSE mount (what
  # a crash leaves, and what this step exists for) answers a stat with an error, so it would be skipped. The table writes space, tab, newline and backslash as octal escapes.
  # $1 fusermount3, $2 the mount point; PIX_MOUNTINFO is for the tests only.
  detach = pkgs.writeShellScript "pix-detach" ''
    set -u
    point=$2
    point=''${point//\\/\\134}
    point=''${point// /\\040}
    point=''${point//$'\t'/\\011}
    point=''${point//$'\n'/\\012}
    while read -r _ _ _ _ listed _; do
      [ "$listed" = "$point" ] && exec "$1" -uz "$2"
    done < "''${PIX_MOUNTINFO:-/proc/self/mountinfo}"
    exit 0
  '';

  # the drive's user: the configuration as declared at every start, and the credential in the drive's own format
  prepare = pkgs.writeShellScript "pix-prepare" ''
    set -euo pipefail
    umask 077
    export PATH=${lib.makeBinPath ([ pkgs.coreutils ] ++ d.credential.path)}:$PATH
    install -d -m 0700 "$XDG_CONFIG_HOME/immich-mount"
    install -m 0600 ${configFile} "$XDG_CONFIG_HOME/immich-mount/config.toml"
    # the secret goes from the command's stdout into the file through bash's printf builtin: never in argv, never in the environment
    secret=$( ${secretCommand} )
    [ -n "$secret" ] || { echo "pix: the credential command printed nothing" >&2; exit 1; }
    printf '%s\n%s\n' ${lib.escapeShellArg d.credential.kind} "$secret" > "$RUNTIME_DIRECTORY/credential.tmp"
    unset secret
    mv -f "$RUNTIME_DIRECTORY/credential.tmp" "$RUNTIME_DIRECTORY/credential"
  '';

  # the drive's user: `cimx status` as Prometheus text, written through a temporary name
  writeStatus = pkgs.writeShellScript "pixstatus" ''
    set -euo pipefail
    umask 022
    export PATH=${
      lib.makeBinPath [
        cfg.package
        pkgs.jq
        pkgs.coreutils
      ]
    }
    install -d -m 0755 "$(dirname ${lib.escapeShellArg metricsFile})"
    tmp=$(mktemp ${lib.escapeShellArg metricsFile}.XXXXXX)
    trap 'rm -f -- "$tmp"' EXIT
    cimx status --server ${lib.escapeShellArg cfg.server} --mount ${lib.escapeShellArg d.mountPoint} | jq -r -f ${./prom.jq} > "$tmp"
    mv -f -- "$tmp" ${lib.escapeShellArg metricsFile}
    trap - EXIT
  '';

  # root: the file into the textfile directory under the same rename rule, refusing anything but this module's own series
  deliverStatus = pkgs.writeShellScript "pixmetrics" ''
    set -euo pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnugrep
      ]
    }
    dst=${lib.escapeShellArg "${cfg.status.textfileDir}/cimx.prom"}
    tmp=$(mktemp "$dst.XXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    # copy first, check the copy: what is checked is what is delivered
    cat ${lib.escapeShellArg metricsFile} > "$tmp"
    if grep -v -E '^(# (HELP|TYPE) cimx_[a-z_]+ .*|cimx_[a-z_]+(\{[^}]*\})? [0-9.eE+-]+)$' "$tmp" | grep -q .; then
      echo "pixmetrics: ${metricsFile} holds a line that is not one of the cimx_ series; nothing delivered" >&2
      exit 1
    fi
    chmod 0644 "$tmp"
    mv -f -- "$tmp" "$dst"
    trap - EXIT
  '';

  # EXTRA DRIVES (`pix.drives.<name>`): one more FUSE mount of the same Gallery with a declaration of its own (the videos tree: a declaration shows one media), as the unit
  # `pix<name>.service`. Each has its own state folder (`stateDir/<name>`), cache folder (`cacheDir/<name>`: inside the cache dataset, so the one mount-point condition covers
  # it), configuration, runtime folder and mount point; the user, the credential, the server and the fusermount3 are the main drive's. The main drive's units, scripts and
  # files are not touched by it: a host that declares no extra drive gets the same text as before.
  extraDrives = lib.mapAttrs (
    name: e:
    let
      stateDir = "${cfg.stateDir}/${name}";
      cacheDir = "${cfg.cacheDir}/${name}";
      env = {
        HOME = "${stateDir}/home";
        XDG_CONFIG_HOME = "${stateDir}/config";
        XDG_DATA_HOME = "${stateDir}/data";
        XDG_STATE_HOME = "${stateDir}/state";
        XDG_CACHE_HOME = cacheDir;
      };
      declarationName = "/etc/pix/${name}.toml";
      config = toml.generate "pix-${name}-immich-mount-config.toml" (
        lib.recursiveUpdate {
          version = 1;
          server.url = cfg.server;
          mount = {
            path = e.mountPoint;
            at_login = false;
          };
          cache.limit = e.cacheLimit;
          uploads = {
            enabled = e.uploads;
            inherit (d.uploads) folders;
          };
          credential.file = "/run/pix${name}/credential";
          layout.file = declarationName;
          crosslink.enabled = false;
          updates.check = false;
          thumbnails.sharp = false;
        } d.settings
      );
      directoriesOf = pkgs.writeShellScript "pix${name}-directories" ''
        set -euo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
        install -d -o ${d.user} -g ${d.group} -m 0700 \
          ${lib.escapeShellArg stateDir} \
          ${lib.escapeShellArg env.HOME} ${lib.escapeShellArg env.XDG_CONFIG_HOME} \
          ${lib.escapeShellArg env.XDG_DATA_HOME} ${lib.escapeShellArg env.XDG_STATE_HOME} \
          ${lib.escapeShellArg cacheDir}
        [ -d ${lib.escapeShellArg e.mountPoint} ] || install -d -o ${d.user} -g ${d.group} -m 0755 ${lib.escapeShellArg e.mountPoint}
      '';
      prepareOf = pkgs.writeShellScript "pix${name}-prepare" ''
        set -euo pipefail
        umask 077
        export PATH=${lib.makeBinPath ([ pkgs.coreutils ] ++ d.credential.path)}:$PATH
        install -d -m 0700 "$XDG_CONFIG_HOME/immich-mount"
        install -m 0600 ${config} "$XDG_CONFIG_HOME/immich-mount/config.toml"
        secret=$( ${secretCommand} )
        [ -n "$secret" ] || { echo "pix: the credential command printed nothing" >&2; exit 1; }
        printf '%s\n%s\n' ${lib.escapeShellArg d.credential.kind} "$secret" > "$RUNTIME_DIRECTORY/credential.tmp"
        unset secret
        mv -f "$RUNTIME_DIRECTORY/credential.tmp" "$RUNTIME_DIRECTORY/credential"
      '';
    in
    {
      inherit
        stateDir
        cacheDir
        env
        declarationName
        config
        ;
      unit = {
        description = "pix: the ${name} drive, ${cfg.server} at ${e.mountPoint}";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = lib.optional (d.startWhen == null) "multi-user.target";
        unitConfig = {
          RequiresMountsFor = [
            e.mountPoint
            stateDir
            cacheDir
          ]
          ++ d.requiresMountsFor;
          StartLimitIntervalSec = 600;
          StartLimitBurst = 5;
        }
        // lib.optionalAttrs d.requireCacheMountPoint { ConditionPathIsMountPoint = cfg.cacheDir; };
        environment = env // {
          IMMICH_MOUNT_LOG = d.logLevel;
        } // d.credential.environment;
        path = [
          (dirOf (dirOf d.fusermount3))
          pkgs.coreutils
          pkgs.util-linux
        ];
        restartTriggers = lib.optional d.restartOnDeclaration e.declaration;
        serviceConfig = {
          Type = "simple";
          User = d.user;
          Group = d.group;
          RuntimeDirectory = "pix${name}";
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          ExecStartPre = [
            "+${directoriesOf}"
            "${prepareOf}"
          ];
          ExecStart = "${cfg.package}/bin/immich-mount daemon";
          ExecStopPost = "-${detach} ${lib.escapeShellArg d.fusermount3} ${lib.escapeShellArg e.mountPoint}";
          Restart = "on-failure";
          RestartSec = 10;
          SuccessExitStatus = 75;
          RestartForceExitStatus = 75;
          TimeoutStopSec = 30;
        };
      };
    }
  ) cfg.drives;

in
{
  options.pix = {
    enable = mkEnableOption "the pictures system on this host: the cimx command line and the declaration (the drive and the reporter have switches of their own)";

    package = mkOption {
      type = types.package;
      description = "The cimx package (the drive `immich-mount` and the command line `cimx`). The flake's output defaults it to its own build.";
    };

    server = mkOption {
      type = types.str;
      example = "https://photos.example.org";
      description = "The Immich server (`server.url`; /api is added by the program).";
    };

    declaration = mkOption {
      type = types.path;
      description = "The declaration: the one data file that says which folders the tree has, in which order, and which levels each has. Installed as ${declarationFile}.";
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/pix";
      description = "The declared state: configuration, the outbox of saves, albums waiting for a picture, tag ids, the describing ledger, refused uploads, and the freedesktop thumbnails the drive seeds. Not a home.";
    };

    cacheDir = mkOption {
      type = types.str;
      default = "/var/cache/pix";
      description = "What can be fetched again: the content cache (blocks of originals), the metadata store and the upload staging. A host may point it at a dataset of its own.";
    };

    cacheLimit = mkOption {
      type = types.str;
      example = "20GB";
      description = "`cache.limit`: the content cache's size (SI or binary units). No default: the host decides from its need.";
    };

    drive = {
      enable = mkEnableOption "the drive on this host: the FUSE mount of the library, `pix.service`";

      user = mkOption {
        type = types.str;
        description = "The account the drive runs as; only its uid can enter the mount (no allow_other).";
      };

      group = mkOption {
        type = types.str;
        description = "The account's group.";
      };

      mountPoint = mkOption {
        type = types.str;
        example = "/home/alice/images";
        description = "Where the drive is mounted (`mount.path`). An EMPTY folder: the daemon refuses to hide files. To reach a container or a VM seat of the same host it must lie inside a category of the host's home (see the header).";
      };

      uploads = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "`uploads.enabled`: the mount is writable and what is saved into a folder is uploaded. Off, the whole mount is read-only.";
        };
        folders = mkOption {
          type = types.enum [
            "ask"
            "timeline"
            "albums"
          ];
          default = "timeline";
          description = "`uploads.folders`. `ask` needs a desktop to answer a notification; a headless drive takes `timeline` or `albums`.";
        };
      };

      credential = {
        kind = mkOption {
          type = types.enum [
            "api-key"
            "session"
          ];
          default = "api-key";
          description = "The first line of the credential file. An API key cannot read the change stream, so tag changes made elsewhere show within the freshness window instead of at once; a session gets the stream.";
        };
        file = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "A file that holds only the secret, delivered by the host's secrets path. Exactly one of `file` and `command` is set.";
        };
        command = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "A shell command that prints the secret on stdout. Runs as `user` in ExecStartPre.";
        };
        path = mkOption {
          type = types.listOf types.package;
          default = [ ];
          description = "Packages on the command's PATH.";
        };
        environment = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Environment of the whole unit for the command (for example SOPS_AGE_KEY_FILE).";
        };
      };

      startWhen = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "A path whose existence starts the drive (a path unit, PathExists=): the credential's source, so the drive starts as soon as the secret is there. null: wanted by multi-user.target.";
      };

      requiresMountsFor = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Further paths the unit needs mounted (the credential's source, for one); the mount point, the state and the cache are always added.";
      };

      requireCacheMountPoint = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Do not start while `cacheDir` is not a mount point of its own: a cache dataset that is not mounted would fill the root filesystem.
          The start is SKIPPED, never failed: a `ConditionPathIsMountPoint` on the drive and on its path unit. An `Assert` would fail the start, and a path
          unit retriggers a service that was skipped or refused for as long as its path holds, so the trigger limit then fails the path unit: the path unit
          carries the condition itself. It is then simply not started; the next boot or switch starts it, or `systemctl start pix.path` once the dataset is mounted.
        '';
      };

      fusermount3 = mkOption {
        type = types.str;
        default = "/run/wrappers/bin/fusermount3";
        description = "The setuid fusermount3 (NixOS: the security.wrappers one; a distro host: /usr/bin/fusermount3). Its directory goes on the unit's PATH, where the daemon looks for it.";
      };

      restartOnDeclaration = mkOption {
        type = types.bool;
        default = false;
        description = "Restart the drive when the declaration changes (restartTriggers). Off: a change shows at the next start, and no unit text changes with it.";
      };

      settings = mkOption {
        type = toml.type;
        default = { };
        description = "Further config.toml keys (Immich Mount's SPEC.md, Configuration), merged over the module's.";
      };

      configFile = mkOption {
        type = types.path;
        internal = true;
        readOnly = true;
        description = "The generated config.toml the unit installs at every start (read by the checks).";
      };

      logLevel = mkOption {
        type = types.enum [
          "error"
          "warn"
          "info"
          "debug"
          "trace"
        ];
        default = "info";
        description = "IMMICH_MOUNT_LOG.";
      };
    };

    drives = mkOption {
      default = { };
      description = ''
        Further drives of the same Gallery on this host, by name (`videos`): each a FUSE mount with a declaration of its own, as `pix<name>.service`, started with the main
        drive's user, credential, server and fusermount3 (so only on a host whose main drive is enabled). A declaration shows one media, so the videos tree is a second drive,
        not a second root of the first. The state lives in `stateDir/<name>` and the cache in `cacheDir/<name>`.
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            declaration = mkOption {
              type = types.path;
              description = "This drive's declaration (`media = \"video\"` for a tree of videos). Installed as /etc/pix/<name>.toml.";
            };
            mountPoint = mkOption {
              type = types.str;
              example = "/home/alice/videos/tree";
              description = "Where this drive is mounted: an EMPTY folder (see `drive.mountPoint`).";
            };
            cacheLimit = mkOption {
              type = types.str;
              example = "10GB";
              description = "`cache.limit` of this drive's content cache.";
            };
            uploads = mkOption {
              type = types.bool;
              default = true;
              description = "`uploads.enabled` of this drive: off, the whole mount is read-only.";
            };
          };
        }
      );
    };

    driveConfigFiles = mkOption {
      type = types.attrsOf types.path;
      internal = true;
      readOnly = true;
      description = "The generated config.toml of each extra drive, by name (read by the checks). Kept apart from `drives` so that its names come from the host's own definitions only.";
    };

    status = {
      enable = mkEnableOption "the status reporter: `cimx status` as cimx.prom for the node_exporter textfile collector, written on a change of the drive's state (no timer)";

      textfileDir = mkOption {
        type = types.str;
        default = "/var/lib/node-exporter-textfile";
        description = "The node_exporter textfile directory the root step delivers cimx.prom into.";
      };
    };
  };

  config = lib.mkMerge [
    # THE HOST TAKES PART: the command line and the declaration
    (lib.mkIf cfg.enable {
      environment.systemPackages = [ cfg.package ];
      environment.etc.${etcName}.source = cfg.declaration;
      assertions = [
        {
          assertion = builtins.pathExists cfg.declaration;
          message = "pix.declaration: ${toString cfg.declaration} does not exist; the declaration is written first";
        }
      ];
    })

    # THE SETUID fusermount3 where the host is NixOS and the drive uses the NixOS wrapper path (the option's default): the FUSE mount is made by it. The option `security.wrappers`
    # exists on NixOS only; `options` does not depend on `config`, so asking for it here cannot recurse. A distro host (system-manager) names its own fusermount3 and gets none.
    (lib.optionalAttrs (options ? security && options.security ? wrappers) (
      lib.mkIf (cfg.enable && d.enable && d.fusermount3 == "${config.security.wrapperDir}/fusermount3") {
        security.wrappers.fusermount3 = {
          setuid = true;
          owner = "root";
          group = "root";
          source = "${lib.getBin pkgs.fuse3}/bin/fusermount3";
        };
      }
    ))

    # THE DRIVE
    (lib.mkIf (cfg.enable && d.enable) {
      pix.drive.configFile = configFile;

      assertions =
        let
          set = lib.filter (o: config.systemd.services.pix.serviceConfig ? ${o}) namespaceOptions;
        in
        [
          {
            assertion = set == [ ];
            message = "pix.drive: ${toString set} would give the unit a mount namespace of its own (or forbid setuid): the FUSE mount would not reach the host";
          }
          {
            assertion = (d.credential.file == null) != (d.credential.command == null);
            message = "pix.drive.credential: set exactly one of `file` and `command`";
          }
          {
            assertion =
              lib.hasPrefix "/" d.mountPoint && lib.hasPrefix "/" cfg.stateDir && lib.hasPrefix "/" cfg.cacheDir;
            message = "pix: mountPoint, stateDir and cacheDir must be absolute paths";
          }
          {
            assertion =
              !(lib.hasPrefix "${d.mountPoint}/" "${cfg.cacheDir}/")
              && !(lib.hasPrefix "${d.mountPoint}/" "${cfg.stateDir}/");
            message = "pix: stateDir and cacheDir must not lie inside mountPoint; the daemon refuses to mount over its own state";
          }
        ];

      systemd.services.pix = {
        description = "pix: the pictures drive, ${cfg.server} at ${d.mountPoint}";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = lib.optional (d.startWhen == null) "multi-user.target";
        unitConfig = {
          RequiresMountsFor = [
            d.mountPoint
            cfg.stateDir
            cfg.cacheDir
          ]
          ++ d.requiresMountsFor;
          # a drive that keeps failing (the folder not empty, the credential refused) stops after five tries in ten minutes instead of looping
          StartLimitIntervalSec = 600;
          StartLimitBurst = 5;
        }
        // lib.optionalAttrs d.requireCacheMountPoint { ConditionPathIsMountPoint = cfg.cacheDir; };
        environment =
          driveEnvironment
          // {
            IMMICH_MOUNT_LOG = d.logLevel;
          }
          // d.credential.environment;
        # the setuid fusermount3's directory first (the daemon and its unmount run it from PATH), then the store's tools
        path = [
          (dirOf (dirOf d.fusermount3))
          pkgs.coreutils
          pkgs.util-linux
        ];
        restartTriggers = lib.optional d.restartOnDeclaration cfg.declaration;
        serviceConfig = {
          Type = "simple";
          User = d.user;
          Group = d.group;
          RuntimeDirectory = "pix";
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          ExecStartPre = [
            "+${directories}"
            "${prepare}"
          ];
          ExecStart = "${cfg.package}/bin/immich-mount daemon";
          # SIGTERM unmounts cleanly (the daemon's own handler) and then there is nothing to detach; after a crash a dead mount is detached here so the next start finds the folder
          ExecStopPost = "-${detach} ${lib.escapeShellArg d.fusermount3} ${lib.escapeShellArg d.mountPoint}";
          Restart = "on-failure";
          RestartSec = 10;
          # 75: the program was replaced by an upgrade and the daemon left once idle so that the new one starts
          SuccessExitStatus = 75;
          RestartForceExitStatus = 75;
          TimeoutStopSec = 30;
        };
      };

      systemd.paths.pix = lib.mkIf (d.startWhen != null) {
        description = "Start the pictures drive once ${toString d.startWhen} exists";
        wantedBy = [ "multi-user.target" ];
        # the same condition as the drive's own (see `requireCacheMountPoint`): a skipped drive would be started again at once by a path that still holds,
        # until the trigger limit failed the path unit
        unitConfig = lib.optionalAttrs d.requireCacheMountPoint {
          ConditionPathIsMountPoint = cfg.cacheDir;
        };
        pathConfig = {
          PathExists = d.startWhen;
          Unit = "pix.service";
        };
      };
    })

    # THE EXTRA DRIVES
    (lib.mkIf (cfg.enable && d.enable && cfg.drives != { }) {
      pix.driveConfigFiles = lib.mapAttrs (_: x: x.config) extraDrives;

      environment.etc = lib.mapAttrs' (
        name: e: lib.nameValuePair "pix/${name}.toml" { source = e.declaration; }
      ) cfg.drives;

      assertions = lib.concatLists (
        lib.mapAttrsToList (
          name: e:
          let
            x = extraDrives.${name};
            set = lib.filter (o: config.systemd.services."pix${name}".serviceConfig ? ${o}) namespaceOptions;
          in
          [
            {
              assertion = set == [ ];
              message = "pix.drives.${name}: ${toString set} would give the unit a mount namespace of its own (or forbid setuid): the FUSE mount would not reach the host";
            }
            {
              assertion = builtins.match "[a-z][a-z0-9]*" name != null && name != "status" && name != "metrics";
              message = "pix.drives.${name}: a name is lowercase letters and digits only (it is part of the unit name pix<name>.service)";
            }
            {
              assertion = lib.hasPrefix "/" e.mountPoint && e.mountPoint != d.mountPoint && !(lib.hasPrefix "${d.mountPoint}/" "${e.mountPoint}/") && !(lib.hasPrefix "${e.mountPoint}/" "${d.mountPoint}/");
              message = "pix.drives.${name}: mountPoint must be an absolute path of its own, neither the main drive's nor inside it";
            }
            {
              assertion = !(lib.hasPrefix "${e.mountPoint}/" "${x.cacheDir}/") && !(lib.hasPrefix "${e.mountPoint}/" "${x.stateDir}/");
              message = "pix.drives.${name}: stateDir and cacheDir must not lie inside mountPoint; the daemon refuses to mount over its own state";
            }
          ]
        ) cfg.drives
      );

      systemd.services = lib.mapAttrs' (name: _: lib.nameValuePair "pix${name}" extraDrives.${name}.unit) cfg.drives;

      systemd.paths = lib.mkIf (d.startWhen != null) (
        lib.mapAttrs' (
          name: e:
          lib.nameValuePair "pix${name}" {
            description = "Start the ${name} drive once ${toString d.startWhen} exists";
            wantedBy = [ "multi-user.target" ];
            unitConfig = lib.optionalAttrs d.requireCacheMountPoint { ConditionPathIsMountPoint = cfg.cacheDir; };
            pathConfig = {
              PathExists = d.startWhen;
              Unit = "pix${name}.service";
            };
          }
        ) cfg.drives
      );
    })

    # THE REPORTER
    (lib.mkIf (cfg.enable && d.enable && cfg.status.enable) {
      systemd.services.pixstatus = {
        description = "pix: write the drive's state as cimx.prom";
        environment = driveEnvironment;
        serviceConfig = {
          Type = "oneshot";
          User = d.user;
          Group = d.group;
          ExecStart = "${writeStatus}";
        };
      };

      # Event-driven, no timer: the drive's own state changes are files appearing, going and being replaced. The account folder holds the
      # outbox and the pending albums; not-uploaded holds the refused files. (The drive writing cimx.prom itself would replace this half.)
      systemd.paths.pixstatus = {
        description = "pix: the drive's state changed";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = [
            stateFolder
            "${stateFolder}/outbox"
            "${stateFolder}/outbox/failed"
            "${dataHome}/immich-mount/not-uploaded"
          ];
          Unit = "pixstatus.service";
        };
      };

      # The root half, the pattern of the other textfile writers of the fleet: the writer is not root, so a root step copies its file.
      systemd.paths.pixmetrics = {
        description = "pix: cimx.prom was written";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = metricsFile;
          Unit = "pixmetrics.service";
        };
      };
      systemd.services.pixmetrics = {
        description = "pix: hand cimx.prom on to the node_exporter textfile directory";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${deliverStatus}";
        };
      };
    })
  ];
}
