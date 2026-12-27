# Upgrading

## Kubernetes

### Before Upgrading

Review the the [official documentation][official-k8s]:

### Upgrading

```bash
# See diff of changes, no real changes made.. dryrun
talosctl --nodes control-01 upgrade-k8s --to 1.36.2 --dry-run

# Automated upgrade of control & workers to 1.36.2
talosctl --nodes control-01 upgrade-k8s --to 1.36.2
```

## Talos

### Before Upgrading

Review the the [official documentation][official-talos]:

> For example, if upgrading from Talos 1.0 to Talos 1.2.4, the recommended upgrade path would be:
>
> - upgrade from 1.0 to latest patch of 1.0 - to v1.0.6
> - upgrade from v1.0.6 to latest patch of 1.1 - to v1.1.2
> - upgrade from v1.1.2 to v1.2.4

### Installer image (Image Factory)

Nodes boot from the Image Factory `nocloud` installer for schematic
`TALOS_SCHEMATIC_ID` in `scripts/lib/consts.sh`. The schematic holds one official
extension, `siderolabs/qemu-guest-agent`:

```yaml
customization:
  systemExtensions:
    officialExtensions:
      - siderolabs/qemu-guest-agent
```

To change extensions, POST the new schematic to the factory and update the ID:

```bash
curl -sX POST --data-binary @schematic.yaml https://factory.talos.dev/schematics
```

The plain `ghcr.io/siderolabs/installer` image is not published for 1.14+, and
using it would remove the extension. From 1.14 on, `talosctl upgrade` without
`--image` reuses the schematic the node already runs.

### Proxmox: guest agent (one-time per VM)

With the extension installed, `ext-qemu-guest-agent` waits for the virtio serial
port. Until the VM has `agent: enabled=1` **and** has been cold-restarted, the
node stays in the `booting` stage (it still serves workloads). A reboot from
inside Talos is not enough, because Proxmox only adds the port at VM start:

```bash
qm set <vmid> --agent enabled=1
qm shutdown <vmid> --timeout 300 && qm start <vmid>
qm agent <vmid> ping
```

The cold restart also applies pending disk options such as `discard=on,ssd=1`.
All active VMs got this during the 2026-12-26 upgrade to v1.15.0. worker-03
(VM 203, parked) is still on v1.13.5 without the extension; give it the same
treatment, and upgrade it, before it rejoins.

### Getting Ready

1. Take an etcd snapshot (the `etcd-backup` CronJob in homelab-k8s, or
   `talosctl -n 192.168.10.21 etcd snapshot <file>`).
2. Follow the upgrade path one minor at a time, landing on the latest patch.
3. Run the script on CONTROL nodes first, one at a time, and check
   `talosctl etcd status` before the next one.
4. Run the script on WORKER nodes last, one at a time.
5. Upgrades do not change the stored machine config, so a node keeps its
   v1alpha1 config across upgrades. `scripts/generate-config.sh` pins the
   generated config to `TALOS_CONFIG_CONTRACT` (v1.13) for the same reason.

### Running the Upgrade

`-v` defaults to `DEFAULT_TALOS_VERSION`.

```bash
# Control Node
❯ ./scripts/upgrade-talos.sh -t control -n 192.168.10.21 -v v1.15.0
Upgrading control node 192.168.10.21 to v1.15.0. Will run the following command:
talosctl upgrade --nodes 192.168.10.21 --image factory.talos.dev/nocloud-installer/<schematic>:v1.15.0 --wait --debug
Continue? [y/N] y

# Worker Node
❯ ./scripts/upgrade-talos.sh -t worker -n 192.168.10.31 -v v1.15.0
```

If `--wait` never returns, the VM is probably missing the guest agent (see
above): the node is upgraded, but it doesn't reach `running` until the cold restart.
Use `-w` and check `talosctl -n <ip> get machinestatus`.

### History

| Date       | From    | To      | Path                         |
|------------|---------|---------|------------------------------|
| 2026-06-27 | v1.12.4 | v1.13.5 | direct                       |
| 2026-12-26 | v1.13.5 | v1.15.0 | v1.13.14 → v1.14.9 → v1.15.0 |

[official-talos]: https://www.talos.dev/v1.15/talos-guides/upgrading-talos/
[official-k8s]: https://www.talos.dev/v1.13/kubernetes-guides/upgrading-kubernetes/
