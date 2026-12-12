# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/keeper-app.nix: the keeper's Kubernetes application (lib/keeper-app), evaluated with invented facts and read as the cluster would read it. Pure evaluation: nothing is
# built but the verdict. The values below are examples, not any site's.
{
  lib,
  pkgs,
  self,
}:
let
  keeperApp = self.lib.keeperApp;

  base = {
    name = "keeperapp";
    image = "corbet/cimx:0123456789abcdef0123456789abcdef";
    port = 8080;
    server = "https://gallery.gallery.svc.cluster.local:5443";
    caller = {
      namespace = "gallery";
      app = "gallery";
    };
    slot = "c";
    category = "media";
    storageClass = "jfs-c";
    claimSize = "10Ti";
    describe = true;
    renames = false;
    secrets = {
      gallery = {
        name = "gallerykey";
        field = "apikey";
      };
      workers = {
        name = "workersai";
        accountField = "CLOUDFLARE_ACCOUNT_ID";
        tokenField = "WORKERS_AI_TOKEN";
      };
    };
    requests = {
      cpu = "50m";
      memory = "64Mi";
    };
    uid = 65534;
  };

  app = keeperApp base;
  plain = keeperApp (base // { describe = false; });
  # one keeper for the images tree and the videos tree: a second declaration file
  two = keeperApp (
    base
    // {
      declarations = [
        "tree.toml"
        "videos.toml"
      ];
    }
  );
  twoMain = lib.head (lib.head two.files."deployment.yaml").spec.template.spec.containers;
  twoKustomization = lib.head two.files."kustomization.yaml";
  only = file: lib.head app.files.${file};
  deployment = only "deployment.yaml";
  pod = deployment.spec.template.spec;
  main = lib.head pod.containers;
  init = lib.head pod.initContainers;
  policy = only "networkpolicy.yaml";
  kustomization = only "kustomization.yaml";
  secretsDocs = app.files."external-secrets.yaml";
  text = builtins.toJSON app.files;
  has = needle: lib.hasInfix needle text;
  argsText = lib.concatStringsSep " " main.args;
  envNames = map (e: e.name) main.env;
  refuses = facts: !(builtins.tryEval (builtins.deepSeq (keeperApp facts).files true)).success;

  facts = {
    "files: every listed name has its objects, and every object file is listed" =
      lib.sort lib.lessThan app.names == lib.sort lib.lessThan (lib.attrNames app.files);
    "files: the kustomization lists every object file but itself" =
      lib.sort lib.lessThan kustomization.resources
      == lib.sort lib.lessThan (lib.filter (n: n != "kustomization.yaml") app.names);
    "pod: ONE replica, replaced rather than rolled" =
      deployment.spec.replicas == 1 && deployment.spec.strategy.type == "Recreate";
    "pod: runs the helper as the brief says" =
      lib.hasInfix "keep --serve --idle 0 --listen 0.0.0.0:8080 --describe /var/lib/cimx" argsText
      && lib.hasInfix "--server https://gallery.gallery.svc.cluster.local:5443" argsText
      && lib.hasInfix "--key-file /work/apikey" argsText
      && lib.hasInfix "--declaration /etc/cimx/tree.toml" argsText;
    "pod: never ends by idleness (a service nothing wakes on demand)" =
      lib.hasInfix "--idle 0" argsText;
    "pod: the renames flag is off unless asked" = !(lib.hasInfix "--renames" argsText);
    "pod: the case flag is off unless asked" = !(lib.hasInfix "--case" argsText);
    "pod: case on adds the flag" =
      let
        withCase =
          lib.head
            (lib.head (keeperApp (base // { case = true; })).files."deployment.yaml")
            .spec.template.spec.containers;
      in
      lib.elem "--case" withCase.args;
    "pod: renames on shares the describing state" =
      let
        withRenames =
          lib.head
            (lib.head (keeperApp (base // { renames = true; })).files."deployment.yaml")
            .spec.template.spec.containers;
      in
      lib.hasInfix "--renames /var/lib/cimx" (lib.concatStringsSep " " withRenames.args);
    "pod: the describing endpoint's two values come from the secret, not from the manifest" =
      lib.elem "CLOUDFLARE_ACCOUNT_ID" envNames
      && lib.elem "WORKERS_AI_TOKEN" envNames
      && lib.all (e: e ? valueFrom -> e.valueFrom.secretKeyRef.name == "workersai") main.env;
    "pod: without describing there is no endpoint value and no second secret" =
      let
        p = lib.head (lib.head plain.files."deployment.yaml").spec.template.spec.containers;
      in
      !(lib.elem "WORKERS_AI_TOKEN" (map (e: e.name) p.env))
      && !(lib.hasInfix "--describe" (lib.concatStringsSep " " p.args))
      && lib.length plain.files."external-secrets.yaml" == 1;
    "pod: requests only, no resource limit anywhere" =
      !(has "\"limits\"") && main.resources == { requests = base.requests; };
    "pod: no probe (every connection starts a pass)" =
      !(has "livenessProbe") && !(has "readinessProbe") && !(has "startupProbe");
    "pod: pulls nothing, the node imports the image" =
      main.imagePullPolicy == "Never" && init.imagePullPolicy == "Never";
    "pod: non-root, no privilege, no capability, read-only root" =
      pod.securityContext.runAsNonRoot
      && main.securityContext.readOnlyRootFilesystem
      && main.securityContext.allowPrivilegeEscalation == false
      && main.securityContext.capabilities.drop == [ "ALL" ]
      && init.securityContext == main.securityContext;
    "pod: the key is copied private (umask 077) and the trust file is the public roots plus the cluster CA" =
      let
        script = lib.elemAt init.command 2;
      in
      lib.hasInfix "umask 077" script
      && lib.hasInfix "cp /secret/apikey /work/apikey" script
      && lib.hasInfix "cat \"$SSL_CERT_FILE\" /ca/ca.crt > /work/trust.crt" script;
    "pod: the trust file the program reads is the one the init container wrote" = lib.any (
      e: e.name == "SSL_CERT_FILE" && e.value == "/work/trust.crt"
    ) main.env;
    "pod: the work folder is memory, the main container only reads it" =
      lib.any (v: v.name == "work" && v.emptyDir.medium == "Memory") pod.volumes
      && lib.any (m: m.name == "work" && m.readOnly) main.volumeMounts;
    "pod: the state is the claim, in a folder of its own, at the path the flags name" = lib.any (
      m: m.name == "state" && m.mountPath == "/var/lib/cimx" && m.subPath == "cimx"
    ) main.volumeMounts;
    "pod: logs go to the container's output (no log volume)" = !(has "/var/log");
    "claim: the class and the constant size the cluster's own check demands" =
      let
        c = only "pvc.yaml";
      in
      c.spec.storageClassName == "jfs-c" && c.spec.resources.requests.storage == "10Ti";
    "wall: only the named caller, only the helper's port, ingress only" =
      policy.spec.policyTypes == [ "Ingress" ]
      && lib.length policy.spec.ingress == 1
      &&
        (lib.head policy.spec.ingress).from == [
          {
            namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "gallery";
            podSelector.matchLabels.app = "gallery";
          }
        ]
      &&
        (lib.head policy.spec.ingress).ports == [
          {
            protocol = "TCP";
            port = 8080;
          }
        ];
    "wall: the namespace carries the category's address pool" =
      (only "namespace.yaml").metadata.annotations."ipam.cilium.io/ip-pool" == "media";
    "secrets: two ExternalSecrets, each keeps its Secret (creationPolicy Owner) and reads the store by namespace and name" =
      lib.length secretsDocs == 2
      && lib.all (
        s:
        s.kind == "ExternalSecret"
        && s.spec.target.creationPolicy == "Owner"
        && lib.all (d: lib.hasPrefix "keeperapp/" d.remoteRef.key) s.spec.data
      ) secretsDocs;
    "secrets: the Gallery key is one field, the endpoint's secret has two" =
      map (s: lib.length s.spec.data) secretsDocs == [
        1
        2
      ];
    "kustomization: the declaration is generated from tree.toml, hash suffix kept so a change restarts the helper" =
      let
        gen = lib.head kustomization.configMapGenerator;
      in
      gen.name == "declaration" && gen.files == [ "tree.toml" ] && !(gen ? options);
    "declarations: the default is the one file, so a consumer that names no second declaration is unchanged" =
      lib.length (lib.filter (arg: arg == "--declaration") main.args) == 1;
    "declarations: a second file is generated into the one ConfigMap and given to the helper as a second --declaration" =
      let
        gen = lib.head twoKustomization.configMapGenerator;
        argsTwo = lib.concatStringsSep " " twoMain.args;
      in
      gen.name == "declaration"
      && gen.files == [
        "tree.toml"
        "videos.toml"
      ]
      && lib.hasInfix "--declaration /etc/cimx/tree.toml --declaration /etc/cimx/videos.toml keep --serve" argsTwo;
    "kustomization: the slot ConfigMap has no suffix (the scheduling components read it by name)" =
      let
        gen = lib.elemAt kustomization.configMapGenerator 1;
      in
      gen.name == "scheduling" && gen.literals == [ "slot=c" ] && gen.options.disableNameSuffixHash;
    "kustomization: the cluster's conventions are components" =
      lib.all (c: lib.elem c kustomization.components)
        [
          "../../components/cluster-ca-bundle"
          "../../components/class/anchored"
          "../../components/scheduling/anchored"
          "../../components/scheduling/slot-required"
          "../../components/externalsecret-protection"
        ];
    "names: no object the app makes carries a hyphen in its name" =
      lib.all (o: !(lib.hasInfix "-" o.metadata.name)) (
        lib.concatLists (lib.attrValues (lib.removeAttrs app.files [ "kustomization.yaml" ]))
      )
      && lib.all (
        g: !(lib.hasInfix "-" g.name) || g.name == "scheduling"
      ) kustomization.configMapGenerator;
    "refusals: a hyphenated name, a privileged port, a slot that is not one letter, renames without describing" =
      refuses (base // { name = "keeper-app"; })
      && refuses (base // { port = 80; })
      && refuses (base // { slot = "cc"; })
      && refuses (
        base
        // {
          describe = false;
          renames = true;
        }
      );
    "pure: the names need nothing but lib (no package set)" = (keeperApp base).names != [ ];
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: ok != true) facts);
in
if failed == [ ] then
  pkgs.runCommand "pix-keeper-app" { } ''
    echo ${toString (lib.length (lib.attrNames facts))} facts hold > $out
  ''
else
  pkgs.runCommand "pix-keeper-app" { } ''
    echo "pix keeper-app failed:" >&2
    ${lib.concatMapStringsSep "\n" (name: "echo ${lib.escapeShellArg "  - ${name}"} >&2") failed}
    exit 1
  ''
