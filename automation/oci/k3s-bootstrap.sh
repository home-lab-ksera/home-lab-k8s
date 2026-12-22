#!/bin/bash
# OCI の A1 の 2 台に k3s（server 1 台 + agent 1 台）と Cilium を入れる（docs/oci.md）。
# 作業 PC から tailnet 経由の SSH で実行する。何度実行してもよい（入っていれば設定を揃え直すだけ）。
#   automation/oci/k3s-bootstrap.sh
# 前提: 2 台が tailnet にいる（oci-k8s-1 / oci-k8s-2）、OCI の security list で同じサブネット内の通信を許可済み。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SERVER="${OCI_SERVER:-oci-k8s-1.tailf0e718.ts.net}"
AGENT="${OCI_AGENT:-oci-k8s-2.tailf0e718.ts.net}"
SSH_USER="${OCI_SSH_USER:-ubuntu}"
SSH_KEY="${OCI_SSH_KEY:-$HOME/.ssh/id_ed25519}"
SUBNET=10.20.1.0/24
POD_CIDR=10.42.0.0/16
# k3s の版は system-upgrade-controller の Plan が正本（以後の更新もそこから）。
K3S_VERSION="$(awk '/^  version:/ { print $2; exit }' "$ROOT_DIR/manifests/oci/platform/system-upgrade/plans.yaml")"
# Cilium は ArgoCD の Application oci-cilium と同じ版にする。
CILIUM_VERSION="$(awk '/chart: cilium/ { f = 1; next } f && /targetRevision:/ { print $2; exit }' \
  "$ROOT_DIR/manifests/bootstrap/applications/oci/cilium.yaml")"
HELM_VERSION=v3.19.0
VALUES="$ROOT_DIR/manifests/oci/infrastructure/cilium/values.yaml"

ssh_node() {
  local host=$1
  shift
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "$SSH_USER@$host" "$@"
}

# OCI の Ubuntu イメージの iptables は 22 番以外の受信を REJECT する。
# 同じサブネットのノードと、Pod（同じノードの Pod から API サーバーなどへの通信は Pod の IP のまま入る）からは全部受ける。
open_firewall() {
  local cidr
  for cidr in "$SUBNET" "$POD_CIDR"; do
    ssh_node "$1" "sudo bash -s" <<SCRIPT
set -euo pipefail
iptables -C INPUT -s $cidr -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -s $cidr -j ACCEPT
grep -q -- '-A INPUT -s $cidr -j ACCEPT' /etc/iptables/rules.v4 \
  || sed -i '0,/^-A INPUT/s//-A INPUT -s ${cidr//\//\\/} -j ACCEPT\n&/' /etc/iptables/rules.v4
SCRIPT
  done
}

# tailscaled は起動するたびに net.ipv4.conf.all.src_valid_mark=1 にする（strict な rp_filter 向けの回避策）。1 だと、Cilium の
# DNS proxy（iptables の TPROXY）に回した Pod の DNS の問い合わせを、カーネルが送信元の確認で捨てる（IP_LOCAL_SOURCE。proxy 用の
# 経路表 2004 は全部 local のため）。rp_filter は loose（2）なので回避策は要らず、0 でも tailnet の直接接続は保たれる（2026-12-04 に確認）。
fix_src_valid_mark() {
  ssh_node "$1" "sudo bash -s" <<'SCRIPT'
set -euo pipefail
rm -f /etc/systemd/system/tailscaled.service.d/src-valid-mark.conf
rmdir /etc/systemd/system/tailscaled.service.d 2>/dev/null || true
systemctl daemon-reload
if ! grep -q '^TS_DEBUG_DISABLE_SRC_VALID_MARK=true$' /etc/default/tailscaled; then
  echo 'TS_DEBUG_DISABLE_SRC_VALID_MARK=true' >> /etc/default/tailscaled
  systemd-run --quiet --on-active=2 systemctl restart tailscaled
fi
sysctl -qw net.ipv4.conf.all.src_valid_mark=0
SCRIPT
}

private_ip() {
  ssh_node "$1" "ip -4 -o addr show scope global | awk '\$2 !~ /tailscale|cilium/ { sub(\"/.*\", \"\", \$4); print \$4; exit }'"
}

# ノード同士でイメージを融通する（k3s の embedded registry、Spegel）。片方のノードにあるイメージは、もう一方が
# 元のレジストリ（自宅の Harbor など）に届かなくても pull できる。項目を書いたレジストリだけが対象（空の項目は「元の場所 + ノード同士」）。
REGISTRIES=$(cat <<'YAML'
mirrors:
  harbor.internal.qroksera.com:
  docker.io:
  quay.io:
  ghcr.io:
  registry.k8s.io:
YAML
)

install_k3s() {
  local host=$1 role=$2 config=$3 service=k3s
  [[ $role == agent ]] && service=k3s-agent
  ssh_node "$host" "sudo install -d -m 0755 /etc/rancher/k3s && sudo tee /etc/rancher/k3s/config.yaml >/dev/null" <<<"$config"
  ssh_node "$host" "sudo tee /etc/rancher/k3s/registries.yaml >/dev/null" <<<"$REGISTRIES"
  ssh_node "$host" "test \"\$(k3s --version 2>/dev/null | awk 'NR==1 { print \$3 }')\" = '$K3S_VERSION' && sudo systemctl is-active --quiet $service" \
    && { echo "$host: k3s $K3S_VERSION は入っている（設定だけ反映して再起動）"; ssh_node "$host" "sudo systemctl restart $service"; return; }
  ssh_node "$host" "curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION='$K3S_VERSION' INSTALL_K3S_EXEC='$role' sh -"
}

echo "k3s $K3S_VERSION / Cilium $CILIUM_VERSION"
for host in "$SERVER" "$AGENT"; do open_firewall "$host"; fix_src_valid_mark "$host"; done
server_ip="$(private_ip "$SERVER")"
agent_ip="$(private_ip "$AGENT")"
server_ts="$(ssh_node "$SERVER" 'tailscale ip -4')"
echo "server $SERVER（$server_ip）/ agent $AGENT（$agent_ip）"

# CNI・kube-proxy・NetworkPolicy は Cilium。Ingress と LB は使わない。API は tailnet の名前でも証明書が通るようにする。
install_k3s "$SERVER" server "$(cat <<CONFIG
node-ip: $server_ip
advertise-address: $server_ip
tls-san:
  - $server_ts
  - ${SERVER}
  - ${SERVER%%.*}
cluster-cidr: $POD_CIDR
service-cidr: 10.43.0.0/16
flannel-backend: none
disable-network-policy: true
disable-kube-proxy: true
disable:
  - traefik
  - servicelb
secrets-encryption: true
embedded-registry: true
kubelet-arg:
  - image-gc-high-threshold=40
  - image-gc-low-threshold=35
CONFIG
)"
token="$(ssh_node "$SERVER" 'sudo cat /var/lib/rancher/k3s/server/node-token')"
install_k3s "$AGENT" agent "$(cat <<CONFIG
server: https://$server_ip:6443
token: $token
node-ip: $agent_ip
kubelet-arg:
  - image-gc-high-threshold=40
  - image-gc-low-threshold=35
CONFIG
)"

# Cilium。以後は ArgoCD の Application oci-cilium が同じ版・values で管理する。
ssh_node "$SERVER" "cat > /tmp/cilium-values.yaml" < "$VALUES"
ssh_node "$SERVER" "sudo bash -s" <<SCRIPT
set -euo pipefail
cd /tmp
if [ ! -x /tmp/linux-arm64/helm ]; then
  curl -fsSLO https://get.helm.sh/helm-$HELM_VERSION-linux-arm64.tar.gz
  curl -fsSLO https://get.helm.sh/helm-$HELM_VERSION-linux-arm64.tar.gz.sha256sum
  sha256sum -c helm-$HELM_VERSION-linux-arm64.tar.gz.sha256sum
  tar -xzf helm-$HELM_VERSION-linux-arm64.tar.gz linux-arm64/helm
fi
/tmp/linux-arm64/helm template cilium cilium --repo https://helm.cilium.io --version $CILIUM_VERSION \
  --namespace kube-system -f /tmp/cilium-values.yaml > /tmp/cilium.yaml
k3s kubectl apply --server-side --force-conflicts -f /tmp/cilium.yaml
k3s kubectl -n kube-system rollout status daemonset/cilium --timeout=600s
k3s kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
k3s kubectl wait --for=condition=Ready nodes --all --timeout=300s
k3s kubectl get nodes -o wide
SCRIPT
