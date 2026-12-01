#!/bin/bash
# Phase 1: Ubuntu 24.04 のホストに、VM と Kubernetes の構築に要るものを入れる。
#   QEMU/KVM と libvirt、Terraform（VM の構築）、Docker（検証の toolchain）、kubectl（kubernetes-version.txt の minor）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/../scripts/common.sh"
# shellcheck source=automation/scripts/upgrade/kubernetes-version.sh
source "$SCRIPT_DIR/../scripts/upgrade/kubernetes-version.sh"

if [[ $EUID -eq 0 ]]; then
    log_error "root ではなく、sudo できる一般ユーザーで実行します"
    exit 1
fi
kubernetes_channel="v$(kubernetes_minor "$(read_kubernetes_version)")"
codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"

log_status "パッケージを更新中..."
sudo apt-get update
sudo apt-get upgrade -y

# genisoimage: libvirt provider が cloud-init の ISO を作るのに mkisofs を使う
# xsltproc: libvirt provider が domain の xml.xslt（libvirt-domain.xsl）を適用するのに使う
log_status "QEMU/KVM、libvirt と基本ツールを導入中..."
sudo apt-get install -y \
    qemu-kvm libvirt-daemon-system libvirt-clients bridge-utils virtinst cpu-checker genisoimage xsltproc \
    git curl wget unzip jq ca-certificates gnupg

# add_apt_repo <名前> <鍵の URL> <deb 行の残り>。鍵は毎回取り直し、同じ名前の .list は置き換える。
add_apt_repo() {
    local name="$1" key_url="$2" source="$3"
    sudo install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "$key_url" | sudo gpg --dearmor --yes -o "/etc/apt/keyrings/${name}.gpg"
    echo "deb [signed-by=/etc/apt/keyrings/${name}.gpg] ${source}" | sudo tee "/etc/apt/sources.list.d/${name}.list" >/dev/null
}

log_status "Terraform、Docker、kubectl（${kubernetes_channel}）の APT を登録中..."
add_apt_repo hashicorp https://apt.releases.hashicorp.com/gpg "https://apt.releases.hashicorp.com ${codename} main"
add_apt_repo docker https://download.docker.com/linux/ubuntu/gpg \
    "https://download.docker.com/linux/ubuntu ${codename} stable"
add_apt_repo kubernetes "https://pkgs.k8s.io/core:/stable:/${kubernetes_channel}/deb/Release.key" \
    "https://pkgs.k8s.io/core:/stable:/${kubernetes_channel}/deb/ /"
sudo apt-get update
sudo apt-get install -y terraform docker-ce docker-ce-cli containerd.io docker-buildx-plugin kubectl

log_status "グループとサービスを設定中..."
sudo usermod -aG libvirt,kvm,docker "$USER"
sudo systemctl enable --now libvirtd docker

if ! kvm-ok; then
    log_warning "KVM の仮想化が使えない可能性があります。BIOS/UEFI の設定を確認してください"
fi

log_success "Phase 1 が完了しました"
log_warning "グループを反映するため、ログインし直します（または newgrp libvirt && newgrp docker）"
log_status "必要なら automation/host-setup/setup-storage.sh、確認は automation/host-setup/verify-setup.sh、次は make phase2 です"
