# Rebuilding the cluster from scratch

Replaces every VM and starts with an empty etcd. Argo CD brings the workloads
back from git, and the volumes reattach to the data already on the UNAS. The
first use is the move from nine 4 GiB VMs to five.

Expect a few hours of downtime. Repos are side by side in one folder:
`homelab-talos`, `homelab-automation`, `homelab-k8s`.

## Why the data survives

| Data | Where it lives | How it comes back | If that fails |
|------|----------------|-------------------|---------------|
| App volumes (`nfs-csi`, `nfs-collab`) | UNAS | Folder name is `namespaces/<namespace>/<claim>` and the reclaim policy is Retain, so a new claim with the same name gets the same folder | Kopia copy in GCS (`k8s_collab` only) |
| Postgres | UNAS, `nfs-csi` | Same | `postgres-backup` dump in GCS |
| Documents, scans, etcd snapshots | UNAS, static PVs in git | Same path | Kopia copy in GCS (not scans) |
| Cluster objects | git | Argo CD | etcd snapshot |
| Secrets | 1Password | Connect operator | n/a |
| Whole old cluster | Proxmox backups on the UNAS | n/a | Restore the VMs, see [Rollback](#rollback) |

Tested on 2026-12-28: a throwaway Postgres on `nfs-csi` lost its pod, claim and
PV, all three were created again, and the data was there.

The Terraform module was tested the same day with a throwaway VM on pve3: it
booted into maintenance mode at its assigned IP.

The cluster keeps its Talos secrets (1Password `talos secrets`). An old etcd
snapshot can only be used with the encryption key in that file.

## 1. Before the outage

- [ ] The PRs for the new layout are merged in all repos.
- [ ] `terraform plan` in `homelab-automation/terraform/platforms/proxmox` shows only creations.
- [ ] `talosctl`, `kubectl`, `kustomize`, `helm`, `yq` and `op` work. `op vault list` shows Homelab.
- [ ] No Kopia, Postgres or Proxmox backup is failing.

Record what "restored" has to match:

```bash
mkdir -p ~/rebuild && cd ~/rebuild
kubectl get pv,pvc -A -o yaml > volumes.yaml
kubectl get applications -n argocd > apps.txt
kubectl -n qp-postgres exec postgres-0 -- sh -c \
  'psql -U "$POSTGRES_USER" -d dagster -Atc "select count(*) from runs"' > pg-runs.txt
kubectl -n backup exec deploy/backup-primary -c server -- kopia repository status > kopia.txt
```

## 2. Freeze and back up

Stop Argo CD first, or it undoes the next steps. Then stop everything that
writes, except Postgres and Kopia:

```bash
kubectl -n argocd scale sts/argo-cd-argocd-application-controller --replicas=0
kubectl -n argocd scale deploy/argo-cd-argocd-applicationset-controller --replicas=0
for t in qp-dagster/qp-dagster-daemon qp-dagster/qp-dagster-webserver \
  qp-dagster/qp-dagster-user-quant-orchestration qp-data/ingestion-api \
  qp-console/console semaphore/semaphore sftp/sftp; do
  kubectl -n "${t%/*}" scale "deploy/${t#*/}" --replicas=0
done
```

Final backups. Each one has to succeed before the next step:

```bash
kubectl -n qp-postgres create job --from=cronjob/postgres-backup postgres-backup-final
kubectl -n qp-postgres wait job/postgres-backup-final --for=condition=Complete --timeout=15m
kubectl -n etcd-backup create job --from=cronjob/etcd-snapshot etcd-snapshot-final
kubectl -n etcd-backup wait job/etcd-snapshot-final --for=condition=Complete --timeout=15m
kubectl -n backup exec deploy/backup-primary -c server -- kopia snapshot create --all
kubectl -n backup exec deploy/backup-primary -c server -- kopia snapshot list --all
```

Point `talos.bruner.lab` at `192.168.10.20` only (UniFi, local DNS records). Do
it now if you use the UniFi MCP server: it runs in this cluster and goes down
with it. Nothing answers on that address until step 4 is done, so the last
`kubectl` commands need a control plane's own address:

```bash
kubectl config set-cluster homelab --server=https://192.168.10.21:6443
```

Stop Postgres and Kopia cleanly, then shut the VMs down, workers first:

```bash
kubectl -n qp-postgres scale sts/postgres --replicas=0
kubectl -n qp-postgres wait pod/postgres-0 --for=delete --timeout=2m
kubectl -n backup scale deploy/backup-primary --replicas=0
```

On each Proxmox host, `qm shutdown <vmid>` for the workers, then for the control
plane. When `qm list` shows them all stopped, back them up. `--protected 1`
keeps the backup out of the nightly pruning:

```bash
vzdump --all 1 --storage unas-nfs --mode stop --compress zstd --protected 1 \
  --notes-template 'pre-rebuild {{guestname}}'
```

**Stop here unless every guest has a finished, protected backup.** Check with
`pvesm list unas-nfs` and the `TASK OK` line in each log. pve3 is the slowest.

## 3. Replace the VMs

This is the first step that deletes anything. On each host, for each old VM ID
(100, 102, 103, 201, 202, 203, 211, 212, 213):

```bash
qm destroy <vmid> --purge 1
```

`pct destroy 1001 --purge 1` on pve3 removes the PXE container. Then check that
`pvesm status` shows `local-lvm` nearly empty, and create the new VMs:

```bash
cd homelab-automation/terraform/platforms/proxmox   # README.md has the credentials
terraform apply
```

Each VM boots into maintenance mode at its final address. If one never answers on
port 50000, look at its console: on 2026-12-29 control-02 froze in early kernel
boot, and `qm reset` fixed it.

Set the start order, which Terraform leaves to Ansible (control planes first):

```bash
for h in 11 12 13; do ssh root@192.168.10.$h '
  for id in 121 122 123; do qm status $id >/dev/null 2>&1 && qm set $id --startup order=1,up=60; done
  for id in 131 132; do qm status $id >/dev/null 2>&1 && qm set $id --startup order=2; done'; done
```

## 4. Bring up Talos and Kubernetes

Fetch the existing secrets first. `generate-config.sh` creates new ones, without
asking, when the file is missing.

```bash
cd homelab-talos
rm -f config/talosconfig
op document get "talos secrets" --vault Homelab --out-file config/secrets.yaml
while read -r name ip; do
  ./scripts/generate-config.sh -n "$name"
  ./scripts/apply-config.sh -b -e "$ip" -n "$name"
done <<EOF
control-01 192.168.10.21
control-02 192.168.10.22
control-03 192.168.10.23
worker-01 192.168.10.31
worker-02 192.168.10.32
EOF
```

Bootstrap etcd **once, on control-01 only**, when the node asks for it:

```bash
./scripts/bootstrap-kubernetes.sh -e 192.168.10.21
talosctl --talosconfig config/talosconfig -n 192.168.10.21 -e 192.168.10.21 health
ping -c1 192.168.10.20
./scripts/download-config.sh -e 192.168.10.21
export KUBECONFIG="$PWD/config/kubeconfig"
kubectl get nodes -o wide
kubectl cordon control-03     # Atom host: etcd member only
(cd resources && ./install.sh)
```

`talosctl health` fails with "CSR is not approved" until `install.sh` has run.
That is expected; carry on when all five nodes are Ready. Don't run
`talosctl etcd members` before the bootstrap: it hangs.

## 5. Bring back the workloads

`bootstrap.sh` creates the two 1Password secrets, installs Argo CD and hands
over to it:

```bash
../homelab-k8s/bootstrap/bootstrap.sh
kubectl get applications -n argocd -w
```

This needs [homelab-k8s #50](https://github.com/colinbruner/homelab-k8s/pull/50).
Without it the CRDs for 1Password and Envoy Gateway are missing and nothing syncs.

## 6. Check the data

- [ ] Every app matches `apps.txt`: Synced and Healthy, or no worse than before.
- [ ] Every claim is Bound, and each PV has the same share and `subdir` as in `volumes.yaml`.
- [ ] The Postgres run count matches `pg-runs.txt`. **An empty database means the
      volume did not reattach:** Postgres starts a new one without complaining.
      Scale it to 0 and look at the PV before anything writes to it.
- [ ] `kopia repository status` shows the same repository ID as `kopia.txt`.
- [ ] Semaphore shows its old projects and task history.
- [ ] A manual `etcd-snapshot` job completes.
- [ ] Chronos has fresh pings from the three storage canaries.
- [ ] `argocd`, `semaphore`, `dashboard` and the MCP servers answer through Cloudflare.
- [ ] Kubernetes API still answers on `192.168.10.20` with one control plane shut down.

## 7. Afterwards

- Save the new `config/talosconfig` and `config/kubeconfig` to 1Password, install
  them locally, and delete `config/secrets.yaml` from the Mac.
- Keep the protected Proxmox backups for 14 days, then remove them.
- Drop `worker-03` from `proxmox_vm_parked` and retire the PXE role and
  `ops/provision-worker.yml` in homelab-automation.

## Rollback

Possible at any point after step 2, for as long as the protected backups exist.

1. `terraform destroy` the new VMs. Old and new must never run together: they
   share IP addresses and Postgres's data folder.
2. On each host, `qmrestore <backup file> <old vmid> --storage local-lvm`.
3. Put the three `talos.bruner.lab` records back (.21, .22, .23) in the
   UniFi app; the MCP server is down.
4. Start the control planes, then the workers.
5. Scale Argo CD's two controllers back to 1. Argo CD restores the other replica counts.

Anything the new cluster wrote to the UNAS stays, because both clusters use the
same folders.
