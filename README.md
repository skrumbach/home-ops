# home-ops

GitOps repository for a 3-node Talos Linux Kubernetes cluster, continuously reconciled by Flux v2.

![Talos](https://kromgo.sklab.dev/badges/talos_version) ![Kubernetes](https://kromgo.sklab.dev/badges/kubernetes_version) ![Flux](https://kromgo.sklab.dev/badges/flux_version) ![Nodes](https://kromgo.sklab.dev/badges/cluster_node_count) ![Pods](https://kromgo.sklab.dev/badges/cluster_pod_count) ![CPU](https://kromgo.sklab.dev/badges/cluster_cpu_usage) ![Memory](https://kromgo.sklab.dev/badges/cluster_memory_usage) ![Uptime](https://kromgo.sklab.dev/badges/cluster_uptime_days) ![Alerts](https://kromgo.sklab.dev/badges/cluster_alert_count)

**Documentation: <https://skrumbach.github.io/home-ops/>** (generated from the manifests on every merge; the app catalog, backups, exposure and runbooks are all there).

This is a live cluster, not an upstream template. There is no Makejinja render step, no `cluster.yaml` / `nodes.yaml`, and no `task init` / `task configure` / `task bootstrap:talos` workflow. Operator commands live in the files listed below.

## Stack

- **OS:** Talos Linux (3 control-plane nodes, all schedulable)
- **GitOps:** Flux v2
- **CNI:** Cilium (native routing, kube-proxy replacement, BGP advertising LoadBalancer IPs; L2 announcements disabled)
- **Storage:** Rook-Ceph (`ceph-block` RWO, `ceph-filesystem-rwx` RWX; default `ceph-filesystem` still broken - do not use for new claims) plus `openebs-hostpath` for local volumes
- **Secrets:** 1Password + External Secrets Operator. Bootstrap and Talos secrets are injected by `vals` from vault `Home-Lab`
- **Ingress:** Gateway API (`envoy-internal` / `envoy-external` in `network`) plus Cloudflare Tunnel
- **DNS:** External-DNS to Cloudflare (public) and the Unifi webhook (`network/unifi-dns`, internal)
- **Backup:** kopiur on every protected claim (ceph + r2), and the only engine since 2026-11-01, when the last three VolSync claims (`selfhosted/paperless-ngx{,-media}`, `syncthing-data`) were retired (issue #2202); the VolSync operator was removed the same day and its retired restic repositories are kept

## Operator docs

| Topic | File |
|---|---|
| Day-to-day commands, app layout, secrets, backups, agent-facing conventions and anti-patterns | [`AGENTS.md`](AGENTS.md) (`CLAUDE.md` is a symlink to it) |
| Talos templates, render/apply/upgrade | [`talos/AGENTS.md`](talos/AGENTS.md) |
| First-time / disaster-recovery bootstrap | [`bootstrap/AGENTS.md`](bootstrap/AGENTS.md) |
| Incident runbooks (restore, power-down/up, Ceph OSD, EMQX) | [`.agents/skills/incident-runbooks/`](.agents/skills/incident-runbooks/) |
| The documentation site: generator and theme | [`scripts/docs/`](scripts/docs/README.md), [`docs/`](docs/) |

## Layout

```
.
├── kubernetes/
│   ├── apps/           # Flux apps at apps/base/<ns> + overlay apps/main/<ns>
│   ├── clusters/main/  # Flux entry point (cluster-meta + cluster-apps)
│   └── components/     # Reusable Kustomize components
├── talos/              # minijinja machine config, node overlays, factory schematic
├── bootstrap/          # just bootstrap stages (nodes, k8s, base, apps)
├── .agents/skills/     # incident-runbooks skill (.claude/skills is a symlink)
├── .renovate/          # Renovate presets
├── .taskfiles/         # task recipes (flux, rook, network, actions-runner, docs)
├── docs/               # Hugo theme for the generated documentation site
├── scripts/            # CI guards (scripts/ci), add-app scaffold, docs generator, agent credentials, VolSync expiry ledger
├── terraform/          # gitignored clone of the private home-infra repo (OpenTofu: UniFi, TrueNAS)
└── .mise.toml          # workstation tool versions
```

## Workstation

```bash
mise trust
mise install
task setup-dev-env          # pre-commit hooks
mise exec -- pre-commit run --all-files  # local gate command
```

1Password auth for Talos render and bootstrap is `OP_SERVICE_ACCOUNT_TOKEN` in gitignored `.secrets.env` (see `.secrets.env.example`) or an interactive `op signin`. The token must be scoped to the `Home-Lab` vault. `kubeconfig` and `talos/talosconfig` are also gitignored.

## Common commands

```bash
# Flux
task reconcile
task flux:test:all               # unscoped; a namespace filter can hide a broken app

# Talos (node names, not IPs: talos-1|talos-2|talos-3)
just talos render-config talos-1
just talos apply-node talos-1 --dry-run
just talos apply-node talos-1
just talos upgrade-node talos-1
just talos upgrade-k8s <version>

# Bootstrap is DR / first-time only. Never run against a healthy cluster.
just bootstrap cluster
```

Do not pass the control-plane VIP `10.10.10.10` as a node target. Node addresses are `10.10.10.11/12/13`. See [`talos/AGENTS.md`](talos/AGENTS.md) and [`bootstrap/AGENTS.md`](bootstrap/AGENTS.md) for the full recipes and the DR warning.

## Adding an app

Prefer the scaffold over hand-copying a sibling:

```bash
scripts/add-app/generate-app.sh <namespace> <app> [--shape=app|family|crd-split|parameterized] [--secrets] [--dragonfly] [--dry-run]
```

Usage and limits: [`scripts/add-app/README.md`](scripts/add-app/README.md). After generating (or if scaffolding by hand):

1. Fill every `TODO` in the generated base manifests and overlay `kubernetes/apps/main/{namespace}/{app}.yaml` (the scaffold also appends the namespace `kustomization.yaml` `resources:` entry).
2. Secrets go in `externalsecret.yaml` against ClusterSecretStore `onepassword`. Never commit plaintext or SOPS files.
3. Optional backups are **not** scaffolded. A new app takes `components/kopiur` alone plus a chart-owned PVC with `retain: true` (the `components/kopiur/pvc` restore is fail-closed and a new claim has no snapshot), and moves to `components/kopiur/pvc` once it has snapshots (example: `downloads/sonarr.yaml`). Always `dependsOn: kopiur-repository` in namespace `system`, plus measured `KOPIUR_*` keys. VolSync and `components/volsync` were removed on 2026-11-01 (issue #2202). Owner: `kubernetes/components/kopiur/README.md`.
4. Validate with `mise exec -- task flux:test:all`.

Flux reconciles from Git. After a merge, `task reconcile` forces a sync.

## Renovate

Renovate opens PRs for container images, Helm charts, GitHub Actions, and mise tools. Config is [`.renovaterc.json5`](.renovaterc.json5). Live writes come from the in-cluster renovate-operator (mogenius); the GitHub Actions workflow is retained with its schedule disabled as rollback - see [`kubernetes/apps/base/renovate/README.md`](kubernetes/apps/base/renovate/README.md).
