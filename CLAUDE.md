# CLAUDE.md — Talos Homelab Cluster

## Project Purpose

This repository manages a **Talos Linux Kubernetes cluster** running on Proxmox VMs. It covers the full lifecycle: config generation, node provisioning, bootstrapping, and upgrades. Configuration uses hand-authored static YAML patches stacked by `talosctl gen config`, making it straightforward to add or reconfigure nodes.

---

## Cluster Topology

| Role          | Hostname    | IP            | Proxmox host (VM id) | Status |
|---------------|-------------|---------------|----------------------|--------|
| Control Plane | control-01  | 192.168.10.21 | pve1 | Active (still also holds legacy .20, see TODO) |
| Control Plane | control-02  | 192.168.10.22 | pve2 | Active |
| Control Plane | control-03  | 192.168.10.23 | pve3 | Cordoned on purpose: etcd member only, no workloads |
| Worker        | worker-01   | 192.168.10.31 | pve1 | Active |
| Worker        | worker-02   | 192.168.10.32 | pve2 | Active |
| Worker        | worker-03   | 192.168.10.33 | pve3 (VM 203) | **Parked**: VM stopped, node NotReady + cordoned |
| Worker        | worker-04   | 192.168.10.34 | pve2 | Active |
| Worker        | worker-05   | 192.168.10.35 | pve1 | Active |
| Worker        | worker-06   | 192.168.10.36 | pve1 | Active |

All VMs are 2 vCPU / 4 GiB. Each node patch sets `machine.nodeLabels`
`topology.kubernetes.io/zone=<pve host>` (pve1, pve2, pve3) and
`topology.kubernetes.io/region=Homelab`, so topology spread constraints can
spread replicas across physical hosts. If a VM moves to another host, update its
zone label in the same change. (Before 2026-12-27 these labels were set by hand
with `kubectl label`, and every worker wrongly carried pve1's IP as its zone.)

**Why worker-03 is parked and control-03 is cordoned:** pve3 is an Atom E3930
with 8 GB RAM. With control-03 running it is already at about 6.9 of 7.6 GiB
used and swapping. Starting worker-03 (another 4 GiB) would overcommit the
host. Keep worker-03's patch file so it can be rebuilt, but expect it to stay
down until pve3 has more memory or worker-03 moves to another host. Most
tooling should skip it (see `.claude/skills/talos-worker-upgrade.md`).

**Network:** 192.168.10.0/24, Gateway: 192.168.10.1, DNS: 192.168.10.1 / 9.9.9.9
**Pod CIDR:** 10.244.0.0/16 | **Service CIDR:** 10.96.0.0/12
**Cluster endpoint:** `talos.bruner.lab` (DNS A record pointing to all 3 control plane IPs)

---

## Repository Structure

```text
.
├── config/          # Generated Talos machine configs and TLS certs (gitignored secrets)
├── docs/            # Guides: bootstrap, config, patching, upgrading
├── patches/         # Hand-authored Talos config source (common + per-node + firewall)
├── resources/       # Post-bootstrap Kubernetes manifests (metrics-server, cert-approver)
└── scripts/         # Lifecycle automation scripts
```

---

## Key Scripts

All scripts live in `./scripts/` and source `./scripts/lib/consts.sh` for shared defaults.

| Script                       | Purpose                                                        |
|------------------------------|----------------------------------------------------------------|
| `generate-config.sh`         | Stacks static patches and generates machine configs via `talosctl gen config` |
| `apply-config.sh`            | Applies machine configs to nodes via `talosctl`                |
| `bootstrap-kubernetes.sh`    | One-time Kubernetes bootstrap on the first control plane node  |
| `download-config.sh`         | Fetches `kubeconfig` from the control plane                    |
| `upgrade-talos.sh`           | Upgrades Talos OS on a single node; prompts for confirmation   |
| `upgrade-kubernetes.sh`      | Upgrades Kubernetes cluster-wide via `talosctl upgrade-k8s`    |
| `regenerate-talosconfig.sh`  | Regenerates `config/talosconfig` and installs to `~/.talos/config` |

### upgrade-talos.sh Usage

```bash
./scripts/upgrade-talos.sh -t <control|worker> -n <node-ip> [-v <version>]
# Example (-v defaults to DEFAULT_TALOS_VERSION in scripts/lib/consts.sh):
./scripts/upgrade-talos.sh -t worker -n 192.168.10.31 -v v1.15.0
```

The script prints the `talosctl upgrade` command and prompts `Continue? [y/N]` before executing. It uses `--wait --debug` unless `-w` is given. The installer is the Image Factory `nocloud-installer` for `TALOS_SCHEMATIC_ID`, which adds qemu-guest-agent. Each Proxmox VM needs `agent: enabled=1` and one cold restart (see docs/upgrading.md); otherwise the node never leaves the `booting` stage and `--wait` hangs.

`generate-config.sh` pins `talosctl gen config --talos-version` to `TALOS_CONFIG_CONTRACT` (v1.13). Newer talosctl otherwise emits multi-document configs that conflict with our v1alpha1 patches.

---

## Bootstrap Workflow (in order)

```bash
./scripts/generate-config.sh   # 1. Generate patches and machine configs
./scripts/apply-config.sh      # 2. Apply configs (nodes must be in Maintenance mode)
./scripts/bootstrap-kubernetes.sh  # 3. Bootstrap k8s (once, on control-01)
./scripts/download-config.sh   # 4. Fetch kubeconfig
```

Post-bootstrap, install additional resources:

```bash
./resources/install.sh         # Installs metrics-server and kubelet-cert-approver
```

---

## Configuration System

### Static Patches → Machine Config

Config is built from hand-authored static YAML patches stacked by `talosctl gen config`:

- `patches/common-control.yaml` — shared config for all control plane nodes
- `patches/common-worker.yaml` — shared config for all worker nodes
- `patches/firewall.yaml` — firewall rules applied to all nodes
- `patches/nodes/<node>.yaml` — tiny per-node file (address, hostname; certSANs for control)

`config/` holds the generated machine configs (gitignored). There is no templating layer or schema — just plain YAML files and `talosctl`.

### Adding a New Node

1. Copy an existing `patches/nodes/<name>.yaml` of the same type and edit its address/hostname (and certSANs IP for control plane nodes)
2. Run `./scripts/generate-config.sh -n <name>`
3. Boot the VM in Talos Maintenance mode
4. Run `./scripts/apply-config.sh`

---

## Upgrading Talos OS

Upgrades are done **one node at a time** using `upgrade-talos.sh`. Always upgrade control plane nodes before workers (matches `docs/upgrading.md` and the `talos-worker-upgrade` skill). See `docs/upgrading.md` for full details.

```bash
# Upgrade a single worker
./scripts/upgrade-talos.sh -t worker -n 192.168.10.31 -v v1.9.4
```

For sequential upgrades across all workers, use the **Talos Worker Upgrade** skill (`.claude/skills/talos-worker-upgrade.md`).

---

## Tools Required

- `talosctl` — Talos OS control CLI
- `kubectl` — Kubernetes client
- `kustomize` — Kubernetes resource bundling

---

## Secrets and Credentials

- `config/secrets.yaml` — Talos cluster secrets (tokens, CA certs). **Do not commit.**
- `config/talosconfig` — Talos client config. **Do not commit.**
- `config/kubeconfig` — Kubernetes client config. **Do not commit.**
- Credentials are backed up in **1Password** (see `README.md` for regeneration steps).

---

## Conventions

- **Line endings:** Always use LF (`\n`), never CRLF (`\r\n`). This is a macOS development environment.
- Node hostnames follow `{control,worker}-{01..09}` (zero-padded)
- IPs: control plane starts at `.21`, workers start at `.31`
- Config patches in `patches/` are hand-authored source; edit them directly. `config/` is generated output.
- Static IPs on all nodes — no DHCP
- All nodes share the same DNS, NTP, and gateway config
