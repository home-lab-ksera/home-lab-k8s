#!/bin/bash
# Phase 2: 名前に k8s を含む VM・イメージ・Terraform の状態を消し、Terraform で VM と kubeadm クラスタを作り直す。
# Terraform が VM の作成から kubeadm init / join と Flannel の導入までを行う。上書きしたい変数は terraform.tfvars に書く。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/../scripts/common.sh"

log_status "=== 既存の k8s VM を削除 ==="
for vm in $(sudo -n virsh list --all --name); do
    if [[ "$vm" == *k8s* ]]; then
        sudo -n virsh destroy "$vm" 2>/dev/null || true
        sudo -n virsh undefine "$vm" --remove-all-storage 2>/dev/null || true
    fi
done
sudo -n rm -f /etc/libvirt/qemu/k8s-*.xml /var/lib/libvirt/images/k8s-* /var/lib/libvirt/images/*-init-*.iso \
    /var/lib/libvirt/images/ubuntu-base-*.img /var/lib/libvirt/boot/k8s-*
rm -rf .terraform/ terraform.tfstate* tfplan

log_status "libvirt のストレージプールとネットワークを準備中..."
sudo -n sed -i 's/^user = .*/user = "libvirt-qemu"/; s/^group = .*/group = "kvm"/' /etc/libvirt/qemu.conf
sudo -n virsh pool-destroy default 2>/dev/null || true
sudo -n virsh pool-undefine default 2>/dev/null || true
pool_xml="$(mktemp)"
trap 'rm -f "$pool_xml"' EXIT
cat >"$pool_xml" <<'POOL'
<pool type='dir'>
  <name>default</name>
  <target>
    <path>/var/lib/libvirt/images</path>
    <permissions>
      <mode>0755</mode>
      <owner>64055</owner>
      <group>108</group>
    </permissions>
  </target>
</pool>
POOL
sudo -n virsh pool-define "$pool_xml"
sudo -n virsh pool-start default
sudo -n virsh pool-autostart default
sudo -n chown -R libvirt-qemu:kvm /var/lib/libvirt/images/
sudo -n chmod 755 /var/lib/libvirt/images/
sudo -n systemctl restart virtlogd libvirtd
if ! sudo -n virsh net-list | grep -q "default.*active"; then
    sudo -n virsh net-start default
    sudo -n virsh net-autostart default
fi

if [[ ! -f ~/.ssh/id_rsa ]]; then
    log_status "SSH 鍵を生成中..."
    ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa -N ""
fi
TF_VAR_ssh_public_key="$(<~/.ssh/id_rsa.pub)"
export TF_VAR_ssh_public_key

log_status "=== Terraform で VM と kubeadm クラスタを構築 ==="
terraform init
terraform plan -out=tfplan
terraform apply tfplan

sudo -n virsh list --all
cp_kubectl get nodes -o wide
log_success "=== Phase 2 完了。次は make bootstrap です ==="
