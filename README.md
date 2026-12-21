# nixpix

<!-- ccid:security:begin (rendered by ccid render; do not edit by hand) -->
**Security and dependencies:** watched by Renovate (with OSV vulnerability alerts); an update is merged only when its tests pass. See the [security policy](SECURITY.md).
<!-- ccid:security:end -->

The pictures drive, declared. An [Immich](https://immich.app) library shown as one folder tree on every host, read and write, built from [`cimx`](https://git.corbet.ch/corbet-libre/cimx): the tags of the library become folder levels, a file saved into a folder is uploaded with that folder's tags, and moving, copying or deleting a file is the matching change of tags. This repository is the deployment half: the package, the units that mount the tree, a status reporter, and the helper that keeps the tags right next to the server. The code is `cimx`.

Everything is **off** until a host switches it on. With `pix.enable` unset the modules declare options and nothing else: no unit, no file, no package. A check proves that a system with the modules imported and switched off has the same toplevel as one without them.

## What it declares

| Switch | What the host gets |
|---|---|
| `pix.enable` | the `cimx` command line on the PATH; the declaration at `/etc/pix/declaration.toml` |
| `pix.drive.enable` | `pix.service`: the drive, a FUSE mount of the library at `pix.drive.mountPoint`, run as one user; with `pix.drive.startWhen`, `pix.path` starts it when the credential's source exists |
| `pix.status.enable` | `pixstatus.service` writes `cimx status` as Prometheus text on a change of the drive's state, `pixmetrics.service` hands the file on to the node_exporter textfile directory; two path units are the triggers, nothing is a timer |
| `pix.keeper.enable` (module `keeper`, a separate import) | `pixkeep.socket` and `pixkeep.service`: the keeper's helper, started by the server's workflow webhook on the socket, one pass per request, ending when idle |

## Quickstart

```nix
{
  inputs.nixpix.url = "git+https://git.corbet.ch/corbet-nix/nixpix-corbet-ch.git";
  inputs.nixpix.inputs.nixpkgs.follows = "nixpkgs";
}
```

On a NixOS host, import `inputs.nixpix.nixosModules.pix`; on a distro host managed by system-manager, `inputs.nixpix.systemManagerModules.pix`. It is the same file:

```nix
pix = {
  enable = true;
  server = "https://photos.example.org";
  declaration = ./pix/declaration.toml;      # which folders, in which order, with which levels
  cacheLimit = "20GB";                       # no default: the host sizes it from its need
  drive = {
    enable = true;
    user = "alice";
    group = "alice";
    mountPoint = "/home/alice/images";       # an EMPTY folder
    credential.file = "/run/secrets/pix";    # or credential.command = "sops --decrypt --extract '[\"key\"]' ..."
    startWhen = "/run/secrets/pix";          # the drive starts when the secret is there
  };
  status.enable = true;
};
```

The keeper's host imports `nixosModules.keeper` (or `systemManagerModules.keeper`) and sets `pix.keeper.{enable, server, declaration, listen, credentialFile}`. A NixOS host running the `cimx` contract tests imports `nixosModules.cimxtest` (a disposable Gallery, socket-activated on `127.0.0.1:2283`).

## Design

**One drive per physical host.** The seats (VMs) and containers of a host get the folder from the host's drive; a host that exports its files over NFS cannot export the mount (the kernel's NFS server cannot enter a FUSE mount that does not allow other users), so a laptop runs its own.

**A system unit running as a user, with no sandbox.** The mount is made by `fusermount3` in the unit's mount namespace. Any option that gives the unit a namespace of its own would keep the mount inside it, and `NoNewPrivileges` would make the setuid `fusermount3` fail. The module sets none of them and asserts that nobody else does. The mount has no `allow_other`: only the drive's user enters it, root included among the others, so a consumer must run as that uid.

**How the mount reaches the other systems of a host.** The mount is made once, in the host's initial mount namespace. The kernel propagates a mount made on a member of a shared peer group to every peer and to every slave of the group. Containers and VM views that receive the host's home categories as slaves therefore see a mount made inside a category, with no option of their own. The mount point must lie inside such a category. A mount that appears after a virtiofs daemon started may need that daemon's VM restarted once.

**The state is declared and is not a home.** `pix.stateDir` holds what must outlive the cache: the configuration, the outbox of saves waiting for the server (the only copy of a save until the server has it), albums made on this host that wait for their first picture, the learned tag ids, the describing ledger and the files the server refused. The unit's `HOME` and XDG folders all lie below it. `pix.cacheDir` holds what can be fetched again.

**The credential.** The drive reads one file: the kind (`api-key` or `session`) on the first line, the secret on the second. The module never holds the secret: `credential.file` names a file the host's secrets path delivered, or `credential.command` prints it. Either way it is written to `/run/pix/credential` (tmpfs, 0600) by the drive's own user at each start, and never reaches the store, an argument list, the environment or the journal. An API key cannot read the server's change stream, so tag changes made elsewhere show within the freshness window; a session gets the stream.

**The declaration is a file, not unit text.** It is installed at `/etc/pix/declaration.toml`, so changing it changes no unit. The drive reads it once, at its start. `pix.drive.restartOnDeclaration` makes a switch restart the drive for it.

**The reporter is event driven.** The drive's state changes are files appearing, going and being replaced (the outbox, the pending albums, the refused uploads). A path unit watches them and runs `cimx status` into `cimx.prom`; a second path unit watches that file and a root step copies it into the textfile directory, refusing any line that is not one of its own `cimx_` series.

**The keeper's helper polls nothing.** The server's workflow webhook posts to the socket; systemd starts `cimx keep --serve`; it answers at once, runs a pass, and ends after `pix.keeper.idle` seconds without a request. It reads its key through systemd's credentials and runs sandboxed as a dynamic user.

No unit of this repository sets a resource limit.

## Checks

| Check | What it proves |
|---|---|
| `package` | the released `cimx` binaries are fetched and run (nothing is compiled) |
| `eval-tests` | both planes (a real NixOS system, and system-manager's option surface), drive, reporter and keeper on and off, the refusals, the default package |
| `scripts` | the generated credential script writes the drive's format and the configuration, and the root step delivers a valid file and refuses a foreign series |
| `keeper-app` | the keeper's Kubernetes application (`lib/keeper-app`), evaluated with invented facts |
| `image` | the keeper's OCI image: tag, entrypoint, user, environment and layers |
| `cli` | the real programs: `cimx check` on the test declaration, the real `cimx status` through the mapping to `cimx.prom` and on through the root step, and the keeper's helper started by a socket the way systemd starts it |

No VM tests. `nix flake check` runs all six.

## Repository layout

| Path | Purpose |
|---|---|
| `flake.nix` | outputs: `packages.<system>.{cimx,default,keeperImage}`, `lib.{keeperImage,keeperApp}`, `nixosModules.{pix,keeper,default}`, `systemManagerModules.{pix,keeper,default}`, `checks` |
| `pkgs/cimx/default.nix` | the package: `immich-mount` (the drive) and `cimx` (the command line), the static release binaries of the cimx repository, fetched by version and checksum |
| `modules/pix/default.nix` | the host plane: command line, drive, reporter; the long header is the design |
| `modules/pix/prom.jq` | `cimx status` as Prometheus text |
| `modules/keeper/default.nix` | the keeper's socket and helper |
| `modules/cimxtest/default.nix` | the cimx contract tests' disposable Gallery, socket-activated |
| `lib/keeper-app/default.nix` | the keeper's helper as one Kubernetes application, as plain objects from the consumer's facts |
| `pkgs/keeper-image/default.nix` | the keeper's helper as an OCI image for a node that imports images from the Nix store |
| `checks/` | the checks above |

The version of the package is `version` in `pkgs/cimx/default.nix`, with the checksum of each asset beside it; a new release changes both together. `inputs.cimx-src` in `flake.lock` is the repository tree the checks read their test declaration from; the input is pinned by `?rev=` to the release commit and is bumped together with the package version.

## What this does not own

- **The drive's code, the tree's rules, the keeper's rules.** They are in [`cimx`](https://git.corbet.ch/corbet-libre/cimx).
- **The setuid `fusermount3` of a distro host.** On NixOS the module declares it (`security.wrappers`, when `pix.drive.fusermount3` is the wrapper path); a distro host has it from its package manager, and `pix.drive.fusermount3` names where it is.
- **The secrets path and the cache's filesystem.** The module reads a file or runs a command, and uses a directory.
- **Which hosts enable what.** That is a host's own declaration.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
