#!/bin/bash
# Phase 1 のあとに、ホストの準備（パッケージ、サービス、グループ、仮想化、ストレージ、NFS、libvirt のネットワーク）を確かめる。
# 何も変更しない。1 つでも欠けていれば 1 で終わる。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/../scripts/common.sh"

MOUNT_BASE="/mnt/k8s-storage"
failed=0

check() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "✓ $description"
    else
        echo "✗ $description"
        failed=1
    fi
}

log_status "=== Phase 1 Setup Verification ==="
for command in qemu-system-x86_64 virsh terraform docker kubectl talosctl genisoimage xsltproc; do
    check "command: $command" command -v "$command"
done
check "KVM support" kvm-ok
for service in libvirtd docker nfs-kernel-server; do
    check "service: $service" systemctl is-active --quiet "$service"
done
for group in libvirt kvm docker; do
    check "group: $group" grep -qw "$group" <<<"$(id -nG)"
done
check "storage mounted: $MOUNT_BASE" mountpoint -q "$MOUNT_BASE"
check "NFS export config: $MOUNT_BASE/nfs-share" grep -q "$MOUNT_BASE/nfs-share" /etc/exports
check "libvirt network: default (active)" bash -c "virsh net-list | grep -q 'default.*active'"
check "reboot timer enabled: k8s-auto-reboot.timer" systemctl is-enabled --quiet k8s-auto-reboot.timer
check "reboot timer active: k8s-auto-reboot.timer" systemctl is-active --quiet k8s-auto-reboot.timer

if [[ "$failed" -ne 0 ]]; then
    log_error "欠けているものがあります。上の ✗ を直してから make phase2 に進みます"
    exit 1
fi
log_success "ホストの準備ができています。次は make phase2 です"
