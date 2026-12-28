#!/bin/bash
# Phase 2: 名前に k8s を含む VM・イメージ・Terraform の状態を消し、Terraform で Talos の VM を作り直して
# クラスタを初期化する（bootstrap と Cilium の導入は talos-bootstrap.sh）。上書きしたい変数は terraform.tfvars に書く。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
TALOS_DIR="$SCRIPT_DIR/.talos"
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
    /var/lib/libvirt/images/talos-base-*.qcow2 /var/lib/libvirt/boot/k8s-*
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

talos_version="$(read_talos_version)"
kubernetes_version="$(read_kubernetes_version)"
talos_schematic_id="$(tr -d '[:space:]' < "$SCRIPT_DIR/talos/schematic-id.txt")"
harbor_pull_username="$(get_config harbor pull_username)"
harbor_pull_password="$(get_config harbor pull_password)"
if [[ -z "$harbor_pull_username" || -z "$harbor_pull_password" ]]; then
    log_error "Harbor の pull 用認証情報がありません。automation/settings.toml の [harbor] pull_username / pull_password（または環境変数 HARBOR_PULL_USERNAME / HARBOR_PULL_PASSWORD）を設定します（ESC の harbor-pull-username / harbor-pull-password）"
    exit 1
fi
talosctl_bin="$(command -v talosctl || true)"
if [[ -z "$talosctl_bin" ]] || ! "$talosctl_bin" version --client --short 2>/dev/null | grep -q "$talos_version"; then
    log_status "talosctl ${talos_version} を取得中..."
    mkdir -p "$TALOS_DIR/bin"
    curl -fsSL -o "$TALOS_DIR/bin/talosctl" \
        "https://github.com/siderolabs/talos/releases/download/${talos_version}/talosctl-linux-amd64"
    chmod 0755 "$TALOS_DIR/bin/talosctl"
    talosctl_bin="$TALOS_DIR/bin/talosctl"
fi

log_status "Terraform を初期化中..."
terraform init

# ノード名は worker ごとに machine config の HostnameConfig へ入れる（meta-data の hostname は既定の自動名に負けることがある）。
worker_names="$(echo 'jsonencode(keys(var.workers))' | terraform console | jq -r 'fromjson | .[]')"

log_status "Talos machine config を生成中（${talos_version} / Kubernetes ${kubernetes_version}）..."
mkdir -p "$TALOS_DIR"
rm -f "$TALOS_DIR"/controlplane*.yaml "$TALOS_DIR"/worker*.yaml "$TALOS_DIR"/hostname-*.yaml "$TALOS_DIR"/harbor-auth.yaml "$TALOS_DIR/talosconfig"
# Harbor の署名検証は Talos が pull 時に Harbor へ接続するため、pull 用 robot の認証情報を machine config に入れる。
jq -n --arg u "$harbor_pull_username" --arg p "$harbor_pull_password" \
    '{apiVersion: "v1alpha1", kind: "RegistryAuthConfig", name: "harbor.internal.qroksera.com", username: $u, password: $p}' \
    > "$TALOS_DIR/harbor-auth.yaml"
"$talosctl_bin" gen config homelab "https://$(control_plane_ip):6443" \
    --kubernetes-version "${kubernetes_version#v}" \
    --talos-version "$talos_version" \
    --with-docs=false --with-examples=false --with-cluster-discovery=false \
    --install-disk /dev/vda \
    --install-image "factory.talos.dev/nocloud-installer/${talos_schematic_id}:${talos_version}" \
    --config-patch "@$SCRIPT_DIR/talos/patches/common.yaml" \
    --config-patch-control-plane "@$SCRIPT_DIR/talos/patches/controlplane.yaml" \
    --config-patch "@$TALOS_DIR/harbor-auth.yaml" \
    --output-types controlplane,worker,talosconfig \
    -o "$TALOS_DIR"
mv "$TALOS_DIR/controlplane.yaml" "$TALOS_DIR/controlplane-k8s-control-plane.yaml"
while IFS= read -r worker_name; do
    [[ -n "$worker_name" ]] || continue
    cat >"$TALOS_DIR/hostname-${worker_name}.yaml" <<EOF
apiVersion: v1alpha1
kind: HostnameConfig
hostname: ${worker_name}
auto: off
EOF
    "$talosctl_bin" machineconfig patch "$TALOS_DIR/worker.yaml" \
        --patch @"$TALOS_DIR/hostname-${worker_name}.yaml" -o "$TALOS_DIR/worker-${worker_name}.yaml"
done <<<"$worker_names"

log_status "=== Terraform で Talos の VM を構築 ==="
terraform plan -out=tfplan
terraform apply tfplan

TALOSCTL="$talosctl_bin" bash "$SCRIPT_DIR/talos-bootstrap.sh"

sudo -n virsh list --all
cp_kubectl get nodes -o wide
log_success "=== Phase 2 完了。次は make bootstrap です ==="
