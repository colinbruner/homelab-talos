#!/bin/bash
# shellcheck disable=SC2034  # sourced library; variables are consumed by scripts that source it

###
# Files
###
OUTPUT_DIR="${SCRIPTPATH}/../config"
WORKER_OUTPUT_DIR="${SCRIPTPATH}/../config/workers"

PATCHES_DIR="${SCRIPTPATH}/../patches"
NODES_DIR="${PATCHES_DIR}/nodes"

SECRETS_FILE="${OUTPUT_DIR}/secrets.yaml"
FIREWALL_TEMPLATE="${PATCHES_DIR}/firewall.yaml"
TALOSCONFIG_FILE="${OUTPUT_DIR}/talosconfig"
KUBECONFIG_FILE="${OUTPUT_DIR}/kubeconfig"

###
# Defaults
###
# These are cluster defaults when not provided.
DEFAULT_CLUSTER_NAME="homelab"
DEFAULT_CLUSTER_ENDPOINT="talos.bruner.lab"
# Endpoints written to talosconfig: the control planes themselves, not the API VIP
# behind talos.bruner.lab. The VIP needs a healthy etcd, and talosctl has to work
# when etcd doesn't.
TALOS_ENDPOINTS=(192.168.10.21 192.168.10.22 192.168.10.23)
# Single control-plane node used to orchestrate cluster-wide operations such as
# `talosctl upgrade-k8s`. Must be ONE node, and not the VIP.
# control-01 is the cluster's first control node.
DEFAULT_CONTROL_NODE="192.168.10.21"
DEFAULT_KUBERNETES_VERSION="1.36.2"
# Talos OS version — single source of truth for upgrade-talos.sh defaults and CI.
DEFAULT_TALOS_VERSION="v1.15.0"
# Config contract passed to `talosctl gen config --talos-version`. talosctl 1.14+
# otherwise emits the new multi-document config (KubeClusterConfig, KubeletConfig,
# ResolverConfig, ...), which conflicts with the v1alpha1 fields our patches set and
# fails `talosctl validate`. Remove once patches/ is migrated to the new documents.
TALOS_CONFIG_CONTRACT="v1.13"
# Image Factory schematic used for installer images (nocloud platform).
# Contents: official extension siderolabs/qemu-guest-agent only. See docs/upgrading.md.
TALOS_SCHEMATIC_ID="ce4c980550dd2ab1b17bbf2b08801c7eb59418eafe8f279833297925d67c7515"
TALOS_INSTALLER_IMAGE="factory.talos.dev/nocloud-installer/${TALOS_SCHEMATIC_ID}"
