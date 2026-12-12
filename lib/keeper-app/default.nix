# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/keeper-app: the keeper's helper as one Kubernetes application (one namespace, one replica), as plain objects.
#
#   keeperApp { lib } facts  ->  { files = { "<file name>" = [ <object> ... ]; ... }; names = [ <file name> ... ]; }
#
# What it declares: the helper `cimx keep --serve --describe` (the keeper's pass and the describing pass after it, started by whatever connects to its port: the Gallery's
# workflows `cimx apply --keeper` creates, one POST for the first pass), as a Deployment of ONE replica with an init container, a Service, a claim for its state, a
# NetworkPolicy that admits only the Gallery, and the two ExternalSecrets that bring the Gallery key and the describing endpoint's token. Nothing here runs: the objects are
# DATA. The consumer writes them as YAML into the repository its cluster reads (infra's lib/generated-files.nix, tools/pix/sync-workloads), so the cluster carries a render.
#
# The consumer's values are `facts`; every one is named below, none has a default that is a fact of one site. Only `lib` is needed (never `pkgs`): the file NAMES depend on
# nothing else, which is what a consumer needs to list its generated paths without evaluating a package set.
#
# THE POD
#   - An init container of the SAME image copies the Gallery key from the Secret volume into a private in-memory folder (mode 0600: `cimx` refuses a key file that its group or
#     others can read, and a Secret volume cannot hand a non-root user such a file) and builds ONE trust file: the image's public roots (the describing endpoint is a public HTTPS
#     name) followed by the cluster's own CA (the Gallery is reached through a certificate of the in-cluster service CA). `SSL_CERT_FILE` names that file. A directory of
#     certificates (`SSL_CERT_DIR`) would also be read, but a ConfigMap volume's directory holds `..data` links that the loader insists on reading.
#   - The main container runs `cimx` as the image's non-root user with a read-only root filesystem, no capability, no resource limit (requests only). The describing state lives
#     on the claim; `tmp` and `work` are in-memory folders.
#   - NO PROBES. The helper answers EVERY connection with 202 and starts a pass, including a probe's: a kubelet probe would make the whole library be read again every period.
#     The container restarts on exit; nothing else judges it.
#
# THE DECLARATION. The consumer's copy of `tree.toml` (next to the kustomization) becomes the ConfigMap `declaration` through a kustomize `configMapGenerator` entry: the
# generated ConfigMap carries a content-hash suffix, so a changed declaration is a changed Deployment and the helper restarts (it reads the declaration once, at its start).
# With the optional fact `declarations` (a list of file names, default `[ "tree.toml" ]`) the ConfigMap holds every file and the helper gets one `--declaration` for each: one
# keeper then serves the trees of images and of videos (a declaration shows one media) with one state folder and one daily ceiling.
#
# FACTS
#   name           the application: namespace, Deployment, Service, the `app` label and the first part of the remote key of each Secret (lowercase letters and digits)
#   image          the image reference the pod runs (`corbet/cimx:<tag>`); imagePullPolicy is Never: the node imports it from its store
#   port           the port the helper listens on (0.0.0.0)
#   server         the Gallery as the POD reaches it (the in-cluster service name, TLS of the cluster CA), no trailing slash
#   caller         { namespace, app, } the only pods that may reach the helper (the Gallery)
#   slot           the slot letter the pod is anchored to (the Gallery's: its state is a volume of that slot)
#   category       the wall category of the namespace (label and address pool)
#   storageClass   the claim's StorageClass; the request is the constant that class asks (`claimSize`)
#   claimSize      the claim's `storage` value
#   describe       true: `--describe <state>` (the describing pass after each keeper pass)
#   renames        true: `--renames <state>` (renaming pictures for real through the helper; shares the state with the describing pass)
#   case           true: `--case` (each pass first lowers a tag or album name that came in upper case and merges its case twins); optional, off
#   secrets        { gallery = { name, field }; workers = { name, accountField, tokenField }; } the two Secrets the ExternalSecrets make (the consumer names them; no hyphen needed)
#   requests       { cpu, memory } for the main container
#   uid            the user and group of the pod
{ lib }:
facts:
let
  inherit (facts)
    name
    image
    port
    server
    caller
    slot
    category
    storageClass
    claimSize
    describe
    renames
    secrets
    requests
    uid
    ;

  case = facts.case or false;
  state = "/var/lib/cimx";
  declarations = facts.declarations or [ "tree.toml" ];
  declarationPaths = map (file: "/etc/cimx/${file}") declarations;
  keyFile = "/work/apikey";
  trustFile = "/work/trust.crt";

  labels = {
    app = name;
  };

  # The copy of the key and the one trust file. `$SSL_CERT_FILE` is the image's own (its public roots); the container that runs `cimx` is given the combined file instead.
  prepare = ''
    set -eu
    umask 077
    cp /secret/${secrets.gallery.field} ${keyFile}
    cat "$SSL_CERT_FILE" /ca/ca.crt > ${trustFile}
  '';

  secure = {
    allowPrivilegeEscalation = false;
    readOnlyRootFilesystem = true;
    capabilities.drop = [ "ALL" ];
  };

  namespaceObject = {
    apiVersion = "v1";
    kind = "Namespace";
    metadata = {
      inherit name;
      # the same value as the namespace map of the cluster (add-on net2-namespaces); set here too so the app works before the nodes get the map
      annotations."ipam.cilium.io/ip-pool" = category;
      labels = {
        "pod-security.kubernetes.io/enforce" = "baseline";
        "pod-security.kubernetes.io/warn" = "restricted";
        "network.corbet.ch/category" = category;
      };
    };
  };

  claim = {
    apiVersion = "v1";
    kind = "PersistentVolumeClaim";
    metadata = {
      name = "state";
      namespace = name;
    };
    spec = {
      accessModes = [ "ReadWriteMany" ];
      storageClassName = storageClass;
      resources.requests.storage = claimSize;
    };
  };

  deployment = {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {
      inherit name labels;
      namespace = name;
      annotations."secret.reloader.stakater.com/reload" =
        "${secrets.gallery.name},${secrets.workers.name}";
    };
    spec = {
      replicas = 1;
      strategy.type = "Recreate";
      selector.matchLabels = labels;
      template = {
        metadata.labels = labels;
        spec = {
          enableServiceLinks = false;
          automountServiceAccountToken = false;
          terminationGracePeriodSeconds = 30;
          securityContext = {
            runAsNonRoot = true;
            runAsUser = uid;
            runAsGroup = uid;
            fsGroup = uid;
            fsGroupChangePolicy = "OnRootMismatch";
            seccompProfile.type = "RuntimeDefault";
          };
          initContainers = [
            {
              name = "prepare";
              inherit image;
              imagePullPolicy = "Never";
              command = [
                "/bin/sh"
                "-c"
                prepare
              ];
              securityContext = secure;
              resources.requests = {
                cpu = "5m";
                memory = "8Mi";
              };
              volumeMounts = [
                {
                  name = "secret";
                  mountPath = "/secret";
                  readOnly = true;
                }
                {
                  name = "ca";
                  mountPath = "/ca";
                  readOnly = true;
                }
                {
                  name = "work";
                  mountPath = "/work";
                }
              ];
            }
          ];
          containers = [
            {
              inherit name image;
              imagePullPolicy = "Never";
              args = [
                "--server"
                server
                "--key-file"
                keyFile
              ]
              ++ lib.concatMap (path: [
                "--declaration"
                path
              ]) declarationPaths
              ++ [
                "keep"
                "--serve"
                "--idle"
                "0"
                "--listen"
                "0.0.0.0:${toString port}"
              ]
              ++ lib.optionals describe [
                "--describe"
                state
              ]
              ++ lib.optionals renames [
                "--renames"
                state
              ]
              ++ lib.optional case "--case";
              env = [
                {
                  name = "HOME";
                  value = "/tmp";
                }
                {
                  name = "SSL_CERT_FILE";
                  value = trustFile;
                }
              ]
              ++ lib.optionals describe [
                {
                  name = "CLOUDFLARE_ACCOUNT_ID";
                  valueFrom.secretKeyRef = {
                    name = secrets.workers.name;
                    key = secrets.workers.accountField;
                  };
                }
                {
                  name = "WORKERS_AI_TOKEN";
                  valueFrom.secretKeyRef = {
                    name = secrets.workers.name;
                    key = secrets.workers.tokenField;
                  };
                }
              ];
              ports = [
                {
                  name = "http";
                  containerPort = port;
                }
              ];
              securityContext = secure;
              resources = { inherit requests; };
              volumeMounts = [
                {
                  name = "work";
                  mountPath = "/work";
                  readOnly = true;
                }
                {
                  name = "declaration";
                  mountPath = "/etc/cimx";
                  readOnly = true;
                }
                {
                  name = "state";
                  mountPath = state;
                  subPath = "cimx";
                }
                {
                  name = "tmp";
                  mountPath = "/tmp";
                }
              ];
            }
          ];
          volumes = [
            {
              name = "state";
              persistentVolumeClaim.claimName = "state";
            }
            {
              name = "declaration";
              configMap.name = "declaration";
            }
            {
              name = "secret";
              secret = {
                secretName = secrets.gallery.name;
                defaultMode = 288; # 0440: owner and group read; the pod's group is the file's group (fsGroup)
              };
            }
            {
              name = "ca";
              configMap = {
                name = "cluster-ca-bundle";
                items = [
                  {
                    key = "ca.crt";
                    path = "ca.crt";
                  }
                ];
              };
            }
            {
              name = "work";
              emptyDir.medium = "Memory";
            }
            {
              name = "tmp";
              emptyDir = { };
            }
          ];
        };
      };
    };
  };

  service = {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      inherit name;
      namespace = name;
    };
    spec = {
      selector = labels;
      ports = [
        {
          name = "http";
          inherit port;
          targetPort = port;
        }
      ];
    };
  };

  # The ONLY ingress policy of the helper: the wall of its category does not select it (the consumer's own_policy row), so what is not listed here is dropped. The Gallery's
  # server calls the helper from its workflows. Egress is not walled in this cluster; the helper reaches the Gallery and the describing endpoint's public name.
  policy = {
    apiVersion = "networking.k8s.io/v1";
    kind = "NetworkPolicy";
    metadata = {
      name = "callers";
      namespace = name;
    };
    spec = {
      podSelector.matchLabels = labels;
      policyTypes = [ "Ingress" ];
      ingress = [
        {
          from = [
            {
              namespaceSelector.matchLabels."kubernetes.io/metadata.name" = caller.namespace;
              podSelector.matchLabels.app = caller.app;
            }
          ];
          ports = [
            {
              protocol = "TCP";
              inherit port;
            }
          ];
        }
      ];
    };
  };

  externalSecret =
    { secret, data }:
    {
      apiVersion = "external-secrets.io/v1";
      kind = "ExternalSecret";
      metadata = {
        name = secret;
        namespace = name;
        annotations."argocd.argoproj.io/sync-options" = "SkipDryRunOnMissingResource=true";
      };
      spec = {
        refreshInterval = "24h";
        secretStoreRef = {
          kind = "ClusterSecretStore";
          name = "openbao";
        };
        target = {
          name = secret;
          creationPolicy = "Owner";
          template = {
            type = "Opaque";
            metadata.labels."scheduling.corbet.ch/class" = "anchored";
          };
        };
        data = map (field: {
          secretKey = field;
          remoteRef = {
            key = "${name}/${secret}";
            property = field;
          };
        }) data;
      };
    };

  kustomization = {
    apiVersion = "kustomize.config.k8s.io/v1beta1";
    kind = "Kustomization";
    resources = [
      "namespace.yaml"
      "pvc.yaml"
      "deployment.yaml"
      "service.yaml"
      "networkpolicy.yaml"
      "external-secrets.yaml"
    ];
    # the declaration, a copy of the file of the consumer's repository: the hash suffix of the generated name restarts the helper when it changes
    configMapGenerator = [
      {
        name = "declaration";
        namespace = name;
        files = declarations;
      }
      {
        name = "scheduling";
        namespace = name;
        literals = [ "slot=${slot}" ];
        options.disableNameSuffixHash = true;
      }
    ];
    components = [
      "../../components/cluster-ca-bundle"
      "../../components/class/anchored"
      "../../components/scheduling/anchored"
      "../../components/scheduling/slot-required"
      "../../components/externalsecret-protection"
    ];
  };
in
assert lib.assertMsg (
  builtins.match "[a-z0-9]+" name != null
) "keeperApp: name is lowercase letters and digits only (no hyphen)";
assert lib.assertMsg (
  builtins.isInt port && port > 1023 && port < 65536
) "keeperApp: port is an unprivileged port";
assert lib.assertMsg (
  builtins.match "[a-z]" slot != null
) "keeperApp: slot is one lowercase letter";
assert lib.assertMsg (
  !renames || describe
) "keeperApp: renames shares the describing state, so describe must be on too";
{
  files = {
    "kustomization.yaml" = [ kustomization ];
    "namespace.yaml" = [ namespaceObject ];
    "pvc.yaml" = [ claim ];
    "deployment.yaml" = [ deployment ];
    "service.yaml" = [ service ];
    "networkpolicy.yaml" = [ policy ];
    "external-secrets.yaml" = [
      (externalSecret {
        secret = secrets.gallery.name;
        data = [ secrets.gallery.field ];
      })
    ]
    ++ lib.optional describe (externalSecret {
      secret = secrets.workers.name;
      data = [
        secrets.workers.accountField
        secrets.workers.tokenField
      ];
    });
  };
  names = [
    "kustomization.yaml"
    "namespace.yaml"
    "pvc.yaml"
    "deployment.yaml"
    "service.yaml"
    "networkpolicy.yaml"
    "external-secrets.yaml"
  ];
}
