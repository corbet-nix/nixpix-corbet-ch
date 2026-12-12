# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/eval-tests.nix: facts that evaluation alone proves. One name per fact; the name is the sentence a failure prints.
{
  lib,
  self,
  system,
  stubs,
  fixtures,
}:
let
  inherit (fixtures)
    base
    keeperBase
    nixos
    nixosWithout
    nixosFlake
    arch
    failing
    fails
    ;

  # store paths in a needle or a text carry string context, which `match` refuses: what is compared here is the text
  has =
    needle: text:
    lib.hasInfix (builtins.unsafeDiscardStringContext needle) (
      builtins.unsafeDiscardStringContext text
    );
  unitText = evaluated: name: evaluated.config.systemd.units.${name}.text;
  hasUnit = evaluated: name: evaluated.config.systemd.units ? ${name};

  # the options that give a unit a mount namespace of its own, or forbid setuid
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
  # a resource limit is the owner's to decide: none of these may appear in a unit of ours
  limits = [
    "MemoryMax="
    "MemoryHigh="
    "CPUQuota="
    "CPUWeight="
    "TasksMax="
    "IOWeight="
    "LimitNOFILE="
    "Nice="
    "IOSchedulingClass="
  ];

  on = nixos [ base ];
  onText = unitText on "pix.service";

  withPath = nixos [
    base
    { pix.drive.startWhen = "/run/secrets/pix"; }
  ];

  # the cache dataset required (a host whose cache is a dataset of its own): started by the path unit
  guarded = nixos [
    base
    {
      pix.drive.startWhen = "/run/secrets/pix";
      pix.drive.requireCacheMountPoint = true;
    }
  ];
  guardedService = unitText guarded "pix.service";
  guardedPath = unitText guarded "pix.path";

  httpServer = nixos [
    base
    { pix.server = lib.mkForce "http://127.0.0.1:2283"; }
  ];

  off = nixos [
    base
    { pix.enable = lib.mkForce false; }
  ];

  # the same system without the modules at all, and with them imported but off
  plain = (nixosWithout [ ]).config.system.build.toplevel.drvPath;
  imported = (nixos [ { pix.enable = lib.mkForce false; } ]).config.system.build.toplevel.drvPath;
  importedWithValues = off.config.system.build.toplevel.drvPath;

  keeper = nixos [ keeperBase ];
  keeperSocket = unitText keeper "pixkeep.socket";
  keeperService = unitText keeper "pixkeep.service";
  keeperUser = nixos [
    keeperBase
    { pix.keeper.user = "pixkeep"; }
  ];

  archOn = arch [ base ];
  archOff = arch [
    base
    { pix.enable = lib.mkForce false; }
  ];
  archKeeper = arch [ keeperBase ];

  flaked = nixosFlake [
    (builtins.removeAttrs base [ "pix" ])
    {
      pix = {
        enable = true;
        server = "https://photos.example.org";
        declaration = base.pix.declaration;
        cacheLimit = "20GB";
        drive = base.pix.drive;
      };
    }
  ];
in
{
  # ── the NixOS plane, drive and reporter on ──────────────────────────────────────────────────────────────────────────────────────────
  "nixos: a whole system with the drive on evaluates" =
    builtins.isString on.config.system.build.toplevel.drvPath;
  "nixos: the drive runs as its user and group" = has "User=alice" onText && has "Group=alice" onText;
  "nixos: the drive is the package's immich-mount daemon" =
    has "ExecStart=${base.pix.package}/bin/immich-mount daemon" onText;
  "nixos: the credential lives in a runtime directory of the unit" =
    has "RuntimeDirectory=pix" onText;
  "nixos: the drive restarts on failure and takes the upgrade exit as success" =
    has "Restart=on-failure" onText && has "SuccessExitStatus=75" onText;
  "nixos: a drive that keeps failing stops after five tries" =
    has "StartLimitBurst=5" onText && has "StartLimitIntervalSec=600" onText;
  "nixos: the unit waits for the mount point, the state and the cache" =
    has "RequiresMountsFor=/home/alice/images" onText
    && has "RequiresMountsFor=/var/lib/pix" onText
    && has "RequiresMountsFor=/var/cache/pix" onText;
  "nixos: nothing lands in a home: HOME and the XDG folders are below the declared state" =
    has "HOME=/var/lib/pix/home" onText
    && has "XDG_CONFIG_HOME=/var/lib/pix/config" onText
    && has "XDG_DATA_HOME=/var/lib/pix/data" onText
    && has "XDG_STATE_HOME=/var/lib/pix/state" onText;
  "nixos: the cache is in its own place" = has "XDG_CACHE_HOME=/var/cache/pix" onText;
  "nixos: the unit has no sandbox that would hide the mount" = lib.all (
    o: !(has "${o}=" onText)
  ) namespaceOptions;
  "nixos: no unit of the drive carries a resource limit" =
    lib.all (name: lib.all (l: !(has l (unitText on name))) limits)
      [
        "pix.service"
        "pixstatus.service"
        "pixmetrics.service"
      ];
  "nixos: the declaration is installed where the drive reads it" =
    on.config.environment.etc."pix/declaration.toml".source == base.pix.declaration;
  "nixos: the command line is on the PATH" =
    lib.elem base.pix.package on.config.environment.systemPackages;
  "nixos: wanted by multi-user.target when nothing starts it" =
    on.config.systemd.services.pix.wantedBy == [ "multi-user.target" ] && !(hasUnit on "pix.path");
  "nixos: a declaration change restarts nothing by default" = !(has "X-Restart-Triggers" onText);
  "nixos: restartOnDeclaration makes a switch restart the drive" = has "X-Restart-Triggers" (
    unitText (nixos [
      base
      { pix.drive.restartOnDeclaration = true; }
    ]) "pix.service"
  );

  # ── an extra drive: the videos tree, a second FUSE mount with a declaration of its own ──────────────────────────────────────────────────
  "nixos: an extra drive is a unit of its own with its own declaration, state, cache, runtime folder and mount point, and the main drive's unit text is unchanged" =
    let
      two = nixos [
        base
        {
          pix.drives.videos = {
            declaration = base.pix.declaration;
            mountPoint = "/home/alice/videos/tree";
            cacheLimit = "10GB";
          };
        }
      ];
      text = unitText two "pixvideos.service";
    in
    hasUnit two "pixvideos.service"
    && two.config.environment.etc."pix/videos.toml".source == base.pix.declaration
    && has "RuntimeDirectory=pixvideos" text
    && has "XDG_STATE_HOME=/var/lib/pix/videos/state" text
    && has "XDG_CACHE_HOME=/var/cache/pix/videos" text
    && has "ExecStart=" text
    && unitText two "pix.service" == onText
    && has "RuntimeDirectory=pix\n" onText;
  "nixos: an extra drive's configuration names its own mount, declaration, cache limit and runtime credential, and the main drive's server" =
    let
      two = nixos [
        base
        {
          pix.drives.videos = {
            declaration = base.pix.declaration;
            mountPoint = "/home/alice/videos/tree";
            cacheLimit = "10GB";
            uploads = false;
          };
        }
      ];
      configText = builtins.readFile two.config.pix.driveConfigFiles.videos;
    in
    has "path = \"/home/alice/videos/tree\"" configText
    && has "limit = \"10GB\"" configText
    && has "enabled = false" configText
    && has "file = \"/etc/pix/videos.toml\"" configText
    && has "file = \"/run/pixvideos/credential\"" configText
    && has "url = \"https://photos.example.org\"" configText;
  "nixos: an extra drive is refused with the main drive's mount point or a bad name" =
    failing (
      nixos [
        base
        {
          pix.drives.videos = {
            declaration = base.pix.declaration;
            mountPoint = base.pix.drive.mountPoint;
            cacheLimit = "10GB";
          };
        }
      ]
    ) != [ ]
    && failing (
      nixos [
        base
        {
          pix.drives."Bad-Name" = {
            declaration = base.pix.declaration;
            mountPoint = "/home/alice/videos/tree";
            cacheLimit = "10GB";
          };
        }
      ]
    ) != [ ];
  "nixos: with no extra drive nothing of one exists" = !(hasUnit on "pixvideos.service") && !(on.config.environment.etc ? "pix/videos.toml");

  # ── a drive started by the credential's source ──────────────────────────────────────────────────────────────────────────────────────
  "nixos: with startWhen the path unit starts the drive and no target does" =
    hasUnit withPath "pix.path"
    && has "PathExists=/run/secrets/pix" (unitText withPath "pix.path")
    && has "Unit=pix.service" (unitText withPath "pix.path")
    && withPath.config.systemd.services.pix.wantedBy == [ ];

  # ── a cache dataset that is not there: skipped, never failed ────────────────────────────────────────────────────────────────────────────
  # (read on systemd 262: a path unit retriggers a service that a Condition skipped for as long as its path holds, and the trigger limit then FAILS the path
  # unit; so the condition must be on the path unit too, and an Assert is never right: it fails the start)
  "nixos: a required cache mount point is a CONDITION on the drive, never an assertion" =
    has "ConditionPathIsMountPoint=/var/cache/pix" guardedService && !(has "AssertPath" guardedService);
  "nixos: ... and on its path unit too, so a missing dataset can neither fail the drive nor spin the path unit into the trigger limit" =
    has "ConditionPathIsMountPoint=/var/cache/pix" guardedPath && !(has "AssertPath" guardedPath);
  "nixos: without the requirement neither unit has a condition on the cache" =
    !(has "ConditionPathIsMountPoint" onText)
    && !(has "ConditionPathIsMountPoint" (unitText withPath "pix.path"));

  # ── the reporter ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  "nixos: the reporter is four units, none a timer" =
    lib.all (hasUnit on) [
      "pixstatus.service"
      "pixstatus.path"
      "pixmetrics.service"
      "pixmetrics.path"
    ]
    && !(hasUnit on "pixstatus.timer")
    && !(hasUnit on "pixmetrics.timer");
  "nixos: the state change is watched in the account folder of the server (host-port)" =
    has "PathChanged=/var/lib/pix/data/immich-mount/cimx/photos.example.org-443" (
      unitText on "pixstatus.path"
    )
    && has "PathChanged=/var/lib/pix/data/immich-mount/cimx/photos.example.org-443/outbox" (
      unitText on "pixstatus.path"
    )
    && has "PathChanged=/var/lib/pix/data/immich-mount/not-uploaded" (unitText on "pixstatus.path");
  "nixos: a server with a port names its account folder host-port" =
    has "immich-mount/cimx/127.0.0.1-2283/outbox" (unitText httpServer "pixstatus.path");
  "nixos: the root step is triggered by the file the writer renames into place" =
    has "PathChanged=/var/lib/pix/metrics/cimx.prom" (unitText on "pixmetrics.path");
  "nixos: the writer is the drive's user and the root step is root" =
    has "User=alice" (unitText on "pixstatus.service")
    && !(has "User=" (unitText on "pixmetrics.service"));
  "nixos: without status.enable there is no reporter" =
    let
      quiet = nixos [
        base
        { pix.status.enable = lib.mkForce false; }
      ];
    in
    !(lib.any (hasUnit quiet) [
      "pixstatus.service"
      "pixstatus.path"
      "pixmetrics.service"
      "pixmetrics.path"
    ]);

  # ── off is off ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  "nixos: with pix.enable off no unit of ours exists, whatever else is set" =
    !(lib.any (hasUnit off) [
      "pix.service"
      "pix.path"
      "pixstatus.service"
      "pixstatus.path"
      "pixmetrics.service"
      "pixmetrics.path"
    ]);
  "nixos: with pix.enable off no file and no package is added" =
    !(off.config.environment.etc ? "pix/declaration.toml")
    && !(lib.elem base.pix.package off.config.environment.systemPackages);
  "nixos: a system with the modules imported and off is the same system (toplevel drvPath) as without them" =
    plain == imported && plain == importedWithValues;
  "nixos: ... and that comparison is not vacuous: the same system with pix on is a different one" =
    plain != on.config.system.build.toplevel.drvPath;

  # ── the setuid fusermount3 wrapper and the declaration's existence ──────────────────────────────────────────────────────────────────
  "nixos: the drive on the NixOS wrapper path declares the setuid fusermount3 wrapper" =
    on.config.security.wrappers.fusermount3.setuid
    && on.config.security.wrappers.fusermount3.owner == "root"
    && on.config.security.wrappers.fusermount3.group == "root"
    && on.config.security.wrappers.fusermount3.source == "${lib.getBin on.pkgs.fuse3}/bin/fusermount3";
  "nixos: a distro's own fusermount3 path gets no wrapper" =
    !(
      (nixos [
        base
        { pix.drive.fusermount3 = "/usr/bin/fusermount3"; }
      ]).config.security.wrappers
        ? fusermount3
    );
  "nixos: the command line alone (drive off) declares no wrapper" =
    !(
      (nixos [
        base
        { pix.drive.enable = lib.mkForce false; }
      ]).config.security.wrappers
        ? fusermount3
    );
  "refused: a declaration that does not exist (NixOS)" = lib.any (has "does not exist") (
    failing (nixos [
      base
      { pix.declaration = lib.mkForce /nonexistent/tree.toml; }
    ])
  );
  "refused: a declaration that does not exist (system-manager)" = lib.any (has "does not exist") (
    failing (arch [
      base
      { pix.declaration = lib.mkForce /nonexistent/tree.toml; }
    ])
  );
  "arch: the same module sets no wrapper and fails nothing for an existing declaration" =
    failing archOn == [ ];

  # ── the refusals ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  "refused: a sandbox option on the drive's unit" = lib.any (has "PrivateTmp") (
    failing (nixos [
      base
      { systemd.services.pix.serviceConfig.PrivateTmp = true; }
    ])
  );
  "refused: NoNewPrivileges (the setuid fusermount3 would fail)" = lib.any (has "NoNewPrivileges") (
    failing (nixos [
      base
      { systemd.services.pix.serviceConfig.NoNewPrivileges = true; }
    ])
  );
  "refused: both a credential file and a credential command" = lib.any (has "exactly one") (
    failing (nixos [
      base
      { pix.drive.credential.file = "/run/secrets/pix"; }
    ])
  );
  "refused: neither a credential file nor a credential command" = lib.any (has "exactly one") (
    failing (nixos [
      base
      { pix.drive.credential.command = lib.mkForce null; }
    ])
  );
  "refused: a cache inside the mount point" = lib.any (has "must not lie inside mountPoint") (
    failing (nixos [
      base
      { pix.cacheDir = "/home/alice/images/cache"; }
    ])
  );
  "refused: a state inside the mount point" = lib.any (has "must not lie inside mountPoint") (
    failing (nixos [
      base
      { pix.stateDir = "/home/alice/images/state"; }
    ])
  );
  "refused: a relative mount point" = lib.any (has "absolute") (
    failing (nixos [
      base
      { pix.drive.mountPoint = lib.mkForce "images"; }
    ])
  );
  "refused: a drive without a cache limit is no evaluation (the host decides from its need)" = fails (
    (nixos [
      (builtins.removeAttrs base [ "pix" ])
      {
        pix = {
          inherit (base.pix)
            enable
            package
            server
            declaration
            ;
          drive = base.pix.drive;
        };
      }
    ]).config.systemd.units."pix.service".text
  );
  "a drive on a sound declaration raises no assertion" = failing on == [ ];

  # ── the flake's own module ──────────────────────────────────────────────────────────────────────────────────────────────────────────
  "flake module: the package defaults to this flake's own build" =
    toString flaked.config.pix.package == toString self.packages.${system}.cimx;

  # ── the Arch plane (system-manager's option surface) ────────────────────────────────────────────────────────────────────────────────
  "arch: the module evaluates against system-manager's option surface and sets nothing outside it" =
    builtins.isAttrs archOn.config.systemd.services.pix;
  "arch: the same drive unit as on NixOS" =
    archOn.config.systemd.services.pix.serviceConfig.User == "alice"
    &&
      archOn.config.systemd.services.pix.serviceConfig.ExecStart
      == "${base.pix.package}/bin/immich-mount daemon"
    && archOn.config.systemd.services.pix.serviceConfig.RuntimeDirectory == "pix";
  "arch: the declaration and the command line arrive" =
    archOn.config.environment.etc."pix/declaration.toml".source == base.pix.declaration
    && archOn.config.environment.systemPackages == [ base.pix.package ];
  "arch: the reporter's paths are declared" =
    builtins.isAttrs archOn.config.systemd.paths.pixstatus
    && builtins.isAttrs archOn.config.systemd.paths.pixmetrics;
  "arch: a distro's own fusermount3 is a setting, not a NixOS wrapper" =
    let
      distro = arch [
        base
        { pix.drive.fusermount3 = "/usr/bin/fusermount3"; }
      ];
    in
    lib.elem "/usr" distro.config.systemd.services.pix.path
    && has "/usr/bin/fusermount3 /home/alice/images" distro.config.systemd.services.pix.serviceConfig.ExecStopPost;
  "nixos: the stop detaches only a mount point the mount table still lists" =
    let
      stop = on.config.systemd.services.pix.serviceConfig.ExecStopPost;
    in
    lib.hasPrefix "-/nix/store/" (builtins.unsafeDiscardStringContext stop)
    && has "/run/wrappers/bin/fusermount3 /home/alice/images" stop;
  "arch: with pix.enable off nothing is declared" =
    archOff.config.systemd.services == { }
    && archOff.config.systemd.paths == { }
    && archOff.config.systemd.sockets == { }
    && archOff.config.environment.etc == { }
    && archOff.config.environment.systemPackages == [ ];
  "arch: the drive's refusals hold there too" = lib.any (has "exactly one") (
    failing (arch [
      base
      { pix.drive.credential.file = "/run/secrets/pix"; }
    ])
  );

  # ── the keeper, a module of its own ─────────────────────────────────────────────────────────────────────────────────────────────────
  "keeper: a whole system with the keeper on evaluates" =
    builtins.isString keeper.config.system.build.toplevel.drvPath;
  "keeper: the socket listens where it is told and is wanted by sockets.target" =
    has "ListenStream=127.0.0.1:8091" keeperSocket && has "WantedBy=sockets.target" keeperSocket;
  "keeper: the service is started by the socket alone" = !(has "WantedBy=" keeperService);
  "keeper: the service runs the helper mode and ends by itself, which is no failure" =
    has "ExecStart=" keeperService && has "Restart=no" keeperService;
  "keeper: the key comes through systemd's credentials, never the unit text" =
    has "LoadCredential=key:/run/secrets/pix-keeper-key" keeperService
    && !(has "CIMX_KEY_FILE" keeperService);
  "keeper: a dynamic user unless one is named" =
    has "DynamicUser=true" keeperService && has "User=pixkeep" (unitText keeperUser "pixkeep.service");
  "keeper: it is sandboxed (it needs no mount, no home, no write)" =
    has "ProtectSystem=strict" keeperService
    && has "ProtectHome=true" keeperService
    && has "NoNewPrivileges=true" keeperService;
  "keeper: no resource limit" = lib.all (l: !(has l keeperService) && !(has l keeperSocket)) limits;
  "keeper: off, no unit and no file" =
    let
      quiet = nixos [
        keeperBase
        { pix.keeper.enable = lib.mkForce false; }
      ];
    in
    !(hasUnit quiet "pixkeep.socket")
    && !(hasUnit quiet "pixkeep.service")
    && !(quiet.config.environment.etc ? "pix/keeper/declaration.toml");
  "keeper: the same units on the Arch plane" =
    archKeeper.config.systemd.sockets.pixkeep.socketConfig.ListenStream == "127.0.0.1:8091"
    &&
      archKeeper.config.systemd.services.pixkeep.serviceConfig.LoadCredential
      == "key:/run/secrets/pix-keeper-key";
  "keeper: the drive's switches and the keeper's are independent" =
    !(hasUnit keeper "pix.service") && !(hasUnit on "pixkeep.socket");
}
