#!/bin/bash
# Phase 1: Ubuntu のホストに、VM と Kubernetes の構築に要るものを入れる。
#   QEMU/KVM と libvirt、Terraform（VM の構築）、talosctl（TalosUpgrade の版）、
#   Docker（検証の toolchain）、kubectl（KubernetesUpgrade の minor）、
#   監視（node_exporter）・自動更新（unattended-upgrades）・ホストの再起動タイマー・ufw・Tailscale
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/../scripts/common.sh"

if [[ $EUID -eq 0 ]]; then
    log_error "root ではなく、sudo できる一般ユーザーで実行します"
    exit 1
fi
kubernetes_channel="v$(kubernetes_minor "$(read_kubernetes_version)")"
codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"

log_status "パッケージを更新中..."
sudo apt-get update
sudo apt-get upgrade -y

# genisoimage: libvirt provider が NoCloud の seed ISO を作るのに mkisofs を使う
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

log_status "Terraform、Docker、kubectl（${kubernetes_channel}）、Tailscale の APT を登録中..."
add_apt_repo hashicorp https://apt.releases.hashicorp.com/gpg "https://apt.releases.hashicorp.com ${codename} main"
add_apt_repo docker https://download.docker.com/linux/ubuntu/gpg \
    "https://download.docker.com/linux/ubuntu ${codename} stable"
add_apt_repo kubernetes "https://pkgs.k8s.io/core:/stable:/${kubernetes_channel}/deb/Release.key" \
    "https://pkgs.k8s.io/core:/stable:/${kubernetes_channel}/deb/ /"
add_apt_repo tailscale "https://pkgs.tailscale.com/stable/ubuntu/${codename}.noarmor.gpg" \
    "https://pkgs.tailscale.com/stable/ubuntu ${codename} main"
sudo apt-get update
sudo apt-get install -y \
    terraform docker-ce docker-ce-cli containerd.io docker-buildx-plugin kubectl \
    prometheus-node-exporter prometheus-node-exporter-collectors nvme-cli smartmontools \
    unattended-upgrades ufw tailscale

log_status "talosctl を導入中..."
talos_version="$(read_talos_version)"
talos_tmp="$(mktemp -d)"
trap 'rm -rf "$talos_tmp"' EXIT
curl -fsSL -o "$talos_tmp/talosctl" "https://github.com/siderolabs/talos/releases/download/${talos_version}/talosctl-linux-amd64"
curl -fsSL -o "$talos_tmp/sha256sum.txt" "https://github.com/siderolabs/talos/releases/download/${talos_version}/sha256sum.txt"
(cd "$talos_tmp" && grep ' talosctl-linux-amd64$' sha256sum.txt | sed 's/talosctl-linux-amd64/talosctl/' | sha256sum -c - >/dev/null)
sudo install -m 0755 "$talos_tmp/talosctl" /usr/local/bin/talosctl

log_status "グループとサービスを設定中..."
sudo usermod -aG libvirt,kvm,docker "$USER"
sudo systemctl enable --now libvirtd docker

# node_exporter: /mnt 以下も収集する（HDD のアラートに必要）。textfile collector は
# prometheus-node-exporter-collectors のタイマー（apt・nvme・smartmon）が出力する。
log_status "node_exporter と unattended-upgrades を設定中..."
sudo tee /etc/default/prometheus-node-exporter >/dev/null <<'EOF'
# Set the command-line arguments to pass to the server.
# Due to shell escaping, to pass backslashes for regexes, you need to double
# them (\\d for \d). If running under systemd, you need to double them again
# (\\\\d to mean \d), and escape newlines too.
ARGS="--collector.filesystem.mount-points-exclude=^/(dev|proc|run|sys|media|var/lib/docker/.+|var/lib/containers/storage/.+)($|/)"
EOF
sudo systemctl enable prometheus-node-exporter.service \
    prometheus-node-exporter-apt.timer prometheus-node-exporter-nvme.timer prometheus-node-exporter-smartmon.timer
sudo systemctl restart prometheus-node-exporter.service
sudo systemctl start prometheus-node-exporter-apt.timer prometheus-node-exporter-nvme.timer prometheus-node-exporter-smartmon.timer

sudo tee /etc/apt/apt.conf.d/20auto-upgrades >/dev/null <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer

# ホストの再起動は日曜の 13:30・15:30・17:30 に、reboot-required があるときだけ systemd が行う。
log_status "ホストの再起動タイマーを設定中..."
sudo install -m 0644 "$SCRIPT_DIR/systemd/k8s-auto-reboot.service" /etc/systemd/system/k8s-auto-reboot.service
sudo install -m 0644 "$SCRIPT_DIR/systemd/k8s-auto-reboot.timer" /etc/systemd/system/k8s-auto-reboot.timer
sudo systemctl daemon-reload
if ! systemctl is-enabled --quiet k8s-auto-reboot.timer; then
    sudo systemctl enable --quiet k8s-auto-reboot.timer
fi
if ! systemctl is-active --quiet k8s-auto-reboot.timer && [[ ! -e /var/run/reboot-required ]]; then
    sudo systemctl start --quiet k8s-auto-reboot.timer
fi

# VM のネットワークから node_exporter（9100）への接続だけを許可する。ufw 自体は有効にしない。
sudo ufw allow from 192.168.122.0/24 to any port 9100 proto tcp

sudo systemctl enable --now tailscaled
log_warning "Tailscale は tailscale up --accept-routes=false で tailnet に参加します（認証が要ります）"

if ! kvm-ok; then
    log_warning "KVM の仮想化が使えない可能性があります。BIOS/UEFI の設定を確認してください"
fi

log_success "Phase 1 が完了しました"
log_warning "グループを反映するため、ログインし直します（または newgrp libvirt && newgrp docker）"
log_status "必要なら automation/host-setup/setup-storage.sh、確認は automation/host-setup/verify-setup.sh、次は make phase2 です"
