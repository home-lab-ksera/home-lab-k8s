#!/usr/bin/env bash
# 1 ノードの containerd（Docker の APT の containerd.io）を指定した版にする。戻すときも、戻し先の版を指定して同じように実行する。
# cordon → drain → パッケージの入れ替え → containerd と kubelet の再起動 → Ready の確認 → uncordon → クラスタの健全性の確認。
set -euo pipefail

UPGRADE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$UPGRADE_DIR/../common.sh"

if [[ $# -ne 2 ]]; then
  echo "使い方: containerd-upgrade.sh <ノード名> <containerd.io の版（例: 2.2.3-1~ubuntu.24.04~noble）>" >&2
  exit 1
fi
node="$1"
version="$2"

ip="$(cp_kubectl "get node ${node} -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'")"
node_ssh=()
k8s_ssh node_ssh "$ip"

log_status "=== containerd: ${node} (${ip}) -> ${version} ==="
"${node_ssh[@]}" "containerd --version"

cp_kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=10m

"${node_ssh[@]}" "sudo bash -s -- ${version}" <<'REMOTE'
set -euo pipefail
apt-get update -y
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --allow-change-held-packages \
  -o Dpkg::Options::=--force-confold "containerd.io=$1"
apt-mark hold containerd.io
systemctl restart containerd kubelet
crictl info >/dev/null
REMOTE

log_status "${node} の Ready を待っています..."
cp_kubectl wait --for=condition=Ready "node/${node}" --timeout=120s
cp_kubectl uncordon "$node"

"$UPGRADE_DIR/../cluster-check.sh"
log_success "containerd: ${node} は $("${node_ssh[@]}" "containerd --version")"
